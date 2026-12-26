// Encore Lite: the app that controls Encore Lite on the phone.
//
//   App Store compatibility   the switch EncoreInstaller asks: while the file kOffFile exists the phone reports its real iOS
//   decrypt.day downloads     while on, the App Store offers apps that need a newer iOS from decrypt.day (DecryptDay.m, Install.m)
//   Update patches automatically   while off, patched apps wait for the user after an update of Encore Lite
//   Apps                      those that need a newer iOS and what became of them, with Patch and Restore for each
//   Live Log                  what encore-patch and its decryption helper write, as they write it
//   Stored Files              the App Store files that encore-patch keeps to restore an app, and its temporary folders
//   Clear Logs                empties those logs
//   Recent Crashes            what ended the listed apps, from the crash reports
//   Export Logs               one zip of Encore's logs and the crash reports that concern it
//
// It runs as mobile and changes no app itself. encore-patch says what there is in files (report in patcher/main.mm) and does what this
// app asks for: a file in kChoices, named after the app, that says "adapt", "leave", "discard" or "libraries"; or "clean" or "clear-logs" (serveRequests there).
#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/utsname.h>
#include <unistd.h>
#include <zlib.h>
#import "DecryptDay.h"
#import "Install.h"
#include <objc/message.h>

static NSString *const kOffFile = @"/private/var/tmp/encore-installer.off";
static NSString *const kDecryptDayOn = @"/private/var/tmp/encore-decryptday.on";
static NSString *const kCrashes = @"/private/var/mobile/Library/Logs/CrashReporter";
static NSString *const kChoices = @"/private/var/tmp/encore-choices";       // read by serveRequests in patcher/main.mm

// ---- places -----------------------------------------------------------------

// The daemon's logs and state are in the jailbreak's folder: none on rootful, /var/jb on rootless, and on RootHide one with a new name
// after each jailbreak. This app is in it (<root>/Applications/EncoreLite.app), so it knows the name.
static NSString *rootHideRoot(void) {
    NSString *path = NSBundle.mainBundle.bundlePath, *below = @"/Applications/EncoreLite.app";
    return [path containsString:@"/.jbroot-"] && [path hasSuffix:below] ? [path substringToIndex:path.length - below.length] : nil;
}
static BOOL rootless(void) { struct stat st; return !rootHideRoot() && !stat("/var/jb", &st) && S_ISDIR(st.st_mode); }
static NSString *jailbreakPath(NSString *path) { return [(rootHideRoot() ?: rootless() ? @"/var/jb" : @"") stringByAppendingString:path]; }
static NSString *jailbreakName(void) { return rootHideRoot() ? @"RootHide" : rootless() ? @"rootless" : @"rootful"; }
static NSString *stateFolder(void) {                    // kState in patcher/main.mm
#ifdef ENCORE_TEST_STATE
    return @ENCORE_TEST_STATE;
#else
    return rootless() ? @"/var/root/Library/encore-lite" : jailbreakPath(@"/var/lib/encore-lite");
#endif
}
static NSString *stateFile(NSString *name) { return [stateFolder() stringByAppendingPathComponent:name]; }
static NSArray<NSString *> *logFiles(void) { return @[jailbreakPath(@"/var/log/encore-patch.log"), jailbreakPath(@"/var/log/encore-decrypt.log")]; }

static NSString *packageVersion(void) {
    static NSString *version; static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *status = [NSString stringWithContentsOfFile:jailbreakPath(@"/var/lib/dpkg/status") encoding:NSUTF8StringEncoding error:nil];
        for (NSString *package in [status componentsSeparatedByString:@"\n\n"]) {
            NSArray *lines = [package componentsSeparatedByString:@"\n"];
            if (![lines containsObject:@"Package: dev.px86.encore-lite"]) continue;
            for (NSString *line in lines) if ([line hasPrefix:@"Version: "]) version = [line substringFromIndex:9];
        }
        version = version ?: NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"];
    });
    return version;
}

// ---- what encore-patch says -------------------------------------------------

static NSString *text(id value) { return [value isKindOfClass:NSString.class] ? value : @""; }
static NSArray<NSDictionary *> *appList(void) { return [NSArray arrayWithContentsOfFile:stateFile(@"status.plist")]; }
static NSDictionary *workingNow(void) {
    NSDictionary *w = [NSDictionary dictionaryWithContentsOfFile:stateFile(@"working.plist")];
    pid_t pid = [w[@"pid"] intValue];
    return pid > 0 && !(kill(pid, 0) && errno == ESRCH) ? w : nil;          // left behind by a run that was cut off
}
// nil, or why it could not be asked.
static NSString *ask(NSString *identifier, NSString *action) {
    NSString *folder = kChoices, *path = [folder stringByAppendingPathComponent:identifier];
    mkdir(folder.fileSystemRepresentation, 0777);                       // encore-patch makes it; in case it has not run yet
    NSString *temporary = [folder stringByAppendingPathComponent:[@"." stringByAppendingString:identifier]]; NSError *error;
    if (![action writeToFile:temporary atomically:NO encoding:NSUTF8StringEncoding error:&error]) return error.localizedDescription;
    return rename(temporary.fileSystemRepresentation, path.fileSystemRepresentation) ? @(strerror(errno)) : nil;
}

// While this file exists encore-patch leaves patched apps as they are until asked (kManual there). It watches the folder, so a change
// starts it.
static NSString *manualFile(void) { return [kChoices stringByAppendingPathComponent:@".manual"]; }
static BOOL updatesByItself(void) { return access(manualFile().fileSystemRepresentation, F_OK) != 0; }

// Takes the requests that have ended out of `asked`, and says why the last of them failed. nil if none ended, "" without a failure.
static NSString *settle(NSMutableDictionary<NSString *, NSDate *> *asked) {
    if (!asked.count) return nil;
    NSDictionary *results = [NSDictionary dictionaryWithContentsOfFile:stateFile(@"result.plist")]; NSString *said = nil;
    for (NSString *identifier in asked.allKeys) {
        NSDictionary *result = results[identifier];
        NSDate *ended = [result isKindOfClass:NSDictionary.class] ? result[@"date"] : nil;
        // The file has whole seconds.
        if (![ended isKindOfClass:NSDate.class] || ended.timeIntervalSince1970 < floor(asked[identifier].timeIntervalSince1970)) continue;
        [asked removeObjectForKey:identifier];
        if (text(result[@"error"]).length || !said) said = text(result[@"error"]);
    }
    return said;
}

// ---- App Store compatibility ------------------------------------------------

static BOOL reportsNewer(void) { return access(kOffFile.fileSystemRepresentation, F_OK) != 0; }
// EncoreStore, which shows GET*, works on iOS 16 only.
static BOOL hasDecryptDay(void) { return NSProcessInfo.processInfo.operatingSystemVersion.majorVersion == 16; }
static BOOL decryptDayOn(void) { return !access(kDecryptDayOn.fileSystemRepresentation, F_OK); }
// The other switches are on without their file; decrypt.day is on with it.
static NSString *setSwitch(NSString *file, BOOL on) {
    if (on) return unlink(file.fileSystemRepresentation) && errno != ENOENT ? @(strerror(errno)) : nil;
    int fd = open(file.fileSystemRepresentation, O_CREAT | O_WRONLY | O_CLOEXEC, 0644);
    if (fd < 0) return @(strerror(errno));
    close(fd); return nil;
}

// ---- zip writer -------------------------------------------------------------
@interface Zip : NSObject
- (void)add:(NSString *)name data:(NSData *)data;
- (NSData *)finish;
@end
@implementation Zip {
    NSMutableData *_out;
    NSMutableArray *_central;
}
- (instancetype)init { if ((self = [super init])) { _out = [NSMutableData data]; _central = [NSMutableArray array]; } return self; }
static void put16(NSMutableData *d, uint16_t v) { [d appendBytes:&v length:2]; }
static void put32(NSMutableData *d, uint32_t v) { [d appendBytes:&v length:4]; }
- (void)add:(NSString *)name data:(NSData *)data {
    NSData *nameData = [name dataUsingEncoding:NSUTF8StringEncoding];
    uint32_t crc = (uint32_t)crc32(0, data.bytes, (uInt)data.length);
    // deflate (raw) with libz
    NSMutableData *comp = [NSMutableData dataWithLength:data.length + 64];
    z_stream s = {0}; deflateInit2(&s, Z_BEST_COMPRESSION, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY);
    s.next_in = (Bytef *)data.bytes; s.avail_in = (uInt)data.length;
    s.next_out = (Bytef *)comp.mutableBytes; s.avail_out = (uInt)comp.length;
    int method = 8; NSData *body;
    if (deflate(&s, Z_FINISH) == Z_STREAM_END) { comp.length = s.total_out; body = comp; }
    else { method = 0; body = data; }   // store if deflate overflowed
    deflateEnd(&s);
    uint32_t offset = (uint32_t)_out.length;
    put32(_out, 0x04034b50); put16(_out, 20); put16(_out, 0); put16(_out, method);
    put16(_out, 0); put16(_out, 0x21); put32(_out, crc);
    put32(_out, (uint32_t)body.length); put32(_out, (uint32_t)data.length);
    put16(_out, (uint16_t)nameData.length); put16(_out, 0);
    [_out appendData:nameData]; [_out appendData:body];
    NSMutableData *c = [NSMutableData data];
    put32(c, 0x02014b50); put16(c, 20); put16(c, 20); put16(c, 0); put16(c, method);
    put16(c, 0); put16(c, 0x21); put32(c, crc);
    put32(c, (uint32_t)body.length); put32(c, (uint32_t)data.length);
    put16(c, (uint16_t)nameData.length); put16(c, 0); put16(c, 0); put16(c, 0); put16(c, 0);
    put32(c, 0); put32(c, offset); [c appendData:nameData];
    [_central addObject:c];
}
- (NSData *)finish {
    uint32_t start = (uint32_t)_out.length, size = 0;
    for (NSData *c in _central) { [_out appendData:c]; size += (uint32_t)c.length; }
    put32(_out, 0x06054b50); put16(_out, 0); put16(_out, 0);
    put16(_out, (uint16_t)_central.count); put16(_out, (uint16_t)_central.count);
    put32(_out, size); put32(_out, start); put16(_out, 0);
    return _out;
}
@end

// ---- logs -------------------------------------------------------------------

// A crash report is a line of JSON about it, then JSON with the rest.
static NSDictionary *reportHead(NSData *report) {
    const char *end = report.length ? memchr(report.bytes, '\n', report.length) : NULL;
    if (!end) return nil;
    NSDictionary *head = [NSJSONSerialization JSONObjectWithData:[report subdataWithRange:NSMakeRange(0, (NSUInteger)(end - (const char *)report.bytes))] options:0 error:nil];
    return [head isKindOfClass:NSDictionary.class] ? head : nil;
}
static NSString *processOf(NSDictionary *head) { return text(head[@"app_name"]).length ? text(head[@"app_name"]) : text(head[@"name"]); }
// The listed app the report is about, or one of whose extensions it is about.
static NSDictionary *appOf(NSDictionary *head, NSArray<NSDictionary *> *apps) {
    NSString *identifier = text(head[@"bundleID"]);
    for (NSDictionary *app in apps) {
        NSString *own = text(app[@"id"]);
        if (own.length && ([identifier isEqual:own] || [identifier hasPrefix:[own stringByAppendingString:@"."]])) return app;
    }
    return nil;
}
// Crash reports of the listed apps and their extensions, and of what Encore is part of. Not those of other apps: the zip gets shared.
static BOOL concerns(NSData *report, NSArray<NSDictionary *> *apps) {
    NSDictionary *head = reportHead(report);
    if (!head) return NO;
    if ([@[@"encore-patch", @"decrypt", @"EncoreLite", @"SpringBoard", @"installd", @"appstored", @"AppStore"] containsObject:processOf(head)]) return YES;
    if ([text(head[@"bug_type"]) isEqual:@"298"]) return YES;        // memory was short: that also ends encore-patch
    NSString *identifier = text(head[@"bundleID"]);
    if (!apps) return identifier.length && ![identifier hasPrefix:@"com.apple."];      // encore-patch has not made its list: it may be the problem
    return appOf(head, apps) != nil;
}
// The reports of the last week, the newest first.
static NSArray<NSDictionary *> *recentReports(void) {
    NSMutableArray<NSDictionary *> *reports = [NSMutableArray array]; NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *name in [fm contentsOfDirectoryAtPath:kCrashes error:nil]) {
        if (![name.pathExtension isEqual:@"ips"]) continue;
        // Reports of battery and disk use are no crashes and would take the place of some.
        if ([name containsString:@"_resource-"] && ![name hasPrefix:@"decrypt."] && ![name hasPrefix:@"encore-patch."]) continue;
        NSString *path = [kCrashes stringByAppendingPathComponent:name];
        NSDate *date = [fm attributesOfItemAtPath:path error:nil].fileModificationDate;
        if (date.timeIntervalSinceNow > -7 * 86400 && date) [reports addObject:@{@"path": path, @"date": date}];
    }
    [reports sortUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"date" ascending:NO]]];
    return reports;
}

// ---- crashes ----------------------------------------------------------------

static NSDictionary *dictionary(id value) { return [value isKindOfClass:NSDictionary.class] ? value : @{}; }
static NSArray *list(id value) { return [value isKindOfClass:NSArray.class] ? value : @[]; }
static id entry(NSArray *array, id index) {
    return [index isKindOfClass:NSNumber.class] && [index unsignedIntegerValue] < array.count ? array[[index unsignedIntegerValue]] : nil;
}
// What ended the process, in a line or two, and then where: the frames of the thread that did.
static NSString *causeOf(NSData *report, NSString **frames) {
    const char *end = report.length ? memchr(report.bytes, '\n', report.length) : NULL;
    NSDictionary *body = end ? dictionary([NSJSONSerialization JSONObjectWithData:[report subdataWithRange:NSMakeRange((NSUInteger)(end - (const char *)report.bytes) + 1,
                                        report.length - (NSUInteger)(end - (const char *)report.bytes) - 1)] options:0 error:nil]) : @{};
    NSArray *images = list(body[@"usedImages"]);
    NSArray *stack = list(body[@"lastExceptionBacktrace"]);          // where an Objective-C exception was thrown
    if (!stack.count) stack = list(dictionary(entry(list(body[@"threads"]), body[@"faultingThread"]))[@"frames"]);
    NSMutableString *lines = [NSMutableString string]; NSUInteger number = 0;
    for (id each in stack) {
        NSDictionary *frame = dictionary(each), *image = dictionary(entry(images, frame[@"imageIndex"]));
        NSString *symbol = text(frame[@"symbol"]);
        [lines appendFormat:@"%2lu  %@  %@\n", (unsigned long)number, text(image[@"name"]).length ? text(image[@"name"]) : @"???",
            symbol.length ? symbol : [NSString stringWithFormat:@"+%#llx", [frame[@"imageOffset"] unsignedLongLongValue]]];
        if (++number == 20) break;
    }
    if (frames) *frames = lines;
    // Something dyld missed, then what a library said as it gave up, then the kind of fault.
    NSDictionary *termination = dictionary(body[@"termination"]), *exception = dictionary(body[@"exception"]);
    if ([text(termination[@"namespace"]) isEqual:@"DYLD"]) {
        NSArray *reasons = list(termination[@"reasons"]).count ? list(termination[@"reasons"]) : list(termination[@"details"]);
        NSString *first = text(reasons.firstObject);
        return first.length ? [NSString stringWithFormat:@"%@: %@", text(termination[@"indicator"]), first] : text(termination[@"indicator"]);
    }
    for (id said in dictionary(body[@"asi"]).allValues) {
        NSString *first = text(list(said).firstObject);
        if (first.length && ![first hasPrefix:@"abort() called"]) return first;
    }
    NSString *type = text(exception[@"type"]), *signal = text(exception[@"signal"]);
    if (type.length) return signal.length ? [NSString stringWithFormat:@"%@ (%@)", type, signal] : type;
    return text(termination[@"indicator"]).length ? text(termination[@"indicator"]) : @"Unknown reason";
}
// Those of the listed apps: app, process, date, path and cause.
static NSArray<NSDictionary *> *crashes(NSArray<NSDictionary *> *apps) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *report in recentReports()) @autoreleasepool {
        NSData *data = [NSData dataWithContentsOfFile:report[@"path"] options:NSDataReadingMappedIfSafe error:nil];
        NSDictionary *head = data ? reportHead(data) : nil, *app = head ? appOf(head, apps) : nil;
        if (!app || ![text(head[@"bug_type"]) isEqual:@"309"]) continue;       // 309: a crash
        [out addObject:@{@"name": text(app[@"name"]), @"process": processOf(head), @"date": report[@"date"], @"path": report[@"path"], @"cause": causeOf(data, NULL)}];
        if (out.count == 50) break;
    }
    return out;
}
// What the system's installer said about installs that failed: such an app never gets to encore-patch, so its logs do not name it.
static NSString *const kInstaller = @"/private/var/installd/Library/Logs/MobileInstallation";
static NSData *failedInstalls(void) {
    NSMutableArray<NSString *> *failed = [NSMutableArray array];
    for (NSString *name in @[@"mobile_installation.log.1", @"mobile_installation.log.0"]) @autoreleasepool {
        NSData *data = [NSData dataWithContentsOfFile:[kInstaller stringByAppendingPathComponent:name]];
        NSString *log = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding] : nil;
        for (NSString *line in [log componentsSeparatedByString:@"\n"]) {
            if (![line containsString:@"ErrorDomain"] && ![line containsString:@" failed"] && ![line containsString:@"Install Failed"]) continue;
            [failed addObject:line.length > 1500 ? [line substringToIndex:1500] : line];
        }
    }
    if (failed.count > 100) [failed removeObjectsInRange:NSMakeRange(0, failed.count - 100)];
    return failed.count ? [[failed componentsJoinedByString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding] : nil;
}

// ---- logs, exported ---------------------------------------------------------

static NSString *const kZip = @"EncoreLite-logs-";
static void removeZips(void) {
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:NSTemporaryDirectory() error:nil])
        if ([name hasPrefix:kZip] && [name.pathExtension isEqual:@"zip"]) unlink([NSTemporaryDirectory() stringByAppendingPathComponent:name].fileSystemRepresentation);
}
static NSURL *exportLogs(void) {
    Zip *zip = [Zip new]; NSArray *apps = appList(); struct utsname machine; uname(&machine);
    NSMutableString *summary = [NSMutableString stringWithFormat:@"Encore Lite %@\nDate: %@\nModel: %s\niOS: %@\nApp Store compatibility: %@\ndecrypt.day downloads: %@\nAutomatic updates: %@\nJailbreak: %@\n",
        packageVersion(), NSDate.date, machine.machine, UIDevice.currentDevice.systemVersion, reportsNewer() ? @"on" : @"off", decryptDayOn() ? @"on" : @"off", updatesByItself() ? @"on" : @"off", jailbreakName()];
    void (^add)(NSString *, NSString *) = ^(NSString *path, NSString *folder) {
        NSError *error; NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&error];
        [summary appendFormat:@"%@: %@\n", path.lastPathComponent, data ? @"found" : error.localizedDescription];
        if (data) [zip add:[folder stringByAppendingPathComponent:path.lastPathComponent] data:data];
    };
    for (NSString *path in logFiles()) add(path, @"logs");
    add(@"/private/var/tmp/encore-launch.plist", @"state");
    add(stateFile(@"decrypting.log"), @"logs");
    for (NSString *name in @[@"status.plist", @"working.plist", @"result.plist", @"failures.plist", @"skip.plist"]) add(stateFile(name), @"state");
    NSData *failed = failedInstalls();
    [summary appendFormat:@"Installer log: %@\n", access([kInstaller stringByAppendingPathComponent:@"mobile_installation.log.0"].fileSystemRepresentation, R_OK) ? @(strerror(errno)) : failed ? @"has failed installs" : @"no failed installs"];
    if (failed) [zip add:@"logs/failed-installs.log" data:failed];
    for (NSDictionary *app in apps) {
        NSString *identifier = text(app[@"id"]);
        NSData *record = [NSData dataWithContentsOfFile:stateFile([NSString stringWithFormat:@"apps/%@/record.plist", identifier])];
        if (record) [zip add:[NSString stringWithFormat:@"state/apps/%@.plist", identifier] data:record];
    }
    // The newest 40 of the last week.
    NSArray<NSDictionary *> *reports = recentReports();
    int count = 0;
    for (NSDictionary *report in reports) @autoreleasepool {
        if (count == 40) break;
        NSData *data = [NSData dataWithContentsOfFile:report[@"path"] options:NSDataReadingMappedIfSafe error:nil];
        if (data && concerns(data, apps)) { [zip add:[@"crashes" stringByAppendingPathComponent:[report[@"path"] lastPathComponent]] data:data]; count++; }
    }
    [summary appendFormat:@"Crash reports: %d\n", count];
    [zip add:@"summary.txt" data:[summary dataUsingEncoding:NSUTF8StringEncoding]];
    NSDateFormatter *format = [NSDateFormatter new];
    format.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"]; format.dateFormat = @"yyyy-MM-dd-HHmm";
    NSString *name = [NSString stringWithFormat:@"%@%@.zip", kZip, [format stringFromDate:NSDate.date]];
    NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name]];
    return [[zip finish] writeToURL:url atomically:YES] ? url : nil;
}

// ---- the live log -----------------------------------------------------------

// Hands out the lines that were added to a file since the last time. The file may not exist yet, and may be replaced.
@interface Tail : NSObject
- (instancetype)initWithPath:(NSString *)path last:(off_t)bytes;      // start that far from the end
- (NSArray<NSString *> *)lines;
@property (nonatomic) BOOL shortened;       // the file lost lines: what follows starts near its end again
@end
@implementation Tail { NSString *_path; off_t _at; ino_t _file; BOOL _cut; }
- (instancetype)initWithPath:(NSString *)path last:(off_t)bytes {
    if ((self = [super init])) {
        struct stat st; _path = path;
        if (!stat(path.fileSystemRepresentation, &st)) { _file = st.st_ino; _at = MAX(st.st_size - bytes, 0); _cut = _at > 0 && bytes; }
    }
    return self;
}
- (NSArray<NSString *> *)lines {
    int fd = open(_path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC); struct stat st;
    if (fd < 0) return @[];
    if (fstat(fd, &st)) { close(fd); return @[]; }
    if (st.st_ino != _file) { _file = st.st_ino; _at = 0; _cut = NO; }
    if (st.st_size < _at) { _at = MAX(st.st_size - (64 << 10), 0); _cut = _at > 0; _shortened = YES; }
    // At most this much at once: the rest comes with the next call.
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)MIN(st.st_size - _at, 256 << 10)];
    ssize_t got = pread(fd, data.mutableBytes, data.length, _at); close(fd);
    if (got <= 0) return @[];
    const char *bytes = data.bytes; ssize_t whole = got;
    while (whole && bytes[whole - 1] != '\n') whole--;             // a line that is still being written waits
    if (!whole && got < 256 << 10) return @[];
    if (!whole) whole = got;
    _at += whole; data.length = (NSUInteger)whole;
    NSString *string = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    NSMutableArray *lines = [[string componentsSeparatedByString:@"\n"] mutableCopy];
    if ([lines.lastObject length] == 0) [lines removeLastObject];
    if (_cut && lines.count) [lines removeObjectAtIndex:0];         // began in the middle
    _cut = NO;
    return lines;
}
@end

// The helper writes `[HH:MM:SS] @evt event=... level=... msg="..." key=value`.
static NSString *readable(NSString *line) {
    NSString *stamp = @"";
    if ([line hasPrefix:@"["] && [line rangeOfString:@"] @evt "].location == 9) {
        stamp = [line substringToIndex:11]; line = [line substringFromIndex:11];
    }
    NSString *indent = [stamp stringByAppendingString:@"    "];
    if (![line hasPrefix:@"@evt "]) return [indent stringByAppendingString:line];
    NSRange message = [line rangeOfString:@" msg=\""];
    if (message.location == NSNotFound) return [indent stringByAppendingString:[line substringFromIndex:5]];
    NSString *rest = [line substringFromIndex:NSMaxRange(message)]; NSMutableString *out = [NSMutableString stringWithString:indent];
    NSUInteger i = 0;
    for (; i < rest.length && [rest characterAtIndex:i] != '"'; i++) {
        if ([rest characterAtIndex:i] == '\\' && i + 1 < rest.length) i++;
        [out appendFormat:@"%C", [rest characterAtIndex:i]];
    }
    if (i + 1 < rest.length) [out appendString:[rest substringFromIndex:i + 1]];
    return out;
}

@interface LogController : UIViewController
@end
@implementation LogController {
    UITextView *_text;
    Tail *_patch, *_decrypt;
    NSTimer *_timer;
    BOOL _paused;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Live Log";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    _text = [[UITextView alloc] initWithFrame:self.view.bounds];
    _text.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _text.editable = NO; _text.alwaysBounceVertical = YES;
    _text.textContainerInset = UIEdgeInsetsMake(12, 8, 12, 8);
    [self.view addSubview:_text];
    _patch = [[Tail alloc] initWithPath:logFiles().firstObject last:64 << 10];
    // Of a decryption that has ended encore-patch's own log says enough.
    _decrypt = [[Tail alloc] initWithPath:stateFile(@"decrypting.log") last:[workingNow()[@"step"] isEqual:@"Decrypting"] ? 64 << 10 : 0];
    [self showButton];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(update) name:UIApplicationDidBecomeActiveNotification object:nil];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [_timer invalidate];
    _timer = [NSTimer timerWithTimeInterval:0.5 target:self selector:@selector(update) userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
    [self update];
}
- (void)viewDidAppear:(BOOL)animated { [super viewDidAppear:animated]; [self toEnd]; }
- (void)viewDidDisappear:(BOOL)animated { [super viewDidDisappear:animated]; [_timer invalidate]; _timer = nil; }
- (void)showButton {
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:_paused ? @"Resume" : @"Pause" style:UIBarButtonItemStylePlain target:self action:@selector(toggle)];
}
// What is written meanwhile is not lost: the files are read on from where this stopped.
- (void)toggle { _paused = !_paused; [self showButton]; if (!_paused) { [self update]; [self toEnd]; } }
- (void)toEnd {
    [_text layoutIfNeeded];
    if (_text.text.length) [_text scrollRangeToVisible:NSMakeRange(_text.text.length - 1, 1)];
}
- (void)update {
    if (_paused) return;
    NSMutableArray<NSString *> *lines = [[_patch lines] mutableCopy];
    if (_patch.shortened) { _text.text = @""; _patch.shortened = NO; }          // by encore-patch, or cleared
    for (NSString *line in [_decrypt lines]) [lines addObject:readable(line)];
    if (!lines.count) {
        if (!_text.text.length) [self show:@"Nothing has been logged yet.\n" color:UIColor.secondaryLabelColor];
        return;
    }
    // Stay where the user scrolled to, unless that is the end.
    BOOL atEnd = _text.contentOffset.y + _text.bounds.size.height - _text.adjustedContentInset.bottom >= _text.contentSize.height - 40;
    [self show:[[lines componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"] color:UIColor.labelColor];
    if (atEnd) {
        NSTextStorage *all = _text.textStorage;
        if (all.length > 300000) {          // keep the newer part, from the start of a line
            NSRange end = [all.string rangeOfString:@"\n" options:0 range:NSMakeRange(all.length - 200000, 200000)];
            if (end.location != NSNotFound) [all deleteCharactersInRange:NSMakeRange(0, NSMaxRange(end))];
        }
        [self toEnd];
    }
}
- (void)show:(NSString *)string color:(UIColor *)color {
    [_text.textStorage appendAttributedString:[[NSAttributedString alloc] initWithString:string attributes:@{
        NSFontAttributeName: [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular], NSForegroundColorAttributeName: color}]];
}
@end

// ---- stored files -----------------------------------------------------------

static NSString *const kTemporary = @"/private/var/tmp", *const kClean = @"temporary-files";
static NSString *sizeText(unsigned long long bytes) { return [NSByteCountFormatter stringFromByteCount:(long long)bytes countStyle:NSByteCountFormatterCountStyleFile]; }

@interface StoredController : UITableViewController
@end
@implementation StoredController {
    NSArray<NSDictionary *> *_kept;             // entries of status.plist
    NSArray<NSString *> *_temporary;            // names in kTemporary
    NSMutableDictionary<NSString *, NSDate *> *_asked;
    BOOL _busy;                                 // encore-patch is at work, and may need its temporary folder
    NSTimer *_timer;
}
- (instancetype)init {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) _asked = [NSMutableDictionary dictionary];
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad]; self.title = @"Stored Files";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Delete All" style:UIBarButtonItemStylePlain target:self action:@selector(confirmDeletingAll)];
    self.navigationItem.rightBarButtonItem.tintColor = UIColor.systemRedColor;
}
// What "Delete All" asks for: each app with files, and what a cut-off run left, if none is at work.
- (NSArray<NSString *> *)deletable {
    NSMutableArray *keys = [[_kept valueForKey:@"id"] mutableCopy] ?: [NSMutableArray array];
    if (_temporary.count && !_busy) [keys addObject:kClean];
    [keys removeObjectsInArray:_asked.allKeys];
    return keys;
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [_timer invalidate];
    _timer = [NSTimer scheduledTimerWithTimeInterval:1 target:self selector:@selector(refresh) userInfo:nil repeats:YES];
    [self refresh];
}
- (void)viewDidDisappear:(BOOL)animated { [super viewDidDisappear:animated]; [_timer invalidate]; _timer = nil; }
- (void)refresh {
    NSArray *kept = [appList() filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"kept > 0"]];
    kept = [kept sortedArrayUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"kept" ascending:NO]]] ?: @[];
    NSArray *names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:kTemporary error:nil];
    names = [names filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF BEGINSWITH 'encore-patch-'"]] ?: @[];
    BOOL busy = workingNow() != nil; NSString *error = settle(_asked);
    BOOL changed = error || busy != _busy || ![kept isEqual:_kept] || ![names isEqual:_temporary];
    _kept = kept; _temporary = names; _busy = busy;
    self.navigationItem.rightBarButtonItem.enabled = [self deletable].count > 0;
    if (changed) [self.tableView reloadData];
    if (error.length) [self tell:@"That did not work" because:error];
}
- (void)tell:(NSString *)title because:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [(self.presentedViewController ?: self) presentViewController:alert animated:YES completion:nil];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return 2; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return MAX((NSInteger)(section ? _temporary.count : _kept.count), 1); }
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)section {
    if (section) return @"Temporary";
    unsigned long long all = 0; for (NSDictionary *app in _kept) all += [app[@"kept"] unsignedLongLongValue];
    return all ? [@"App Store files, " stringByAppendingString:sizeText(all)] : @"App Store files";
}
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    return section ? @"Decrypted copies, while an app is being patched. They are removed when that ends."
        : @"The files that patching replaced, still encrypted. They are only needed to restore an app.";
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)at {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration]; NSString *key = kClean;
    if (at.row >= (NSInteger)(at.section ? _temporary.count : _kept.count)) {
        content.text = @"Nothing"; content.textProperties.color = UIColor.secondaryLabelColor;
        cell.selectionStyle = UITableViewCellSelectionStyleNone; key = nil;
    } else if (at.section) {
        content.text = _temporary[at.row]; content.secondaryText = _busy ? @"In use" : @"Left behind";
    } else {
        NSDictionary *app = _kept[at.row]; key = app[@"id"];
        content.text = app[@"name"]; content.secondaryText = sizeText([app[@"kept"] unsignedLongLongValue]);
    }
    if (key && _asked[key]) {
        UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        [spinner startAnimating]; cell.accessoryView = spinner;
    }
    cell.contentConfiguration = content;
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)at {
    [table deselectRowAtIndexPath:at animated:YES];
    if (at.row >= (NSInteger)(at.section ? _temporary.count : _kept.count)) return;
    NSDictionary *app = at.section ? nil : _kept[at.row]; NSString *key = app ? app[@"id"] : kClean;
    if (_asked[key]) return;
    NSString *folder = app ? stateFile([NSString stringWithFormat:@"apps/%@/originals", key]) : [kTemporary stringByAppendingPathComponent:_temporary[at.row]];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:app ? app[@"name"] : _temporary[at.row] message:folder preferredStyle:UIAlertControllerStyleActionSheet];
    if (app) [sheet addAction:[UIAlertAction actionWithTitle:@"View File List" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { [self list:app]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Open in Filza" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { [self openInFilza:folder]; }]];
    if (app || !_busy)
        [sheet addAction:[UIAlertAction actionWithTitle:@"Delete…" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) { [self confirmDeleting:app]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    UITableViewCell *cell = [table cellForRowAtIndexPath:at];
    sheet.popoverPresentationController.sourceView = cell; sheet.popoverPresentationController.sourceRect = cell.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}
- (void)list:(NSDictionary *)app {
    NSArray *files = [NSDictionary dictionaryWithContentsOfFile:stateFile([NSString stringWithFormat:@"apps/%@/record.plist", app[@"id"]])][@"files"];
    UIViewController *page = [UIViewController new]; UITextView *view = [UITextView new];
    view.editable = NO; view.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular]; view.textContainerInset = UIEdgeInsetsMake(12, 8, 12, 8);
    view.text = files.count ? [files componentsJoinedByString:@"\n"] : @"The list cannot be read.";
    page.view = view; page.title = app[@"name"];
    [self.navigationController pushViewController:page animated:YES];
}
- (void)openInFilza:(NSString *)folder {
    NSURL *url = [NSURL URLWithString:[@"filza://view" stringByAppendingString:[folder stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet]]];
    [UIApplication.sharedApplication openURL:url options:@{} completionHandler:^(BOOL opened) {
        if (!opened) [self tell:@"Could not open Filza" because:@"Is it installed?"];
    }];
}
- (void)askToDelete:(NSArray<NSString *> *)keys {
    NSString *error = nil;
    for (NSString *key in keys) {
        NSDate *now = NSDate.date;
        if ((error = ask(key, [key isEqual:kClean] ? @"clean" : @"discard"))) break;
        _asked[key] = now;
    }
    self.navigationItem.rightBarButtonItem.enabled = [self deletable].count > 0;
    [self.tableView reloadData];
    if (error) [self tell:@"Could not ask encore-patch" because:error];
}
- (void)confirmDeletingAll {
    // Only what the question is about, should the lists change meanwhile.
    NSArray *keys = [self deletable]; NSUInteger count = 0; unsigned long long bytes = 0;
    for (NSDictionary *app in _kept) if ([keys containsObject:app[@"id"]]) { count++; bytes += [app[@"kept"] unsignedLongLongValue]; }
    if (!keys.count) return;
    if (!count) { [self confirmDeleting:nil]; return; }
    NSString *what = count == 1 ? @"1 app" : [NSString stringWithFormat:@"%lu apps", (unsigned long)count];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Delete the App Store files of %@?", what]
        message:[NSString stringWithFormat:@"This frees %@ and cannot be undone. The apps keep working, but they can no longer be restored: not here, and not when Encore Lite is removed. To get them back you would have to download them again.", sizeText(bytes)]
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Delete All" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) { [self askToDelete:keys]; }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)confirmDeleting:(NSDictionary *)app {
    NSString *key = app ? app[@"id"] : kClean;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:app ? [NSString stringWithFormat:@"Delete the App Store files of %@?", app[@"name"]] : @"Delete the temporary files?"
        message:app ? @"This cannot be undone. The app keeps working, but it can no longer be restored: not here, and not when Encore Lite is removed. To get it back you would have to download it again."
                    : @"They are left from a run that was cut off. Nothing needs them." preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Delete" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [self askToDelete:@[key]];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}
@end

// ---- decrypt.day download screen --------------------------------------------
// One report: what it says in short, then all of it.
@interface CrashReport : UIViewController
@property (nonatomic, copy) NSDictionary *crash;
@end
@implementation CrashReport
- (void)viewDidLoad {
    [super viewDidLoad]; self.title = self.crash[@"name"];
    UITextView *view = [UITextView new];
    view.editable = NO; view.alwaysBounceVertical = YES; view.textContainerInset = UIEdgeInsetsMake(12, 8, 12, 8);
    view.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    NSData *data = [NSData dataWithContentsOfFile:self.crash[@"path"]]; NSString *frames = @"";
    NSString *cause = data ? causeOf(data, &frames) : self.crash[@"cause"];
    NSString *all = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    view.text = [NSString stringWithFormat:@"%@\n%@\n\n%@\n\n%@\n---- full report ----\n%@", self.crash[@"process"],
        [NSDateFormatter localizedStringFromDate:self.crash[@"date"] dateStyle:NSDateFormatterMediumStyle timeStyle:NSDateFormatterMediumStyle],
        cause, frames, all ?: @"The report is gone."];
    self.view = view;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAction target:self action:@selector(share)];
}
- (void)share {
    // A copy: what the report is handed to cannot open it where it is.
    NSString *copy = [NSTemporaryDirectory() stringByAppendingPathComponent:[self.crash[@"path"] lastPathComponent]];
    unlink(copy.fileSystemRepresentation);
    if (![NSFileManager.defaultManager copyItemAtPath:self.crash[@"path"] toPath:copy error:nil]) return;
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[[NSURL fileURLWithPath:copy]] applicationActivities:nil];
    share.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItem;
    share.completionWithItemsHandler = ^(UIActivityType type, BOOL completed, NSArray *items, NSError *error) {
        if (completed || !type) unlink(copy.fileSystemRepresentation);
    };
    [self presentViewController:share animated:YES completion:nil];
}
@end

@interface CrashController : UITableViewController
@end
@implementation CrashController {
    NSArray<NSDictionary *> *_crashes;           // nil while they are read
}
- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }
- (void)viewDidLoad { [super viewDidLoad]; self.title = @"Recent Crashes"; }
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray *found = crashes(appList());
        dispatch_async(dispatch_get_main_queue(), ^{ self->_crashes = found; [self.tableView reloadData]; });
    });
}
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return MAX((NSInteger)_crashes.count, 1); }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)section {
    return @"Crashes of the last week, of apps for a newer iOS and their extensions. An app that iOS ends to free memory leaves no report.";
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)at {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *content = [UIListContentConfiguration subtitleCellConfiguration];
    if (!_crashes.count) {
        content.text = _crashes ? @"No crashes" : @"Reading reports…"; content.textProperties.color = UIColor.secondaryLabelColor;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        NSDictionary *crash = _crashes[at.row];
        content.text = crash[@"name"];
        content.secondaryText = [NSString stringWithFormat:@"%@\n%@",
            [NSDateFormatter localizedStringFromDate:crash[@"date"] dateStyle:NSDateFormatterShortStyle timeStyle:NSDateFormatterShortStyle], crash[@"cause"]];
        content.secondaryTextProperties.color = UIColor.secondaryLabelColor; content.secondaryTextProperties.numberOfLines = 3;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    cell.contentConfiguration = content;
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)at {
    [table deselectRowAtIndexPath:at animated:YES];
    if (!_crashes.count) return;
    CrashReport *page = [CrashReport new]; page.crash = _crashes[at.row];
    [self.navigationController pushViewController:page animated:YES];
}
@end

@interface DownloadVC : UIViewController
- (void)start:(NSString *)appID name:(NSString *)name;       // `name`: what the App Store calls the app
@end
@implementation DownloadVC {
    UIButton *_close;
    UIActivityIndicatorView *_spinner;
    UIImageView *_result;
    UILabel *_status;
    DecryptDayDownloader *_downloader;
    BOOL _installing;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;

    _close = [UIButton buttonWithType:UIButtonTypeSystem];
    _close.titleLabel.font = [UIFont systemFontOfSize:17];
    [_close addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];

    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    _result = [UIImageView new];
    _result.preferredSymbolConfiguration = [UIImageSymbolConfiguration configurationWithPointSize:44];

    _status = [UILabel new];
    _status.font = [UIFont systemFontOfSize:15];
    _status.textAlignment = NSTextAlignmentCenter;
    _status.numberOfLines = 0;

    for (UIView *v in @[_close, _spinner, _result, _status]) {
        v.translatesAutoresizingMaskIntoConstraints = NO;
        [self.view addSubview:v];
    }
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_close.topAnchor constraintEqualToAnchor:g.topAnchor constant:8],
        [_close.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [_close.heightAnchor constraintEqualToConstant:44],
        [_spinner.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_spinner.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [_result.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_result.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [_status.topAnchor constraintEqualToAnchor:self.view.centerYAnchor constant:40],
        [_status.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:32],
        [_status.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-32],
    ]];
}
- (void)start:(NSString *)appID name:(NSString *)name {
    if (_installing) return;
    [_downloader cancel];
    _close.hidden = NO;
    _result.image = nil;
    [_spinner startAnimating];
    [_close setTitle:@"Cancel" forState:UIControlStateNormal];
    _status.textColor = UIColor.secondaryLabelColor;
    _status.text = @"Starting…";
    _downloader = [DecryptDayDownloader new];
    __weak typeof(self) weakSelf = self;
    [_downloader downloadApp:appID inHost:self.view.window progress:^(NSString *message) {
        typeof(self) me = weakSelf;
        if (me && me->_spinner.animating) me->_status.text = message;
    } completion:^(NSString *status, NSString *path, NSString *error) {
        if (error) [weakSelf finish:status failed:YES];
        else [weakSelf install:path appID:appID name:name];
    }];
}
- (void)install:(NSString *)path appID:(NSString *)appID name:(NSString *)name {
    _installing = YES;
    _close.hidden = YES;                    // iOS cannot stop an installation halfway
    UIApplication *app = UIApplication.sharedApplication;
    __block UIBackgroundTaskIdentifier task = [app beginBackgroundTaskWithExpirationHandler:^{ [app endBackgroundTask:task]; task = UIBackgroundTaskInvalid; }];
    EncoreInstallIPA(path, [appID stringByReplacingOccurrencesOfString:@"id" withString:@""], name, stateFolder(), ^(NSString *message) {
        self->_status.text = message;
    }, ^(NSString *error) {
        self->_installing = NO;
        self->_close.hidden = NO;
        if (error) [self finish:error failed:YES];
        else [self returnToStore];
        if (task != UIBackgroundTaskInvalid) [app endBackgroundTask:task];
    });
}
// The App Store is still on the page the download was started from.
- (void)returnToStore {
    BOOL inFront = UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    [self dismissViewControllerAnimated:!inFront completion:nil];
    if (!inFront) return;                   // the user is elsewhere by now
    id workspace = ((id (*)(id, SEL))objc_msgSend)(NSClassFromString(@"LSApplicationWorkspace"), NSSelectorFromString(@"defaultWorkspace"));
    ((BOOL (*)(id, SEL, id))objc_msgSend)(workspace, NSSelectorFromString(@"openApplicationWithBundleID:"), @"com.apple.AppStore");
}
- (void)finish:(NSString *)status failed:(BOOL)failed {
    [_spinner stopAnimating];
    _result.image = [UIImage systemImageNamed:failed ? @"exclamationmark.triangle" : @"checkmark.circle"];
    _result.tintColor = failed ? UIColor.systemRedColor : UIColor.systemGreenColor;
    _status.textColor = UIColor.labelColor;
    _status.text = status;
    if (!failed) [_close setTitle:@"Done" forState:UIControlStateNormal];
}
- (void)closeTapped {
    [_downloader cancel];
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

// ---- the screen -------------------------------------------------------------

@interface UIImage (Private)
+ (UIImage *)_applicationIconImageForBundleIdentifier:(NSString *)identifier format:(int)format scale:(CGFloat)scale;
@end
static UIImage *iconOf(NSString *identifier) {
    UIImage *icon = [UIImage respondsToSelector:@selector(_applicationIconImageForBundleIdentifier:format:scale:)]
        ? [UIImage _applicationIconImageForBundleIdentifier:identifier format:0 scale:UIScreen.mainScreen.scale] : nil;
    return icon ?: [UIImage systemImageNamed:@"app.dashed"];
}

enum { SectionSwitch, SectionDecryptDay, SectionUpdates, SectionApps, SectionFiles, SectionLogs, SectionCount };

static NSString *const kClear = @"logs";    // a request without an app
// Both tabs: the home one, and with `troubleshooting` the one with the stored files and the logs.
@interface EncoreController : UITableViewController
@property (nonatomic) BOOL troubleshooting;
- (void)startDecryptDownload:(NSString *)appStoreID name:(NSString *)name;
@end
@implementation EncoreController {
    NSArray<NSDictionary *> *_apps;             // nil until encore-patch has made a list
    NSDictionary *_working;
    NSMutableDictionary<NSString *, NSDate *> *_asked;      // and when
    NSCache<NSString *, UIImage *> *_icons;
    UISwitch *_switch, *_decryptDay, *_updates;
    DownloadVC *_download;
    NSTimer *_timer;
    BOOL _exporting;
}
- (instancetype)init {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) { _asked = [NSMutableDictionary dictionary]; _icons = [NSCache new]; }
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = _troubleshooting ? @"Troubleshooting" : @"Encore Lite";
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    _switch = [UISwitch new];
    [_switch addTarget:self action:@selector(switched) forControlEvents:UIControlEventValueChanged];
    _decryptDay = [UISwitch new];
    [_decryptDay addTarget:self action:@selector(switchedDecryptDay) forControlEvents:UIControlEventValueChanged];
    _updates = [UISwitch new];
    [_updates addTarget:self action:@selector(switchedUpdates) forControlEvents:UIControlEventValueChanged];

    UIImageView *mark = [[UIImageView alloc] initWithImage:[[UIImage imageNamed:@"mark"] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
    mark.tintColor = UIColor.labelColor; mark.contentMode = UIViewContentModeScaleAspectFit;
    UILabel *version = [UILabel new];
    version.text = [@"Version " stringByAppendingString:packageVersion()];
    version.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote]; version.textColor = UIColor.secondaryLabelColor;
    version.textAlignment = NSTextAlignmentCenter;
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 124)];
    mark.frame = CGRectMake(0, 12, 320, 72); version.frame = CGRectMake(0, 92, 320, 20);
    mark.autoresizingMask = version.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [header addSubview:mark]; [header addSubview:version];
    if (!_troubleshooting) self.tableView.tableHeaderView = header;

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(resume) name:UIApplicationDidBecomeActiveNotification object:nil];
    [center addObserver:self selector:@selector(pause) name:UIApplicationWillResignActiveNotification object:nil];
    [self resume];
}
- (void)resume {
    [self pause];
    _timer = [NSTimer scheduledTimerWithTimeInterval:1 target:self selector:@selector(refresh) userInfo:nil repeats:YES];
    _switch.on = reportsNewer(); _decryptDay.on = decryptDayOn(); _updates.on = updatesByItself();
    [self refresh];
}
- (void)pause { [_timer invalidate]; _timer = nil; }

- (void)refresh {
    NSArray *apps = appList(); NSDictionary *working = workingNow();
    BOOL changed = !(apps == _apps || [apps isEqual:_apps]) || !(working == _working || [working isEqual:_working]);
    NSString *error = settle(_asked);
    if (error) changed = YES;
    if (error.length) [self tell:@"That did not work" because:error];
    _apps = apps; _working = working;
    if (changed) [self.tableView reloadData];
}
- (void)tell:(NSString *)title because:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    UIViewController *top = self.tabBarController ?: self;          // the other tab may be in front
    [(top.presentedViewController ?: top) presentViewController:alert animated:YES completion:nil];
}
- (void)switched {
    NSString *error = setSwitch(kOffFile, _switch.on);
    if (error) { [_switch setOn:reportsNewer() animated:YES]; [self tell:@"Could not change this" because:error]; }
    [self.tableView reloadData];
}
- (void)switchedDecryptDay {
    NSString *error = setSwitch(kDecryptDayOn, !_decryptDay.on);
    if (error) { [_decryptDay setOn:decryptDayOn() animated:YES]; [self tell:@"Could not change this" because:error]; }
    [self.tableView reloadData];
}
// From the App Store's GET* button (openURL below).
- (void)startDecryptDownload:(NSString *)input name:(NSString *)name {
    NSString *s = [input stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"id([0-9]{6,})" options:0 error:nil];
    NSTextCheckingResult *m = [re firstMatchInString:s options:0 range:NSMakeRange(0, s.length)];
    NSString *appID = m ? [s substringWithRange:[m rangeAtIndex:1]] : s;
    if (![appID hasPrefix:@"id"]) appID = [@"id" stringByAppendingString:appID];
    if (appID.length < 4 || ![appID hasPrefix:@"id"]) return;
    if (_download.presentingViewController) { [_download start:appID name:name]; return; }
    DownloadVC *download = _download = [DownloadVC new];
    download.modalPresentationStyle = UIModalPresentationFullScreen;
    void (^present)(void) = ^{ [self presentViewController:download animated:YES completion:^{ [download start:appID name:name]; }]; };
    if (self.presentedViewController) [self dismissViewControllerAnimated:NO completion:present];
    else present();
}
- (void)switchedUpdates {
    NSString *error = setSwitch(manualFile(), _updates.on);
    if (error) { [_updates setOn:updatesByItself() animated:YES]; [self tell:@"Could not change this" because:error]; }
    [self.tableView reloadData];
}

// What a row says about an app.
- (NSString *)describe:(NSDictionary *)app color:(UIColor **)color {
    NSString *identifier = app[@"id"], *state = text(app[@"state"]);
    *color = UIColor.secondaryLabelColor;
    if ([_working[@"id"] isEqual:identifier]) return [text(_working[@"step"]) stringByAppendingString:@"…"];
    if (_asked[identifier]) return _working ? @"Waiting for another app…" : _asked[identifier].timeIntervalSinceNow > -30 ? @"Starting…" : @"Waiting for encore-patch…";
    if ([state isEqual:@"patched"]) { *color = UIColor.systemGreenColor; return @"Patched"; }
    if ([state isEqual:@"outdated"]) {
        const BOOL failed = app[@"reason"] != nil;
        *color = failed ? UIColor.systemRedColor : UIColor.systemOrangeColor;
        return failed ? @"Patched, update failed" : _updates.on ? @"Patched, update waiting" : @"Patched, update available";
    }
    if ([state isEqual:@"failed"]) { *color = UIColor.systemRedColor; return [@"Failed: " stringByAppendingString:text(app[@"reason"])]; }
    if ([state isEqual:@"changed"]) { *color = UIColor.systemOrangeColor; return @"Changed by something else"; }
    return @{@"waiting": @"Waiting to be patched", @"restored": @"App Store version, left alone", @"elsewhere": @"Patched by something else",
             @"unsupported": [NSString stringWithFormat:@"Needs iOS %@, cannot run", text(app[@"minimum"])]}[state] ?: @"Cannot be read";
}
// The home tab has the sections before SectionFiles, the other one the rest.
- (NSInteger)kind:(NSInteger)section { return _troubleshooting ? SectionFiles + section : section; }
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return _troubleshooting ? SectionCount - SectionFiles : SectionFiles; }
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)index { const NSInteger section = [self kind:index]; return section == SectionDecryptDay ? hasDecryptDay() : section == SectionUpdates ? (_updates.on ? 1 : 2) : section == SectionApps ? MAX((NSInteger)_apps.count, 1) : section == SectionLogs ? 4 : 1; }
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(NSInteger)index { const NSInteger section = [self kind:index]; return section == SectionApps ? @"Apps for a newer iOS" : section == SectionFiles ? @"Files" : section == SectionLogs ? @"Logs" : nil; }
- (NSString *)tableView:(UITableView *)table titleForFooterInSection:(NSInteger)index {
    const NSInteger section = [self kind:index];
    if (section == SectionLogs) return @"The exported zip has Encore's logs, the installs iOS refused, and the crash reports of the last week that concern it.";
    if (section == SectionFiles) return nil;
    if (section == SectionApps) return _apps.count ? @"Tap an app to patch it or to put its App Store files back." : nil;
    if (section == SectionDecryptDay) return !hasDecryptDay() ? nil : _decryptDay.on
        ? @"Apps that need a newer iOS show GET* in the App Store, which installs a decrypted copy from decrypt.day instead of Apple's. This works with App Store compatibility off."
        : @"Downloads go through the App Store. Turn this on to get apps that need a newer iOS from decrypt.day.";
    if (section == SectionUpdates) return _updates.on ? @"When a new version of Encore Lite patches differently, it updates all patched apps by itself, one after the other."
        : @"After an update of Encore Lite, patched apps keep their older patch until you choose Update All Patches, or tap one and choose Update Patch. Newly installed apps are still patched by themselves.";
    return _switch.on ? @"The App Store sees iOS 18.7, so it offers apps that need iOS 17 or 18. Turn this off to keep apps from updating to versions that have to be patched."
        : [NSString stringWithFormat:@"The App Store sees iOS %@. Apps that need a newer one cannot be downloaded or updated.", UIDevice.currentDevice.systemVersion];
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)at {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    const NSInteger kind = [self kind:at.section];
    UIListContentConfiguration *content = [UIListContentConfiguration subtitleCellConfiguration];
    if (kind == SectionSwitch) {
        content.text = @"App Store compatibility";
        cell.accessoryView = _switch;
    } else if (kind == SectionDecryptDay) {
        content.text = @"decrypt.day downloads";
        cell.accessoryView = _decryptDay;
    } else if (kind == SectionUpdates && at.row == 1) {
        const NSUInteger count = [self updatable].count;
        content.text = count ? [NSString stringWithFormat:@"Update All Patches (%lu)", (unsigned long)count] : @"Update All Patches";
        content.textProperties.color = count ? self.view.tintColor : UIColor.secondaryLabelColor;
        if (count) cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else if (kind == SectionUpdates) {
        content.text = @"Update patches automatically";
        cell.accessoryView = _updates;
    } else if (kind == SectionFiles) {
        unsigned long long all = 0; for (NSDictionary *app in _apps) all += [app[@"kept"] unsignedLongLongValue];
        content = [UIListContentConfiguration valueCellConfiguration];
        content.text = @"Stored Files"; content.secondaryText = all ? sizeText(all) : nil;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else if (kind == SectionLogs && at.row == 0) {
        content.text = @"Live Log";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else if (kind == SectionLogs && at.row == 1) {
        content.text = @"Recent Crashes";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else if (kind == SectionLogs && at.row == 3) {
        content.text = _asked[kClear] ? @"Clearing…" : @"Clear Logs…";
        content.textProperties.color = _asked[kClear] ? UIColor.secondaryLabelColor : UIColor.systemRedColor;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else if (kind == SectionLogs) {
        content.text = _exporting ? @"Collecting…" : @"Export Logs…";
        content.textProperties.color = _exporting ? UIColor.secondaryLabelColor : self.view.tintColor;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else if (!_apps.count) {
        content.text = _apps ? @"No such app is installed" : @"Looking for apps…";
        content.textProperties.color = UIColor.secondaryLabelColor;
    } else {
        NSDictionary *app = _apps[at.row]; NSString *identifier = app[@"id"]; UIColor *color;
        content.text = app[@"name"];
        content.secondaryText = [self describe:app color:&color];
        content.secondaryTextProperties.color = color; content.secondaryTextProperties.numberOfLines = 2;
        UIImage *icon = [_icons objectForKey:identifier];
        if (!icon) [_icons setObject:(icon = iconOf(identifier)) forKey:identifier];
        content.image = icon;
        content.imageProperties.maximumSize = content.imageProperties.reservedLayoutSize = CGSizeMake(36, 36);
        content.imageProperties.tintColor = UIColor.tertiaryLabelColor;
        if ([_working[@"id"] isEqual:identifier] || _asked[identifier]) {
            UIActivityIndicatorView *busy = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
            [busy startAnimating]; cell.accessoryView = busy;
        } else cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }
    cell.contentConfiguration = content;
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)at {
    [table deselectRowAtIndexPath:at animated:YES];
    UITableViewCell *cell = [table cellForRowAtIndexPath:at];
    const NSInteger kind = [self kind:at.section];
    if (kind == SectionLogs && at.row == 0) [self.navigationController pushViewController:[LogController new] animated:YES];
    if (kind == SectionFiles) [self.navigationController pushViewController:[StoredController new] animated:YES];
    if (kind == SectionLogs && at.row == 1) [self.navigationController pushViewController:[CrashController new] animated:YES];
    if (kind == SectionLogs && at.row == 2 && !_exporting) [self exportFrom:cell];
    if (kind == SectionLogs && at.row == 3 && !_asked[kClear]) [self confirmClearing];
    if (kind == SectionUpdates && at.row == 1 && [self updatable].count) [self confirmUpdatingAll];
    if (kind == SectionApps && _apps.count) [self choose:_apps[at.row] from:cell];
}

// The apps with an older patch that have not been asked about yet, one whose update failed among them.
- (NSArray<NSString *> *)updatable {
    NSMutableArray<NSString *> *found = [NSMutableArray array];
    for (NSDictionary *app in _apps) {
        NSString *identifier = app[@"id"];
        if ([text(app[@"state"]) isEqual:@"outdated"] && !_asked[identifier] && ![_working[@"id"] isEqual:identifier]) [found addObject:identifier];
    }
    return found;
}
- (void)confirmUpdatingAll {
    const NSUInteger count = [self updatable].count;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Update all patches?"
        message:count == 1 ? @"1 app is updated. It closes while it is updated."
            : [NSString stringWithFormat:@"%lu apps are updated one after the other. Each one closes while it is updated.", (unsigned long)count]
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Update All" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { [self updateAll]; }]];
    [self presentViewController:alert animated:YES completion:nil];
}
// encore-patch takes the requests one after the other.
- (void)updateAll {
    for (NSString *identifier in [self updatable]) {
        NSDate *now = NSDate.date;
        NSString *error = ask(identifier, @"adapt");
        if (error) { [self tell:@"Could not ask encore-patch" because:error]; break; }
        _asked[identifier] = now;
    }
    [self.tableView reloadData];
}

- (void)choose:(NSDictionary *)app from:(UIView *)cell {
    NSString *identifier = app[@"id"], *state = text(app[@"state"]); UIColor *color;
    if ([_working[@"id"] isEqual:identifier] || _asked[identifier]) return;
    NSMutableString *message = [NSMutableString stringWithFormat:@"Version %@, needs iOS %@\n%@", text(app[@"version"]), text(app[@"minimum"]), [self describe:app color:&color]];
    if ([app[@"date"] isKindOfClass:NSDate.class])
        [message appendFormat:@"\nLast patched %@", [NSDateFormatter localizedStringFromDate:app[@"date"] dateStyle:NSDateFormatterMediumStyle timeStyle:NSDateFormatterShortStyle]];
    if ([state isEqual:@"outdated"]) {
        if (app[@"reason"]) [message appendFormat:@"\n%@", text(app[@"reason"])];
        [message appendString:@"\nIt keeps the older patch until it is updated."];
    }
    if (app[@"reason"] && [app[@"tries"] intValue] < 3 && (_updates.on || [state isEqual:@"failed"])) [message appendString:@"\nIt will be tried again by itself."];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:app[@"name"] message:message preferredStyle:UIAlertControllerStyleActionSheet];
    if ([@[@"waiting", @"restored", @"failed"] containsObject:state])
        [sheet addAction:[UIAlertAction actionWithTitle:@"Patch" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { [self ask:identifier to:@"adapt"]; }]];
    if ([state isEqual:@"patched"] && [app[@"libraries"] boolValue])         // not on rootful: all apps share the package's
        [sheet addAction:[UIAlertAction actionWithTitle:@"Reinstall Libraries" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { [self ask:identifier to:@"libraries"]; }]];
    if ([state isEqual:@"outdated"])
        [sheet addAction:[UIAlertAction actionWithTitle:@"Update Patch" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { [self ask:identifier to:@"adapt"]; }]];
    if ([app[@"restorable"] boolValue])
        [sheet addAction:[UIAlertAction actionWithTitle:@"Restore App Store Version" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) { [self confirmRestoring:app]; }]];
    // For an app that runs without Encore Lite: nothing to put back, only not to patch it.
    if ([@[@"waiting", @"failed"] containsObject:state])
        [sheet addAction:[UIAlertAction actionWithTitle:@"Don’t Patch This App" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { [self ask:identifier to:@"leave"]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = cell; sheet.popoverPresentationController.sourceRect = cell.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}
- (void)confirmRestoring:(NSDictionary *)app {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Restore %@?", app[@"name"]]
        message:@"The app closes and gets its App Store files back. Unless it works on this iOS by itself, it will not open until you patch it again. Its data stays." preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Restore" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) { [self ask:app[@"id"] to:@"leave"]; }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)ask:(NSString *)identifier to:(NSString *)action {
    NSDate *now = NSDate.date;
    NSString *error = ask(identifier, action);
    if (error) { [self tell:@"Could not ask encore-patch" because:error]; return; }
    _asked[identifier] = now;
    [self.tableView reloadData];
}
- (void)confirmClearing {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Clear the logs?"
        message:[@"This cannot be undone. To report a problem, export them first. Crash reports, patched apps and stored files stay." stringByAppendingString:_working ? @"\n\nAn app is being patched: the logs are cleared when that ends." : @""]
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Clear" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) { [self ask:kClear to:@"clear-logs"]; }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)exportFrom:(UIView *)cell {
    _exporting = YES; [self.tableView reloadData];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSURL *url = exportLogs();
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_exporting = NO; [self.tableView reloadData];
            if (!url) { [self tell:@"Could not write the zip" because:nil]; return; }
            UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
            share.popoverPresentationController.sourceView = self.view;
            share.popoverPresentationController.sourceRect = [self.view convertRect:cell.bounds fromView:cell];
            share.completionWithItemsHandler = ^(UIActivityType type, BOOL completed, NSArray *items, NSError *error) {
                if (completed || !type) removeZips();       // not when one of several ways was cancelled: the sheet is still there
            };
            [self presentViewController:share animated:YES completion:nil];
        });
    });
}
@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end
@implementation AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    EncoreController *home = [EncoreController new], *help = [EncoreController new]; help.troubleshooting = YES;
    UINavigationController *first = [[UINavigationController alloc] initWithRootViewController:home];
    UINavigationController *second = [[UINavigationController alloc] initWithRootViewController:help];
    first.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"Home" image:[UIImage systemImageNamed:@"house"] tag:0];
    second.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"Troubleshooting" image:[UIImage systemImageNamed:@"wrench.and.screwdriver"] tag:1];
    UITabBarController *tabs = [UITabBarController new]; tabs.viewControllers = @[first, second];
    self.window.rootViewController = tabs;
    [self.window makeKeyAndVisible];
    removeZips();                           // of an export that was cut off
    // encore-patch sends them in this app's name.
    [UNUserNotificationCenter.currentNotificationCenter requestAuthorizationWithOptions:UNAuthorizationOptionAlert completionHandler:^(BOOL granted, NSError *error) {}];
    return YES;                             // UIKit calls application:openURL:options: after this for a launch by URL too
}
- (BOOL)application:(UIApplication *)app openURL:(NSURL *)url options:(NSDictionary<UIApplicationOpenURLOptionsKey,id> *)options {
    if ([url.scheme.lowercaseString isEqualToString:@"encorelite"] && [url.host.lowercaseString isEqualToString:@"decrypt"]) {
        NSURLComponents *comp = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
        NSString *value = nil, *name = nil;
        for (NSURLQueryItem *item in comp.queryItems) {
            if ([item.name isEqualToString:@"id"] || [item.name isEqualToString:@"app"]) value = item.value;
            if ([item.name isEqualToString:@"name"]) name = item.value;
        }
        if (!value.length) value = [url.path stringByRemovingPercentEncoding];
        UIViewController *root = self.window.rootViewController;
        // The home screen presents the download, so it has to be the one on screen.
        if ([root isKindOfClass:UITabBarController.class] && value.length) {
            UITabBarController *tabs = (UITabBarController *)root; tabs.selectedIndex = 0;
            root = tabs.viewControllers.firstObject;
        }
        if ([root isKindOfClass:UINavigationController.class] && value.length) {
            [(UINavigationController *)root popToRootViewControllerAnimated:NO];
            root = ((UINavigationController *)root).viewControllers.firstObject;
        }
        if ([root isKindOfClass:EncoreController.class] && value.length) {
            dispatch_async(dispatch_get_main_queue(), ^{ [(EncoreController *)root startDecryptDownload:value name:name]; });
        }
    }
    return YES;
}
@end

int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(AppDelegate.class)); }
}
