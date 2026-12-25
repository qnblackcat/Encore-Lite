// encore-patch: make installed App Store apps that require iOS 17 or 18 run on iOS 16 or 17, on the phone itself.
//
//   encore-patch list                  apps that need patching and those patched
//   encore-patch patch <bundle id>     decrypt, rewrite, sign and replace an installed app (its originals are kept)
//   encore-patch restore <bundle id>   put the App Store files back, and leave the app alone until it is patched by hand
//   encore-patch restore-all           the same for every patched app, without the second part (package removal)
//   encore-patch auto                  patch every app that needs it and is as the App Store delivered it, and bring the ones an
//                                      older version of this package patched up to date
//
// For tests (tweak/tests):
//   encore-patch rewrite <app> <out> <data folder> <compat library> [--tbds <folder> --findings <tsv> --embed <libraries folder>
//                        --again yes: <app> was patched before, --relocate yes: as on a rootful jailbreak]
//   encore-patch metallib <in> <out>
//
// Started by itself:
//   encore-patch notify <id> <title> <text>   a notification of the control app
//   encore-patch probe <app>           findings for the app's binaries, as tab-separated lines
#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <UserNotifications/UserNotifications.h>
#include <TargetConditionals.h>
#include <copyfile.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <sys/file.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cstdio>
#include <fstream>
#include <mutex>
#include <sstream>
#include <stdexcept>
#include <thread>

#include "metallib.h"
#include "rewrite.h"

extern char **environ;
extern "C" int memorystatus_control(uint32_t command, int32_t pid, uint32_t flags, void *buffer, size_t size);
extern "C" int proc_listallpids(void *, int);
extern "C" int proc_pidpath(int, void *, uint32_t);

// The kinds of jailbreak a package is made for (tweak/build.py), which differ in where their files are:
//   rootful    in iOS's own folders
//   rootless   below /var/jb (Dopamine, palera1n)
//   RootHide   below a folder with another random name after each jailbreak. This program is in it, so it knows the name. The
//              tools that come with it take paths inside that folder, and the phone's own files as /rootfs/...
// iOS's own /usr/lib and /System are read-only on the last two, so the libraries an app needs are copied into the app, where its
// sandbox always lets it load them.
#define ENCORE_ROOTFUL 0
#define ENCORE_ROOTLESS 1
#define ENCORE_ROOTHIDE 2
#ifndef ENCORE_JAILBREAK
#define ENCORE_JAILBREAK ENCORE_ROOTFUL
#endif
static const bool kEmbeds = ENCORE_JAILBREAK != ENCORE_ROOTFUL;

static NSString *jailbreakRoot() {
    if (ENCORE_JAILBREAK == ENCORE_ROOTFUL) return @"";
    if (ENCORE_JAILBREAK == ENCORE_ROOTLESS) return @"/var/jb";
    static NSString *root = [] {
        char path[4096] = {0}; NSString *own = proc_pidpath(getpid(), path, sizeof path) > 0 ? @(path) : @"", *below = @"/usr/bin/encore-patch";
        return [own hasSuffix:below] ? [own substringToIndex:own.length - below.length] : @"/var/jb";
    }();
    return root;
}
// The iOS this runs on. The tests on a Mac are about iOS 16, or what --tbds describes.
static NSOperatingSystemVersion systemVersion() {
#if TARGET_OS_OSX
    return {16, 0, 0};
#else
    static const NSOperatingSystemVersion version = NSProcessInfo.processInfo.operatingSystemVersion;
    return version;
#endif
}
static bool onNewer() { return systemVersion().majorVersion >= 17; }
// RootHide on iOS 16 has a rule of its own: signsEverything().
static bool onRootHide16() { return ENCORE_JAILBREAK == ENCORE_ROOTHIDE && !onNewer(); }
static NSString *jailbreakPath(NSString *path) { return [jailbreakRoot() stringByAppendingString:path]; }
// How a tool of the jailbreak has to be told about a file.
static NSString *forTool(NSString *path) { return ENCORE_JAILBREAK == ENCORE_ROOTHIDE ? [@"/rootfs" stringByAppendingString:path] : path; }

// Backups and what was patched. On the volume of the apps, so that the kept files share their storage.
static NSString *const kState = ENCORE_JAILBREAK == ENCORE_ROOTLESS ? @"/var/root/Library/encore-lite" : jailbreakPath(@"/var/lib/encore-lite");
static NSString *const kData = jailbreakPath(@"/usr/share/encore-lite");                // catalog.tsv, forced.txt, split-overlays.txt
static NSString *const kHelper = jailbreakPath(@"/usr/libexec/encore-lite/decrypt");
static NSString *const kLog = jailbreakPath(@"/var/log/encore-patch.log");              // where launchd puts what `auto` says
static NSString *const kDecryptLog = jailbreakPath(@"/var/log/encore-decrypt.log");
static NSString *const kSigner = jailbreakPath(@"/usr/bin/ldid");
// When embedding: all of kProvided, side by side. iOS 17 has a set of its own (tweak/theos.py).
static NSString *const kLibraries = kEmbeds ? jailbreakPath(onNewer() ? @"/usr/lib/encore-lite/ios17" : @"/usr/lib/encore-lite") : @"/usr/lib";
static NSString *const kCompatName = @"/usr/lib/EncoreApps16.dylib";       // as the rewriter names it, wherever the file is
static NSString *const kCompat = kEmbeds ? [kLibraries stringByAppendingString:@"/EncoreApps16.dylib"] : kCompatName;
static NSString *const kRootNote = @"jailbreak-root";                      // next to EncoreApps16 in an app: see shims/common/ElleKit.h
static NSString *const kEmbedded = @"Frameworks/encore-lite";              // in an app; shims/mobile/CompatLibrary.h knows this name
static NSString *const kEmbeddedShort = @"Frameworks/e";                   // a link to encore-lite, for programs whose header has to stay short
static const uint64_t kHeaderLimit = 16384;                                // of a program: iOS 16 refuses longer ones with EBADEXEC on some phones
static NSString *const kMarkers = @"encore27/show-jailbreak";              // next to EncoreApps16 (shims/mobile/JailbreakHiding.m)
static NSString *const kWork = @"/private/var/tmp";
static NSString *const kApps = @"/var/containers/Bundle/Application";
static NSString *const kLaunchState = @"/private/var/tmp/encore-launch.plist";    // read by EncoreLaunch in SpringBoard: launch/Waiting.h
// What the control app (tweak/app/EncoreLite.m) asks for: a file here for each app, with "adapt", "leave" and so on in it
// (serveRequests). launchd starts this program when one appears.
static NSString *const kChoices = @"/private/var/tmp/encore-choices";

[[noreturn]] static void fail(NSString *format, ...) {
    va_list args; va_start(args, format);
    NSString *s = [[NSString alloc] initWithFormat:format arguments:args]; va_end(args);
    throw std::runtime_error(s.UTF8String);
}
static bool sLogging = false;               // `auto`: with the time, except for the indented lines that belong to the one above
static void say(NSString *format, ...) {
    va_list args; va_start(args, format);
    NSString *s = [[NSString alloc] initWithFormat:format arguments:args]; va_end(args);
    char when[32] = {0}; time_t now = time(nullptr); struct tm local;
    if (sLogging && s.length && ![s hasPrefix:@" "] && localtime_r(&now, &local)) strftime(when, sizeof when, "[%d/%m %H:%M:%S] ", &local);
    printf("%s%s\n", when, s.UTF8String); fflush(stdout);
}

// For %@. With %s NSString takes the text for Mac Roman, which garbles names like "Đấu Trường".
static NSString *why(const std::exception &e) { return @(e.what()) ?: @"unknown error"; }
static NSString *padded(NSString *s, NSUInteger width) { return s.length < width ? [s stringByPaddingToLength:width withString:@" " startingAtIndex:0] : s; }

// ---------------------------------------------------------------------------------------------------- files

static Bytes readFile(NSString *path) {
    NSData *d = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (!d) fail(@"cannot read %@", path);
    const uint8_t *p = (const uint8_t *)d.bytes;
    return Bytes(p, p + d.length);
}
static bool looksLikeMacho(NSString *path) {
    uint32_t magic = 0; int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) return false;
    bool yes = read(fd, &magic, 4) == 4 && magic == 0xFEEDFACF; close(fd); return yes;
}
// Writes next to the target and renames, so a reader sees the old file or the new one. Keeps owner and mode.
static void writeFile(NSString *path, const void *bytes, size_t size, const struct stat *like) {
    NSString *temporary = [path stringByAppendingString:@".encore-new"];
    int fd = open(temporary.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0755);
    if (fd < 0) fail(@"cannot write %@: %s", path, strerror(errno));
    bool ok = true;
    for (size_t done = 0; ok && done < size;) { ssize_t n = write(fd, (const char *)bytes + done, size - done); if (n <= 0) ok = false; else done += (size_t)n; }
    if (like) ok = ok && !fchmod(fd, like->st_mode & 07777) && (geteuid() || !fchown(fd, like->st_uid, like->st_gid));
    ok = !close(fd) && ok;
    if (!ok || rename(temporary.fileSystemRepresentation, path.fileSystemRepresentation)) { int e = errno; unlink(temporary.fileSystemRepresentation); fail(@"cannot write %@: %s", path, strerror(e)); }
}
// Every regular file of an app, as sorted relative paths. Links are not followed, and the Apple Watch app inside is not ours.
// A file for several kinds of processor.
static bool isUniversal(NSString *path) {
    uint32_t magic = 0; int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) return false;
    bool yes = read(fd, &magic, 4) == 4 && ntohl(magic) == 0xCAFEBABE; close(fd); return yes;
}

// The part of a universal file that apps load, or nothing. Java classes begin with the same four bytes, so it has to be a program.
static Bytes arm64Part(const Bytes &d) {
    auto u32 = [&](size_t at) -> uint32_t { if (at + 4 > d.size()) return 0; uint32_t v; memcpy(&v, d.data() + at, 4); return ntohl(v); };
    for (uint32_t i = 0, n = std::min(u32(4), 16u); i < n; i++) {
        size_t entry = 8 + i * 20, offset = u32(entry + 8), size = u32(entry + 12);
        if (u32(entry) != 0x0100000c || (u32(entry + 4) & 0xffffff) == 2 /* arm64e */ || size < 32 || offset + size > d.size()) continue;
        if (u32(offset) == 0xCFFAEDFE) return Bytes(d.begin() + offset, d.begin() + offset + size);
    }
    return {};
}

static NSArray<NSString *> *filesBelow(NSString *root) {
    NSMutableArray *out = [NSMutableArray array];
    NSDirectoryEnumerator *e = [NSFileManager.defaultManager enumeratorAtPath:root];
    for (NSString *rel in e) if ([rel isEqual:@"Watch"] || [rel isEqual:@"WatchKitSupport2"]) [e skipDescendants];
    else if ([e.fileAttributes.fileType isEqual:NSFileTypeRegular]) [out addObject:rel];
    return [out sortedArrayUsingSelector:@selector(compare:)];
}
static NSDictionary *infoOf(NSString *bundle) {
    return [NSDictionary dictionaryWithContentsOfFile:[bundle stringByAppendingPathComponent:@"Info.plist"]];
}
static NSString *text(id v) { return [v isKindOfClass:NSString.class] ? v : @""; }

static NSString *sha256(const Bytes &b) {
    unsigned char h[32]; CC_SHA256(b.data(), (CC_LONG)b.size(), h);
    NSMutableString *s = [NSMutableString string]; for (unsigned char c : h) [s appendFormat:@"%02x", c]; return s;
}
static NSString *sha256(NSString *path) { return sha256(readFile(path)); }

// launchd's jobs and their children are killed at a few megabytes.
static void raiseMemoryLimit(pid_t pid) {
#if !TARGET_OS_OSX
    memorystatus_control(6 /* set task limit */, pid, 1200, nullptr, 0);
#else
    (void)pid;
#endif
}

// Says that work is under way. Otherwise iOS takes a launchd job for idle, and when memory is short ends it in the middle of an app
// (JETSAM_REASON_MEMORY_IDLE_EXIT). It started over with the same app each time, and those after it were never reached (Gmail, Instagram).
extern "C" void *os_transaction_create(const char *name);
static void stayAlive() {
#if !TARGET_OS_OSX
    static void *transaction = os_transaction_create("dev.encore.patch"); (void)transaction;
#endif
}

static int run(NSArray<NSString *> *args, NSString *stdoutPath = nil, NSString *stdinPath = nil) {
    std::vector<char *> argv; for (NSString *a in args) argv.push_back((char *)a.fileSystemRepresentation); argv.push_back(nullptr);
    posix_spawn_file_actions_t actions; posix_spawn_file_actions_init(&actions);
    if (stdoutPath) posix_spawn_file_actions_addopen(&actions, 1, stdoutPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (stdinPath) posix_spawn_file_actions_addopen(&actions, 0, stdinPath.fileSystemRepresentation, O_RDONLY, 0);
    pid_t pid; int e = posix_spawn(&pid, argv[0], &actions, nullptr, argv.data(), environ), status = 0;
    posix_spawn_file_actions_destroy(&actions);
    if (e) return 127;
    raiseMemoryLimit(pid);
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}

// --------------------------------------------------------------------------------------------- notifications

@interface UNUserNotificationCenter (Private)
- (instancetype)initWithBundleIdentifier:(NSString *)identifier;        // needs an entitlement that names it
@end
// A process of its own, so that nothing that goes wrong here reaches the patching. iOS shows it if the user allowed the control app to.
static int postNotification(NSString *identifier, NSString *title, NSString *body) {
#if TARGET_OS_OSX
    say(@"  notification %@: %@ | %@", identifier, title, body); return 0;
#else
    alarm(10);
    dlopen("/System/Library/Frameworks/UserNotifications.framework/UserNotifications", RTLD_NOW);
    UNUserNotificationCenter *center = [[NSClassFromString(@"UNUserNotificationCenter") alloc] initWithBundleIdentifier:@"dev.px86.encorelite"];
    UNMutableNotificationContent *content = [NSClassFromString(@"UNMutableNotificationContent") new];
    // They came as file names do, with the accents apart.
    content.title = title.precomposedStringWithCanonicalMapping; content.body = body.precomposedStringWithCanonicalMapping;
    UNNotificationRequest *request = [NSClassFromString(@"UNNotificationRequest") requestWithIdentifier:identifier content:content trigger:nil];
    dispatch_semaphore_t done = dispatch_semaphore_create(0); __block NSError *failure = nil;
    [center addNotificationRequest:request withCompletionHandler:^(NSError *error) { failure = error; dispatch_semaphore_signal(done); }];
    const bool late = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    if (failure && !([failure.domain isEqual:@"UNErrorDomain"] && failure.code == 1 /* not allowed */)) say(@"  no notification: %@", failure.localizedDescription);
    if (late || !center) say(@"  no notification: iOS did not answer");
    return late || failure || !center;
#endif
}
static void notify(NSString *identifier, NSString *title, NSString *body) {
    if (!sLogging) return;                  // somebody types the commands, and sees what comes of them
    if (body.length > 200) body = [[body substringToIndex:200] stringByAppendingString:@"…"];
    run(@[NSBundle.mainBundle.executablePath, @"notify", identifier, title, body]);
}

// ------------------------------------------------------------------------------------------------- embedding

// The libraries of this package that take the place of system ones, by install name.
static const char *const kProvided[] = {
    "/usr/lib/EncoreApps16.dylib", "/usr/lib/swift/libswiftObservation.dylib", "/usr/lib/swift/libswiftSynchronization.dylib",
    "/usr/lib/swift/libswift_errno.dylib", "/usr/lib/swift/libswift_stdio.dylib", "/usr/lib/swift/libswift_signal.dylib",
    "/System/Library/Frameworks/ImagePlayground.framework/ImagePlayground",
    "/System/Library/Frameworks/ContactProvider.framework/ContactProvider",
};
static std::string fileName(const std::string &path) { return path.substr(path.rfind('/') + 1); }

// Whether this iOS has the library itself, like Observation from iOS 17 on. Two copies would be two different modules to Swift.
static bool systemHas(ExportSource &exports, const std::string &library) {
    return library != kCompatName.UTF8String && encore_system_is_newer(exports) && exports.ships(library) && exports.listed(library);
}
// Install name -> path to load from the app's binary at `rel`. `all`: also what this iOS has itself.
static std::map<std::string, std::string> embeddedPaths(NSString *rel, ExportSource &exports, bool all = false) {
    std::string up = "@loader_path/"; for (size_t i = 1; i < rel.pathComponents.count; i++) up += "../";
    std::map<std::string, std::string> out;
    for (const char *p : kProvided) if (all || !systemHas(exports, p)) out[p] = up + kEmbedded.UTF8String + "/" + fileName(p);
    return out;
}
// The same with short paths. Claude's header has 16256 bytes, and the usual paths made it longer than iOS 16 takes on an A15 (issue 7).
static std::map<std::string, std::string> shortEmbeddedPaths(NSString *rel, const Bytes &image, ExportSource &exports, bool all = false) {
    std::string up; for (size_t i = 1; i < rel.pathComponents.count; i++) up += "../";
    const bool rpath = encore_has_rpath(image, "@loader_path/" + up + "Frameworks")
        || (encore_is_executable(image) && encore_has_rpath(image, "@executable_path/" + up + "Frameworks"));
    const std::string prefix = rpath ? "@rpath/e/" : "@loader_path/" + up + kEmbeddedShort.UTF8String + "/";
    std::map<std::string, std::string> out;
    for (const char *p : kProvided) if (all || !systemHas(exports, p)) out[p] = prefix + fileName(p);
    return out;
}
static Bytes moveEmbedded(Bytes image, NSString *rel, ExportSource &exports, std::set<std::string> &moved) {
    auto paths = embeddedPaths(rel, exports);
    const bool program = encore_is_executable(image);
    if (encore_header_size(image, paths) > std::min(encore_header_room(image), program ? kHeaderLimit : UINT64_MAX)) {
        paths = shortEmbeddedPaths(rel, image, exports);
        if (const uint64_t size = encore_header_size(image, paths); program && size > kHeaderLimit)
            say(@"  %@: its header has %llu bytes, which iOS 16 refuses on some phones", rel, (unsigned long long)size);
    }
    return encore_move_libraries(std::move(image), paths, moved);
}
// On a rootful jailbreak the libraries are where apps look for them, except those of /System: it is read-only on some (palera1n's
// bindfs). Those are in a folder of ours, and the apps are told so. Install name -> path.
static const std::map<std::string, std::string> &relocatedPaths() {
    static const std::map<std::string, std::string> paths = [] {
        std::map<std::string, std::string> out;
        for (const char *p : kProvided) if (!strncmp(p, "/System/", 8)) out[p] = "/usr/lib/encore-lite/" + fileName(p);
        return out;
    }();
    return paths;
}
// The file to open on this system for a library an app names.
static std::string openPath(const std::string &library, ExportSource &exports) {
    if (systemHas(exports, library)) return library;
    if (kEmbeds) for (const char *p : kProvided) if (library == p) return std::string(kLibraries.UTF8String) + "/" + fileName(p);
    auto it = relocatedPaths().find(library);
    return !kEmbeds && it != relocatedPaths().end() ? it->second : library;
}
// The app's entries in the list of apps that see the phone as it is; an entry covers the identifiers below it.
static NSArray<NSString *> *markersOf(NSString *identifier) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *part = identifier; part.length;) {
        NSString *marker = [kMarkers stringByAppendingPathComponent:part];
        if (access([kLibraries stringByAppendingPathComponent:marker].fileSystemRepresentation, F_OK) == 0) [out addObject:marker];
        NSRange dot = [part rangeOfString:@"." options:NSBackwardsSearch];
        part = dot.location == NSNotFound ? nil : [part substringToIndex:dot.location];
    }
    return out;
}

// ------------------------------------------------------------------------------------------------ rewriting

static std::unordered_set<std::string> readLines(NSString *path, bool firstWord) {
    std::unordered_set<std::string> out; std::ifstream in(path.fileSystemRepresentation); std::string line;
    if (!in) fail(@"missing %@", path);
    while (std::getline(in, line)) {
        if (firstWord) { std::istringstream words(line); std::string w; if (words >> w) out.insert(w); }
        else if (!line.empty()) {
            size_t tab = line.find('\t');       // provider path -> leaf name
            out.insert(encore_library_leaf(line.substr(0, tab)) + line.substr(tab));
        }
    }
    return out;
}

static RewriteSettings settingsFrom(NSString *data, NSString *compatLibrary) {
    RewriteSettings s; s.compatPath = kCompatName.UTF8String;
    s.catalog = readLines([data stringByAppendingPathComponent:@"catalog.tsv"], false);
    s.forced = readLines([data stringByAppendingPathComponent:@"forced.txt"], true);
    s.splitOverlaySymbols = readLines([data stringByAppendingPathComponent:@"split-overlays.txt"], true);
    const Bytes library = readFile(compatLibrary);
    encore_read_library(library, s.compatExports, s.reexportedLibraries);
    encore_read_requirements(library, s.requirementOwners);
    // What it re-exports from its own folder comes with it.
    std::vector<std::string> system; system.swap(s.reexportedLibraries);
    for (auto &l : system) {
        if (l.compare(0, 13, "@loader_path/")) { s.reexportedLibraries.push_back(l); continue; }
        const std::string name = fileName(l); std::vector<std::string> further;
        encore_read_library(readFile([compatLibrary.stringByDeletingLastPathComponent stringByAppendingPathComponent:@(name.c_str())]), s.compatExports, further);
        s.companions.push_back(name);
    }
    if (s.compatExports.empty()) fail(@"%@ exports nothing", compatLibrary);
    return s;
}

// Identifies what decides how a program is rewritten. A name an older library lacked is NULL in the apps patched with it, so they
// have to be rewritten when the library learns more.
static NSString *adapterOf(const RewriteSettings &s) {
    CC_SHA256_CTX c; CC_SHA256_Init(&c);
    auto add = [&](const std::string &t) { CC_SHA256_Update(&c, t.c_str(), (CC_LONG)t.size() + 1); };
    add(!kEmbeds ? "17" : onNewer() ? "18" : "19");        // the rules in rewrite.cpp and rewriteApp(): count up when they change
    for (auto *names : {&s.compatExports, &s.forced, &s.splitOverlaySymbols, &s.catalog}) {
        for (auto &n : std::set<std::string>(names->begin(), names->end())) add(n);
        add("");
    }
    for (auto &l : s.reexportedLibraries) add(l);
    unsigned char h[32]; CC_SHA256_Final(h, &c);
    NSMutableString *hex = [NSMutableString string]; for (unsigned char b : h) [hex appendFormat:@"%02x", b]; return hex;
}

static void addFindings(Findings &f, std::istream &in) {
    std::string line;
    while (std::getline(in, line)) {
        size_t a = line.find('\t'), b = line.find('\t', a + 1);
        if (a == std::string::npos || b == std::string::npos) continue;
        std::string kind = line.substr(0, a), leaf = line.substr(a + 1, b - a - 1), name = line.substr(b + 1);
        if (kind == "unresolved" || kind == "unavailable") f.missing[leaf].insert(name);
        if (kind == "unavailable") f.unavailable.insert(leaf);
        if (kind == "overlay") f.overlay[leaf].insert(name);
    }
}

static bool isProgram(const Bytes &d) { uint32_t type = 0; if (d.size() >= 32) memcpy(&type, d.data() + 12, 4); return type == 2; }  // MH_EXECUTE

// Asks this system about every symbol the app's binaries require from it. Loading libraries runs their initializers, so
// this happens in a process of its own.
static int probe(NSString *app) {
    auto exports = encore_cache_exports();
    struct Library { void *handle, *overlay; };
    std::map<std::string, Library> libraries;
    std::set<std::string> printed;
    auto line = [&](const char *kind, const std::string &leaf, const std::string &name) {
        std::string s = std::string(kind) + "\t" + leaf + "\t" + name;
        if (printed.insert(s).second) puts(s.c_str());
    };
    for (NSString *rel in filesBelow(app)) @autoreleasepool {
        NSString *path = [app stringByAppendingPathComponent:rel];
        if (!looksLikeMacho(path)) continue;
        ImportTable t;
        try {
            Bytes b = readFile(path);
            if (encore_has_classic_fixups(b) && !encore_is_encrypted(b)) b = encore_chain_fixups(b);
            t = encore_parse_imports(b);
        } catch (const std::runtime_error &) { continue; }
        for (auto &e : t.entries) {
            const std::string lib = encore_present_path(e.library, *exports);
            if (lib.compare(0, 16, "/System/Library/") && lib.compare(0, 9, "/usr/lib/")) continue;
            if (lib.find("EncoreApps16") != std::string::npos || !lib.compare(0, 15, "/usr/lib/encore")) continue;
            bool unlisted = !exports->listed(lib);
            if (e.weak && !unlisted) continue;
            auto it = libraries.find(lib);
            if (it == libraries.end()) {
                Library l = {dlopen(openPath(lib, *exports).c_str(), RTLD_LAZY | RTLD_LOCAL), nullptr};
                if (!lib.compare(0, 8, "/System/")) l.overlay = dlopen(("/usr/lib/swift/libswift" + lib.substr(lib.rfind('/') + 1) + ".dylib").c_str(), RTLD_LAZY | RTLD_LOCAL);
                it = libraries.emplace(lib, l).first;
            }
            const Library &l = it->second; const std::string leaf = encore_library_leaf(lib);
            const char *key = e.name.c_str() + (e.name[0] == '_');
            if (e.name == "dyld_stub_binder") continue;
            if (!l.handle) { line(e.weak ? "unresolved" : "unavailable", leaf, e.name); continue; }
            if (dlsym(l.handle, key)) continue;
            if (!e.weak && l.overlay && dlsym(l.overlay, key)) { line("overlay", leaf, e.name); if (!unlisted) continue; }
            line("unresolved", leaf, e.name);
        }
    }
    fflush(stdout);
    _exit(0);       // skip the frameworks' own teardown
}

static NSArray<NSString *> *widgetExtensions(NSString *app) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *rel in filesBelow(app)) {
        NSString *folder = rel.stringByDeletingLastPathComponent;
        if (![rel.lastPathComponent isEqual:@"Info.plist"] || ![folder.pathExtension isEqual:@"appex"]) continue;
        id extension = infoOf([app stringByAppendingPathComponent:folder])[@"NSExtension"];
        if ([extension isKindOfClass:NSDictionary.class] && [text(extension[@"NSExtensionPointIdentifier"]) isEqual:@"com.apple.widgetkit-extension"])
            [out addObject:[folder stringByAppendingString:@"/"]];
    }
    return out;
}

// Widgets made for a newer iOS mostly crash, or are killed for the memory they take, over and over. On iOS 16 their program ends
// quietly as soon as it starts, and they show nothing. On iOS 17 Encore17.dylib does that (ios17/Encore17.m).
static void endAtStart(Bytes &d) {
    auto u32 = [&](uint64_t at) -> uint32_t { if (at + 4 > d.size()) return 0; uint32_t v; memcpy(&v, d.data() + at, 4); return v; };
    static const uint32_t code[] = {0xd2800000, 0xd2800030, 0xd4001001};     // mov x0, #0; mov x16, #1 (exit); svc #0x80
    if (u32(0) != 0xfeedfacf || u32(12) != 2 /* MH_EXECUTE */) return;
    uint64_t at = 32;
    for (uint32_t i = 0, n = u32(16); i < n && u32(at + 4) >= 8; i++, at += u32(at + 4)) {
        if (u32(at) != 0x80000028 /* LC_MAIN */) continue;
        const uint64_t entry = u32(at + 8) | (uint64_t)u32(at + 12) << 32;
        if (entry >= 32 && !(entry & 3) && entry < d.size() && d.size() - entry >= sizeof code) memcpy(d.data() + entry, code, sizeof code);
        return;
    }
}

struct Signing { NSData *entitlements; NSString *identifier; bool code = false; };       // code: a file to sign

// The original entitlements plus what a rewritten binary needs, and the original identifier.
static Signing signingFor(const Bytes &d) {
    NSMutableDictionary *merged = [NSMutableDictionary dictionary]; NSString *identifier = nil;
    auto u32 = [&](size_t at) -> uint32_t { if (at + 4 > d.size()) return 0; uint32_t v; memcpy(&v, d.data() + at, 4); return v; };
    size_t at = 32, signature = 0;
    for (uint32_t i = 0, n = u32(16); i < n && u32(at + 4) >= 8; i++, at += u32(at + 4)) if (u32(at) == 0x1d) signature = u32(at + 8);
    if (signature && ntohl(u32(signature)) == 0xfade0cc0) {
        for (uint32_t i = 0, n = ntohl(u32(signature + 8)); i < n && i < 64; i++) {
            size_t blob = signature + ntohl(u32(signature + 16 + i * 8)); uint32_t size = ntohl(u32(blob + 4));
            if (size < 44 || blob + size > d.size()) continue;
            if (ntohl(u32(blob)) == 0xfade0c02 && !identifier) {            // code directory
                uint32_t offset = ntohl(u32(blob + 20));
                if (offset < size) identifier = [[NSString alloc] initWithBytes:d.data() + blob + offset length:strnlen((const char *)d.data() + blob + offset, size - offset) encoding:NSUTF8StringEncoding];
            }
            if (ntohl(u32(blob)) != 0xfade7171) continue;                   // entitlements
            id plist = [NSPropertyListSerialization propertyListWithData:[NSData dataWithBytes:d.data() + blob + 8 length:size - 8] options:0 format:nil error:nil];
            if ([plist isKindOfClass:NSDictionary.class]) [merged addEntriesFromDictionary:plist];
        }
    }
    if (onNewer()) {
        // Signed ad hoc, a program would run as one of the system's on A12 and newer. With this entitlement Dopamine and RootHide run it
        // as an app from the App Store. The others make an app crash at launch there, or its web views.
        for (NSString *k in @[@"com.apple.private.cs.debugger", @"dynamic-codesigning", @"com.apple.private.skip-library-validation",
                              @"com.apple.private.security.no-container"]) [merged removeObjectForKey:k];
        if (u32(12) == 2 /* MH_EXECUTE */) merged[@"jb.pmap_cs.custom_trust"] = @"PMAP_CS_APP_STORE";
        return {merged.count ? [NSPropertyListSerialization dataWithPropertyList:merged format:NSPropertyListXMLFormat_v1_0 options:0 error:nil] : nil, identifier, true};
    }
    // Not no-container: it replaces the app sandbox with a profile in which web views cannot start.
    [merged removeObjectForKey:@"com.apple.private.security.no-container"];
    for (NSString *k in @[@"platform-application", @"get-task-allow", @"run-unsigned-code", @"com.apple.private.skip-library-validation"]) merged[k] = @YES;
    return {[NSPropertyListSerialization dataWithPropertyList:merged format:NSPropertyListXMLFormat_v1_0 options:0 error:nil], identifier, true};
}

static void makeFolder(NSString *path);
// `stored`: the file its content was written to. The programs of a large app are 700 MB together, and iOS ends whoever keeps that in memory.
static bool isEmbedded(NSString *rel) { return [rel hasPrefix:[kEmbedded stringByAppendingString:@"/"]]; }
struct Change { NSString *path; Bytes data; Signing signing; NSString *stored = nil; };
static Bytes contentOf(const Change &c) { return c.stored ? readFile(c.stored) : c.data; }
static void keep(Change &c, NSString *folder) {
    c.stored = [folder stringByAppendingPathComponent:c.path];
    makeFolder(c.stored.stringByDeletingLastPathComponent);
    writeFile(c.stored, c.data.data(), c.data.size(), nullptr); Bytes().swap(c.data);
}

// The files of an app that change, by relative path. With `embedded`, the binaries load this package's libraries from the app, and
// it receives the install names of those that have to be there. `again`: the app was patched before, maybe by an older version.
// `folder`: where to write the changed files at once, or nil to have them in memory. It can be the app itself, if it is a copy.
static std::vector<Change> rewriteApp(NSString *app, const RewriteSettings &settings, const Findings &found, ExportSource &exports, bool verbose,
                                      std::set<std::string> *embedded, bool again = false, NSString *folder = nil) {
    std::vector<Change> changes;
    auto changed = [&](NSString *rel, Bytes data, Signing signing) {
        changes.push_back({rel, std::move(data), signing});
        if (folder) keep(changes.back(), folder);
    };
    NSArray *widgets = widgetExtensions(app);
    for (NSString *rel in filesBelow(app)) @autoreleasepool {
        // An app patched before has this package's libraries. Those are finished, and Encore16's replacements would call themselves.
        if (isEmbedded(rel)) continue;
        NSString *path = [app stringByAppendingPathComponent:rel];
        if ([rel.pathExtension isEqual:@"metallib"]) {
            MetallibResult r = encore_retarget_metallib(readFile(path));
            if (verbose && (r.converted || r.failed)) say(@"  %@: %d shaders converted%@", rel, r.converted, r.failed ? [NSString stringWithFormat:@", %d left", r.failed] : @"");
            if (!r.data.empty()) changed(rel, std::move(r.data), {});
            continue;
        }
        if (!looksLikeMacho(path)) continue;
        bool widget = false; for (NSString *w in widgets) widget |= [rel hasPrefix:w];
        RewriteReport report; bool present = false, prepared = false; Signing signing;
        auto prepare = [&] {
            Bytes image = encore_present_libraries(readFile(path), exports, present);
            if (again) {                        // the rewriter knows the libraries by their usual names
                std::map<std::string, std::string> usual; std::set<std::string> moved;
                for (auto &p : embedded ? embeddedPaths(rel, exports, true) : relocatedPaths()) usual[p.second] = p.first;
                if (embedded) for (auto &p : shortEmbeddedPaths(rel, image, exports, true)) usual[p.second] = p.first;
                image = encore_move_libraries(std::move(image), usual, moved);
            }
            return image;
        };
        try {
            Bytes out = prepare(); prepared = true; signing = signingFor(out);
            const bool program = isProgram(out);
            // The rewriter needs chained fixups. A library without them that lacks nothing stays as it is.
            Bytes chained;
            if (encore_has_classic_fixups(out) && !encore_is_encrypted(out)) {
                chained = encore_chain_fixups(out);
                if (!program && !encore_needs_rewrite(chained, settings, found, exports)) chained.clear();
            }
            const bool converted = !chained.empty();
            Bytes rewritten = encore_rewrite_macho(converted ? std::move(chained) : out, settings, found, exports, widget, report);
            // Nor is one changed that loads as it is and calls something nobody can supply: Widevine in YouTube.
            if (converted && !program && !report.redirected && !encore_needs_rewrite(encore_chain_fixups(out, true), settings, found, exports))
                throw std::runtime_error("nothing to supply");
            out = std::move(rewritten);
            if (embedded) out = moveEmbedded(std::move(out), rel, exports, *embedded);
            if (embedded && widget && !onNewer()) endAtStart(out);
            if (verbose) say(@"  %@: %d redirected, %d weak, %d stand-ins", rel, report.redirected, report.weakened, report.standIns);
            changed(rel, std::move(out), signing);
        } catch (const std::runtime_error &e) {
            if (verbose) say(@"  %@: left as it is (%@)", rel, why(e));
            Bytes original = prepared ? prepare() : readFile(path);
            // A binary that needs nothing from us (an Objective-C or prebuilt SDK framework) keeps its original file. Encrypted
            // is fine there: it was not re-signed, so iOS still decrypts it at runtime as the App Store delivered it. Only one
            // we must edit but cannot read (still encrypted) is fatal, and an extension is skipped rather than blocking the whole app.
            if (encore_is_encrypted(original) && [rel rangeOfString:@".appex/"].location == NSNotFound
                    && (encore_needs_rewrite(original, settings, found, exports) || (embedded && encore_requires(original, embeddedPaths(rel, exports)))))
                fail(@"%@ is still encrypted", rel);
            // Left as it is, but what it loads from this package is not at the system's path.
            if (embedded && !encore_is_encrypted(original)) {
                std::set<std::string> moved; signing = signingFor(original); Bytes out = moveEmbedded(std::move(original), rel, exports, moved);
                if (!moved.empty() || present) { embedded->insert(moved.begin(), moved.end()); changed(rel, std::move(out), signing); }
            } else if (present && !encore_is_encrypted(original)) { signing = signingFor(original); changed(rel, std::move(original), signing); }
        }
    }
    if (embedded && !embedded->empty()) {               // the others may need these
        embedded->insert(kCompatName.UTF8String); embedded->insert(settings.companions.begin(), settings.companions.end());
    }
    return changes;
}

// For rootful jailbreaks, after rewriteApp: points what the app loads from relocatedPaths there, in files that change anyway and others.
static void relocate(NSString *app, std::vector<Change> &changes, NSString *folder = nil) {
    std::set<std::string> moved, seen;
    for (auto &c : changes) @autoreleasepool {
        seen.insert(c.path.UTF8String);
        Bytes data = contentOf(c); std::set<std::string> here;
        if (!encore_is_macho(data)) continue;
        data = encore_move_libraries(std::move(data), relocatedPaths(), here);
        if (here.empty()) continue;
        c.data = std::move(data);
        if (folder) keep(c, folder);
    }
    for (NSString *rel in filesBelow(app)) @autoreleasepool {
        NSString *path = [app stringByAppendingPathComponent:rel];
        if (seen.count(rel.UTF8String) || !looksLikeMacho(path)) continue;
        Bytes original = readFile(path);
        if (encore_is_encrypted(original)) continue;
        std::set<std::string> found; Signing signing = signingFor(original); Bytes out = encore_move_libraries(std::move(original), relocatedPaths(), found);
        if (found.empty()) continue;
        changes.push_back({rel, std::move(out), signing});
        if (folder) keep(changes.back(), folder);
    }
}

// ---------------------------------------------------------------------------------------------- installed apps

struct App { NSString *path, *identifier, *name, *version, *minimum, *executable; int major; };
enum Condition { Store, Patched, Foreign, Unreadable };

static NSString *recordFolder(NSString *identifier) { return [[kState stringByAppendingPathComponent:@"apps"] stringByAppendingPathComponent:identifier]; }
static NSDictionary *recordOf(NSString *identifier) { return [NSDictionary dictionaryWithContentsOfFile:[recordFolder(identifier) stringByAppendingPathComponent:@"record.plist"]]; }

static Condition conditionOf(const App &a);

// The iOS its program was built for, nil if that cannot be read. The App Store thins apps for the iOS that the phone reports and puts
// that into Info.plist: Tikop runs on iOS 15, but what an "iOS 18.7" gets says 18.0 there.
static NSString *builtFor(NSString *program) {
    int fd = open(program.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return nil;
    uint32_t header[8] = {0}; Bytes d;
    bool ok = pread(fd, header, 32, 0) == 32 && header[0] == 0xFEEDFACF && header[5] < (16 << 20);
    if (ok) { d.resize(header[5]); ok = pread(fd, d.data(), d.size(), 32) == (ssize_t)d.size(); }
    close(fd);
    if (!ok) return nil;
    for (size_t at = 0, i = 0; i < header[4] && at + 16 <= d.size(); i++) {
        uint32_t c[4]; memcpy(c, d.data() + at, 16);
        if (c[1] < 8 || c[1] > d.size() - at) return nil;
        const uint32_t v = c[0] == 0x32 ? c[3] : c[0] == 0x25 ? c[2] : 0;       // LC_BUILD_VERSION, LC_VERSION_MIN_IPHONEOS
        if (v) return [NSString stringWithFormat:@"%u.%u%@", v >> 16, v >> 8 & 255, v & 255 ? [NSString stringWithFormat:@".%u", v & 255] : @""];
        at += c[1];
    }
    return nil;
}
static bool newerThanThis(NSString *version) {
    const NSOperatingSystemVersion v = systemVersion();
    NSString *own = [NSString stringWithFormat:@"%ld.%ld.%ld", (long)v.majorVersion, (long)v.minorVersion, (long)v.patchVersion];
    return [version compare:own options:NSNumericSearch] == NSOrderedDescending;
}
// Does it require iOS 17 or later, and a later one than this? One that was patched although it does not is still looked after.
static bool needsNewer(const App &a) {
    if (a.major < 17 || !newerThanThis(a.minimum)) return false;
    NSString *built = builtFor([a.path stringByAppendingPathComponent:a.executable]);
    return !built || newerThanThis(built) || conditionOf(a) == Patched;
}

static std::vector<App> installedApps() {
    std::vector<App> out; NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *uuid in [fm contentsOfDirectoryAtPath:kApps error:nil]) {
        NSString *folder = [kApps stringByAppendingPathComponent:uuid];
        for (NSString *n in [fm contentsOfDirectoryAtPath:folder error:nil]) {
            if (![n.pathExtension isEqual:@"app"]) continue;
            NSString *path = [folder stringByAppendingPathComponent:n]; NSDictionary *i = infoOf(path);
            App a = {path, text(i[@"CFBundleIdentifier"]), text(i[@"CFBundleDisplayName"] ?: i[@"CFBundleName"]), text(i[@"CFBundleVersion"]), text(i[@"MinimumOSVersion"]), text(i[@"CFBundleExecutable"]), 0};
            a.major = a.minimum.intValue;
            if (!a.name.length) a.name = n.stringByDeletingPathExtension;
            if (a.identifier.length && a.executable.length && ![a.identifier hasPrefix:@"com.apple."]) out.push_back(a);
        }
    }
    std::sort(out.begin(), out.end(), [](const App &a, const App &b) { return [a.name caseInsensitiveCompare:b.name] == NSOrderedAscending; });
    return out;
}
// Reads the load commands only: this runs for every newer app each time something is installed.
static Condition conditionOf(const App &a) {
    int fd = open([a.path stringByAppendingPathComponent:a.executable].fileSystemRepresentation, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) return Unreadable;
    uint32_t header[8] = {0}; Bytes d;
    bool ok = pread(fd, header, 32, 0) == 32 && header[0] == 0xFEEDFACF && header[5] < (16 << 20);
    if (ok) { d.resize(header[5]); ok = pread(fd, d.data(), d.size(), 32) == (ssize_t)d.size(); }
    close(fd);
    if (!ok) return Unreadable;
    bool patched = false;
    for (size_t at = 0, i = 0; i < header[4] && at + 24 <= d.size(); i++) {
        uint32_t c[6]; memcpy(c, d.data() + at, 24);
        if (c[1] < 8 || at + c[1] > d.size()) return Unreadable;
        if (c[0] == 0x2c && c[4]) return Store;             // LC_ENCRYPTION_INFO_64, cryptid
        if (c[0] == 0xc && c[2] < c[1]) {
            const char *name = (const char *)d.data() + at + c[2]; std::string library(name, strnlen(name, c[1] - c[2]));
            patched |= !library.compare(0, 15, "/usr/lib/Encore") || library.find("/encore-lite/EncoreApps16.dylib") != std::string::npos
                || library.find("/e/EncoreApps16.dylib") != std::string::npos;
        }
        at += c[1];
    }
    return patched ? Patched : Foreign;                     // Foreign: decrypted by something else, or on another library
}
static App findApp(NSString *identifier) {
    for (auto &a : installedApps()) if ([a.identifier isEqual:identifier]) return a;
    fail(@"%@ is not installed", identifier);
}
static void remove(NSString *path) { [NSFileManager.defaultManager removeItemAtPath:path error:nil]; }
static void makeFolder(NSString *path) {
    if (![NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil]) fail(@"cannot create %@", path);
}

// For the control app (tweak/app), which is not root: it reads these files in kState.
//   status.plist    the apps that need a newer iOS, and what became of each (report)
//   working.plist   what is being done at the moment
//   result.plist    how its last requests ended, by app
//   decrypting.log  what the helper says while it decrypts an app
static void tell(NSString *name, id contents) {
    NSString *path = [kState stringByAppendingPathComponent:name];
    if ([contents writeToFile:path atomically:YES]) chmod(path.fileSystemRepresentation, 0644);
}
struct Working {
    NSString *identifier;
    Working(const App &a, NSString *first) : identifier(a.identifier) { step(first); }
    ~Working() { unlink([kState stringByAppendingPathComponent:@"working.plist"].fileSystemRepresentation); }
    void step(NSString *what) { tell(@"working.plist", @{@"id": identifier, @"step": what, @"pid": @(getpid())}); }
};
// The app and its extensions.
static void stopApp(const App &a) {
    std::vector<int> pids(8192); int n = proc_listallpids(pids.data(), (int)(pids.size() * sizeof(int)));
    NSString *folder = [a.path.stringByResolvingSymlinksInPath stringByAppendingString:@"/"];
    for (int i = 0; i < n; i++) {
        char path[4096]; int length = proc_pidpath(pids[i], path, sizeof path);
        if (length > 0 && [@(path).stringByResolvingSymlinksInPath hasPrefix:folder]) kill(pids[i], SIGKILL);
    }
}

static void linkShort(NSString *app, const struct stat *like) {
    NSString *link = [app stringByAppendingPathComponent:kEmbeddedShort];
    unlink(link.fileSystemRepresentation);
    if (symlink(kEmbedded.lastPathComponent.fileSystemRepresentation, link.fileSystemRepresentation)) fail(@"cannot create %@: %s", link, strerror(errno));
    if (like) (void)lchown(link.fileSystemRepresentation, like->st_uid, like->st_gid);
}
// Dopamine's RootHide trusts our signature on an app only if this file is beside it. Without it the app does not open, and leaves no crash
// report (issues 7 and 10). TrollStore Lite makes the same file: one that was there before stays when the app is restored.
static NSString *trustMarker(const App &a) { return [a.path.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"_TrollStoreLite"]; }
// Earlier builds of this fork wrote this into the file, and did not record that they had made it.
static bool oldTrustMarker(const App &a) {
    return [[NSData dataWithContentsOfFile:trustMarker(a)] isEqual:[@"encore-lite\n" dataUsingEncoding:NSUTF8StringEncoding]];
}
static bool makeTrustMarker(const App &a) {             // says whether it is ours
    if (ENCORE_JAILBREAK != ENCORE_ROOTHIDE) return false;
    int fd = open(trustMarker(a).fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
    if (fd < 0) { if (errno != EEXIST) fail(@"cannot create %@: %s", trustMarker(a), strerror(errno)); return oldTrustMarker(a); }
    close(fd);
    return true;
}

// The libraries look for the jailbreak's function hook. Its folder has a new name after each RootHide jailbreak.
static void noteRoot(const App &a, const struct stat &like) {
    if (ENCORE_JAILBREAK != ENCORE_ROOTHIDE) return;
    const char *root = jailbreakRoot().fileSystemRepresentation;
    writeFile([[a.path stringByAppendingPathComponent:kEmbedded] stringByAppendingPathComponent:kRootNote], root, strlen(root), &like);
}
// Copies the package's files an app needs into it: `names` is relative to kLibraries and to kEmbedded.
static void embed(const App &a, NSArray<NSString *> *names) {
    struct stat like, folder;
    if (stat([a.path stringByAppendingPathComponent:a.executable].fileSystemRepresentation, &like) || stat(a.path.fileSystemRepresentation, &folder)) fail(@"%@ cannot be read", a.name);
    for (NSString *name in names) @autoreleasepool {
        NSString *rel = [kEmbedded stringByAppendingPathComponent:name], *at = a.path;
        for (NSString *part in rel.stringByDeletingLastPathComponent.pathComponents) {
            at = [at stringByAppendingPathComponent:part];
            if (!mkdir(at.fileSystemRepresentation, 0755)) (void)lchown(at.fileSystemRepresentation, folder.st_uid, folder.st_gid);
            else if (errno != EEXIST) fail(@"cannot create %@: %s", at, strerror(errno));
        }
        Bytes b = readFile([kLibraries stringByAppendingPathComponent:name]);
        writeFile([a.path stringByAppendingPathComponent:rel], b.data(), b.size(), &like);
    }
    if (names.count) { linkShort(a.path, &folder); noteRoot(a, like); }
}
// The hash of a library without what RootHide changes in the jailbreak's files as they are loaded: it writes a random number
// behind the first section's segment name ("__TEXT" fills 6 of its 16 bytes) and signs the file again.
static NSString *contentHash(NSString *path) {
    Bytes b = readFile(path);
    auto u32 = [&](size_t at) { uint32_t v = 0; if (at + 4 <= b.size()) memcpy(&v, b.data() + at, 4); return v; };
    size_t at = 32, number = 0, signature = 0;
    if (u32(0) == 0xfeedfacf) for (uint32_t i = 0, n = u32(16); i < n && u32(at + 4) >= 8; i++, at += u32(at + 4)) {
        if (u32(at) == 0x19 && u32(at + 64) && !number) number = at + 72 + 24;
        if (u32(at) == 0x1d) signature = u32(at + 8);
    }
    if (number && number + 8 <= b.size()) memset(b.data() + number, 0, 8);
    if (signature && signature < b.size()) b.resize(signature);
    return sha256(b);
}
// Identifies the version of the embedded files: a line for each, then the jailbreak's folder on RootHide.
static NSString *digestOf(NSArray<NSString *> *names) {
    static NSMutableDictionary<NSString *, NSString *> *known = [NSMutableDictionary dictionary];       // asked for each app, and they are large
    NSMutableString *s = [NSMutableString string];
    @synchronized (known) { for (NSString *n in names) {
        if (!known[n]) known[n] = contentHash([kLibraries stringByAppendingPathComponent:n]);
        [s appendFormat:@"%@ %@\n", known[n], n];
    } }
    if (ENCORE_JAILBREAK == ENCORE_ROOTHIDE) [s appendString:jailbreakRoot()];
    return s;
}

// Splits that behind the last line of a file.
static size_t filesEnd(NSString *digest) { NSRange r = [digest rangeOfString:@"\n" options:NSBackwardsSearch]; return r.length ? NSMaxRange(r) : 0; }
static bool sameFiles(NSString *a, NSString *b) { return [[a substringToIndex:filesEnd(a)] isEqual:[b substringToIndex:filesEnd(b)]]; }

// Fails unless all the kept files are there.
static void requireKept(const App &a, NSDictionary *record) {
    if (record[@"discarded"]) fail(@"the App Store files of %@ were deleted: get it from the App Store again", a.name);
    NSString *originals = [recordFolder(a.identifier) stringByAppendingPathComponent:@"originals"];
    for (NSString *rel in record[@"files"])
        if (access([originals stringByAppendingPathComponent:rel].fileSystemRepresentation, R_OK)) fail(@"the kept copy of %@ is missing", rel);
}
// Puts the kept files back. The main program goes last in both directions, so its state tells whether a swap finished.
static void putBack(const App &a, NSDictionary *record) {
    requireKept(a, record);
    NSString *originals = [recordFolder(a.identifier) stringByAppendingPathComponent:@"originals"];
    for (NSString *rel in record[@"files"]) @autoreleasepool {
        // Until 0.4.5 an update of the package listed our own libraries as files of the app. If the App Store's files were back
        // already their folder was gone, and the app could never be adapted again (Gemini, eBay, Kindle).
        if (isEmbedded(rel)) continue;
        NSString *from = [originals stringByAppendingPathComponent:rel]; struct stat st;
        if (stat(from.fileSystemRepresentation, &st)) fail(@"the kept copy of %@ is missing", rel);
        Bytes b = readFile(from);
        writeFile([a.path stringByAppendingPathComponent:rel], b.data(), b.size(), &st);
    }
    if ([record[@"trustMarker"] boolValue] || oldTrustMarker(a)) unlink(trustMarker(a).fileSystemRepresentation);
    if (![record[@"embedded"] count]) return;
    unlink([a.path stringByAppendingPathComponent:kEmbeddedShort].fileSystemRepresentation);
    remove([a.path stringByAppendingPathComponent:kEmbedded]);
    rmdir([a.path stringByAppendingPathComponent:kEmbedded.stringByDeletingLastPathComponent].fileSystemRepresentation);     // if nothing else is in it
}
static bool describes(NSDictionary *record, const App &a) { return [a.path isEqual:record[@"path"]] && [a.version isEqual:record[@"version"]]; }

static void writeSigned(std::vector<Change> &changes, NSString *folder, NSString *work) {
    for (auto &c : changes) @autoreleasepool {
        NSString *path = [folder stringByAppendingPathComponent:c.path];
        if (!c.stored) keep(c, folder);
        if (!c.signing.code) continue;
        NSString *plist = [work stringByAppendingPathComponent:@"entitlements.plist"], *with = @"-S";
        if (c.signing.entitlements) {
            if (![c.signing.entitlements writeToFile:plist atomically:NO]) fail(@"cannot write %@", plist);
            with = [with stringByAppendingString:forTool(plist)];
        }
        NSString *identifier = c.signing.identifier.length ? c.signing.identifier : c.path.lastPathComponent;
        if (run(@[kSigner, with, @"-Cadhoc", [@"-I" stringByAppendingString:identifier], forTool(path)])) fail(@"cannot sign %@", c.path);
    }
}

// Rewrites a patched app for this version of the package. Its programs are decrypted already, and until the new files are all
// signed the app stays as it is. If this fails it keeps working the way it did.
static void updateApp(const App &a, NSDictionary *record, const RewriteSettings &settings) {
    say(@"%@ %@: bringing it up to date", a.name, a.version);
    Working working(a, @"Updating");
    NSString *work = [NSString stringWithFormat:@"%@/encore-patch-%d", kWork, getpid()], *folder = recordFolder(a.identifier);
    NSString *next = [work stringByAppendingPathComponent:@"new"], *previous = [work stringByAppendingPathComponent:@"previous"];
    remove(work); makeFolder(next); makeFolder(previous); chmod(work.fileSystemRepresentation, 0700);
    try {
        NSString *findings = [work stringByAppendingPathComponent:@"findings.tsv"];
        if (run(@[NSBundle.mainBundle.executablePath, @"probe", a.path], findings)) fail(@"the check did not finish");
        Findings found; { std::ifstream in(findings.fileSystemRepresentation); addFindings(found, in); }
        auto exports = encore_cache_exports();
        std::set<std::string> libraries;
        std::vector<Change> changes = rewriteApp(a.path, settings, found, *exports, false, kEmbeds ? &libraries : nullptr, true, next);
        if (!kEmbeds) relocate(a.path, changes, next);
        changes.erase(std::remove_if(changes.begin(), changes.end(), [&](const Change &c) {
            @autoreleasepool { return readFile([a.path stringByAppendingPathComponent:c.path]) == contentOf(c); }
        }), changes.end());
        NSMutableArray *names = [record[@"files"] mutableCopy], *changed = [NSMutableArray array];
        [names removeObject:a.executable];
        [names filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSString *rel, NSDictionary *) { return !isEmbedded(rel); }]];
        for (auto &c : changes) {
            if (![c.path isEqual:a.executable]) [changed addObject:c.path];
            if ([names containsObject:c.path] || [c.path isEqual:a.executable]) continue;
            if (record[@"discarded"]) { [names addObject:c.path]; continue; }
            NSString *to = [[folder stringByAppendingPathComponent:@"originals"] stringByAppendingPathComponent:c.path]; makeFolder(to.stringByDeletingLastPathComponent);
            remove(to);
            if (copyfile([a.path stringByAppendingPathComponent:c.path].fileSystemRepresentation, to.fileSystemRepresentation, nullptr, COPYFILE_ALL | COPYFILE_CLONE)) fail(@"cannot keep %@: %s", c.path, strerror(errno));
            [names addObject:c.path];
        }
        if (changes.size() > changed.count) [changed addObject:a.executable];
        [names addObject:a.executable];
        writeSigned(changes, next, work);

        NSMutableDictionary *entry = [record mutableCopy]; NSString *file = [folder stringByAppendingPathComponent:@"record.plist"];
        NSMutableArray *embedded = [NSMutableArray arrayWithArray:record[@"embedded"] ?: @[]];
        for (auto &l : libraries) if (![embedded containsObject:@(fileName(l).c_str())]) [embedded addObject:@(fileName(l).c_str())];
        entry[@"files"] = names; entry[@"embedded"] = embedded;
        if (![entry writeToFile:file atomically:YES]) fail(@"cannot write the record");
        if (changed.count) stopApp(a);
        auto swap = [&](NSString *from, NSString *rel) {
            NSString *to = [a.path stringByAppendingPathComponent:rel]; struct stat st;
            if (stat(to.fileSystemRepresentation, &st)) fail(@"%@ disappeared", rel);
            Bytes b = readFile([from stringByAppendingPathComponent:rel]); writeFile(to, b.data(), b.size(), &st);
        };
        size_t done = 0;
        try {
            if (makeTrustMarker(a)) entry[@"trustMarker"] = @YES;
            embed(a, embedded);
            for (NSString *rel in changed) @autoreleasepool {
                NSString *to = [previous stringByAppendingPathComponent:rel]; makeFolder(to.stringByDeletingLastPathComponent);
                if (copyfile([a.path stringByAppendingPathComponent:rel].fileSystemRepresentation, to.fileSystemRepresentation, nullptr, COPYFILE_ALL | COPYFILE_CLONE)) fail(@"cannot keep %@: %s", rel, strerror(errno));
                swap(next, rel); done++;
            }
        } catch (const std::exception &) { while (done) swap(previous, changed[--done]); throw; }
        entry[@"adapter"] = adapterOf(settings); entry[@"library"] = kEmbeds ? digestOf(embedded) : sha256(kCompat); entry[@"date"] = NSDate.date;
        if (![entry writeToFile:file atomically:YES]) fail(@"cannot write the record");
        say(@"  %lu files changed", (unsigned long)changed.count);
    } catch (...) { remove(work); throw; }
    remove(work);
}

// Dopamine makes our re-signed programs platform binaries, and iOS lets those load nothing that still has the App Store's signature.
static bool signsEverything() {
    static const bool yes = (ENCORE_JAILBREAK == ENCORE_ROOTLESS && [@"/var/jb".stringByResolvingSymlinksInPath containsString:@"/dopamine-"])
        || (onRootHide16() && !access(jailbreakPath(@"/basebin/jbctl").fileSystemRepresentation, F_OK));
    return yes;
}
// Has it a signature that is not ad hoc? Libraries can have the App Store's without being encrypted.
static bool signedByStore(const Bytes &d) {
    auto u32 = [&](uint64_t at) -> uint32_t { if (at + 4 > d.size()) return 0; uint32_t v; memcpy(&v, d.data() + at, 4); return v; };
    uint64_t at = 32, signature = 0;
    for (uint32_t i = 0, n = u32(16); i < n && u32(at + 4) >= 8; i++, at += u32(at + 4)) if (u32(at) == 0x1d) signature = u32(at + 8);
    if (!signature || ntohl(u32(signature)) != 0xfade0cc0) return false;
    for (uint32_t i = 0, n = ntohl(u32(signature + 8)); i < n && i < 64; i++) {
        uint64_t blob = signature + ntohl(u32(signature + 16 + (uint64_t)i * 8));
        if (ntohl(u32(blob)) == 0xfade0c02) return !(ntohl(u32(blob + 12)) & 2 /* CS_ADHOC */);
    }
    return false;
}
// The binaries of an app that a re-signed program may load but the App Store signed. Not those of an extension whose own program is
// the App Store's: it is no platform binary. `changing`: files that are about to be signed again.
static NSArray<NSString *> *storeLibraries(const App &a, NSSet<NSString *> *changing) {
    NSMutableArray *out = [NSMutableArray array]; NSMutableDictionary<NSString *, NSNumber *> *ours = [NSMutableDictionary dictionary];
    auto resigned = [&](NSString *rel) {
        NSString *path = [a.path stringByAppendingPathComponent:rel];
        return [changing containsObject:rel] || (looksLikeMacho(path) && !signedByStore(readFile(path)))
            || (isUniversal(path) && !signedByStore(arm64Part(readFile(path))));
    };
    for (NSString *rel in filesBelow(a.path)) @autoreleasepool {
        NSString *path = [a.path stringByAppendingPathComponent:rel];
        if ([rel isEqual:a.executable] || !(looksLikeMacho(path) || isUniversal(path)) || resigned(rel)) continue;
        NSRange inside = [rel rangeOfString:@".appex/"];
        if (inside.location != NSNotFound) {
            NSString *extension = [rel substringToIndex:NSMaxRange(inside) - 1];
            if (!ours[extension]) {
                NSString *program = text(infoOf([a.path stringByAppendingPathComponent:extension])[@"CFBundleExecutable"]);
                ours[extension] = @(program.length && resigned([extension stringByAppendingPathComponent:program]));
            }
            if (!ours[extension].boolValue) continue;
        }
        [out addObject:rel];
    }
    return out;
}

// Brings only the embedded files up to date. false if they are; `force` copies them even then, in case they were damaged.
static bool updateLibraries(const App &a, NSDictionary *record, bool force = false) {
    if (!kEmbeds || ![record[@"embedded"] count]) return false;
    NSString *now = digestOf(record[@"embedded"]);
    if (!force && [now isEqual:record[@"library"]]) return false;
    Working working(a, @"Updating");
    if (force) stopApp(a);                  // a running one would go on with the old ones
    embed(a, record[@"embedded"]);
    NSMutableDictionary *updated = [record mutableCopy]; updated[@"library"] = now; if (force) updated[@"date"] = NSDate.date;
    if (![updated writeToFile:[recordFolder(a.identifier) stringByAppendingPathComponent:@"record.plist"] atomically:YES]) fail(@"cannot write the record");
    say(@"%@: libraries %s", a.name, force ? "copied again" : "updated");
    return true;
}

// `settle`: accept libraries that could not be decrypted. The app may not need them at launch.
static void patchApp(const App &a, bool settle = false) {
    if (!needsNewer(a)) fail(@"%@ supports this iOS already", a.name);
    if (a.major >= 26) fail(@"%@ needs iOS %@: this iOS cannot open its encryption", a.name, a.minimum);
    switch (conditionOf(a)) {
    case Patched: {
        NSDictionary *record = recordOf(a.identifier);
        if (record && describes(record, a)) {
            RewriteSettings settings = settingsFrom(kData, kCompat);
            if (![record[@"adapter"] isEqual:adapterOf(settings)]) { updateApp(a, record, settings); return; }
            if (updateLibraries(a, record)) return;
        }
        fail(@"%@ is patched already", a.name);
    }
    case Foreign: fail(@"%@ is not as the App Store delivered it", a.name);
    case Unreadable: fail(@"%@ cannot be read", a.name);
    case Store: break;
    }
    say(@"%@ %@", a.name, a.version);
    Working working(a, @"Decrypting");
    // Its program is original but there is a record: an earlier swap was cut off, and some files are already replaced.
    if (NSDictionary *unfinished = recordOf(a.identifier); unfinished && describes(unfinished, a)) putBack(a, unfinished);
    NSString *work = [NSString stringWithFormat:@"%@/encore-patch-%d", kWork, getpid()], *copy = [work stringByAppendingPathComponent:a.path.lastPathComponent];
    remove(work); makeFolder(work); chmod(work.fileSystemRepresentation, 0700);
    // A new file each time, so that the control app can tell it from the one it was reading.
    NSString *log = [kState stringByAppendingPathComponent:@"decrypting.log"]; unlink(log.fileSystemRepresentation);
    if (int fd = open(log.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644); fd >= 0) { fchmod(fd, 0644); close(fd); }
    try {
        unsigned long long size = 0;
        for (NSString *rel in filesBelow(a.path)) size += [NSFileManager.defaultManager attributesOfItemAtPath:[a.path stringByAppendingPathComponent:rel] error:nil].fileSize;
        struct statfs fs; if (!statfs("/private/var", &fs) && (unsigned long long)fs.f_bavail * fs.f_bsize < size + (300ULL << 20)) fail(@"not enough free space");

        stopApp(a);                         // a running copy would be reused instead of launched
        say(@"  decrypting");
        int status = run(@[kHelper, @"-v", @"decrypt", @"--out-dir", a.identifier, a.path, work], log);
        if (status || !looksLikeMacho([copy stringByAppendingPathComponent:a.executable])) fail(@"decryption failed (%d)", status);

        // What gets signed again is one program: keep only the part of a universal library that apps load.
        if (kEmbeds) for (NSString *rel in filesBelow(copy)) @autoreleasepool {
            NSString *path = [copy stringByAppendingPathComponent:rel]; struct stat st;
            if (!isUniversal(path) || stat(path.fileSystemRepresentation, &st)) continue;
            Bytes part = arm64Part(readFile(path));
            if (!part.empty()) writeFile(path, part.data(), part.size(), &st);
        }

        RewriteSettings settings = settingsFrom(kData, kCompat);
        std::set<std::string> libraries;
        say(@"  checking what this iOS lacks"); working.step(@"Checking");
        NSString *findings = [work stringByAppendingPathComponent:@"findings.tsv"];
        if (run(@[NSBundle.mainBundle.executablePath, @"probe", copy], findings)) fail(@"the check did not finish");
        Findings found; { std::ifstream in(findings.fileSystemRepresentation); addFindings(found, in); }
        auto exports = encore_cache_exports();
        std::vector<Change> changes = rewriteApp(copy, settings, found, *exports, true, kEmbeds ? &libraries : nullptr, false, copy);
        if (!kEmbeds) relocate(copy, changes, copy);
        bool main = false; for (auto &c : changes) main |= [c.path isEqual:a.executable];
        if (!main) fail(@"its program could not be rewritten");
        int unsettled = 0; NSMutableSet *changing = [NSMutableSet set];
        for (auto &c : changes) [changing addObject:c.path];
        if (kEmbeds) for (NSString *rel in storeLibraries(a, changing)) @autoreleasepool {
            Bytes plain = readFile([copy stringByAppendingPathComponent:rel]);
            if (!encore_is_encrypted(plain)) { say(@"  %@: signed again", rel); Signing s = signingFor(plain); changes.push_back({rel, std::move(plain), s}); keep(changes.back(), copy); continue; }
            if (signsEverything() && !settle) fail(@"%@ is still encrypted", rel);
            say(@"  %@: still encrypted", rel); unsettled++;
        }

        say(@"  signing %zu files", changes.size()); working.step(@"Signing");
        NSMutableArray *names = [NSMutableArray array];
        for (auto &c : changes) if (![c.path isEqual:a.executable]) [names addObject:c.path];
        [names addObject:a.executable];
        writeSigned(changes, copy, work);

        // Keep the App Store files, then swap. The record is complete before the first file changes.
        NSString *record = recordFolder(a.identifier), *originals = [record stringByAppendingPathComponent:@"originals"];
        remove(record); makeFolder(originals); chmod(originals.fileSystemRepresentation, 0700);
        for (NSString *rel in names) {
            NSString *to = [originals stringByAppendingPathComponent:rel]; makeFolder(to.stringByDeletingLastPathComponent);
            if (copyfile([a.path stringByAppendingPathComponent:rel].fileSystemRepresentation, to.fileSystemRepresentation, nullptr, COPYFILE_ALL | COPYFILE_CLONE)) fail(@"cannot keep %@: %s", rel, strerror(errno));
        }
        NSMutableArray *embedded = [NSMutableArray array];
        for (auto &l : libraries) [embedded addObject:@(fileName(l).c_str())];
        if (kEmbeds) [embedded addObjectsFromArray:markersOf(a.identifier)];
        // The marker is made first and the record says so: an app that is given back does not keep it.
        NSDictionary *entry = @{@"trustMarker": @(makeTrustMarker(a)), @"path": a.path, @"version": a.version, @"files": names, @"embedded": embedded,
                                @"library": kEmbeds ? digestOf(embedded) : sha256(kCompat), @"adapter": adapterOf(settings), @"allSigned": @(unsettled), @"date": NSDate.date};
        if (![entry writeToFile:[record stringByAppendingPathComponent:@"record.plist"] atomically:YES]) fail(@"cannot write the record");
        stopApp(a);
        try {
            embed(a, embedded);
            for (NSString *rel in names) @autoreleasepool {
                NSString *to = [a.path stringByAppendingPathComponent:rel]; struct stat st;
                if (stat(to.fileSystemRepresentation, &st)) fail(@"%@ disappeared", rel);
                Bytes b = readFile([copy stringByAppendingPathComponent:rel]);
                writeFile(to, b.data(), b.size(), &st);
            }
        } catch (const std::exception &) { putBack(a, entry); throw; }
        say(@"  done");
    } catch (...) {                         // the reason is often in the helper's log: keep the last one
        copyfile(log.fileSystemRepresentation, kDecryptLog.fileSystemRepresentation, nullptr, COPYFILE_DATA);
        chmod(kDecryptLog.fileSystemRepresentation, 0644);
        if (!recordOf(a.identifier)) remove(recordFolder(a.identifier));       // copies, of files that were not replaced
        remove(work); throw;
    }
    remove(work);
}

static NSString *statePath(NSString *name) { return [kState stringByAppendingPathComponent:name]; }
static void setSkipped(NSString *identifier, bool skipped);
// `leave`: the user wants it that way, so it is not patched again by itself.
static void restoreApp(NSString *identifier, bool leave) {
    NSDictionary *record = recordOf(identifier);
    if (!record) fail(@"no App Store files kept for %@", identifier);
    App a = findApp(identifier);
    if (!describes(record, a)) { remove(recordFolder(identifier)); fail(@"%@ was reinstalled or updated since; nothing to restore", a.name); }
    requireKept(a, record);                 // before the app is stopped, and before finishRestoring() would try it on each run
    Working working(a, @"Restoring");
    stopApp(a);
    // Should this be cut off, the next run finishes it (finishRestoring).
    NSMutableDictionary *begun = [record mutableCopy]; begun[@"restoring"] = @(leave);
    if (![begun writeToFile:[recordFolder(identifier) stringByAppendingPathComponent:@"record.plist"] atomically:YES]) fail(@"cannot write the record");
    putBack(a, record);
    if (leave) setSkipped(identifier, true);
    remove(recordFolder(identifier));
    say(@"%@ is back to its App Store files", a.name);
}
static void finishRestoring() {
    for (auto &a : installedApps()) @autoreleasepool {
        NSDictionary *record = recordOf(a.identifier);
        if (!record[@"restoring"] || !describes(record, a)) continue;
        try { restoreApp(a.identifier, [record[@"restoring"] boolValue]); } catch (const std::exception &e) { say(@"%@: not restored: %@", a.name, why(e)); }
    }
}

// An update of the package reaches apps that carry its libraries only when they are copied again.
static void refreshEmbedded(const std::vector<App> &apps, bool manual) {
    if (!kEmbeds) return;
    for (auto &a : apps) @autoreleasepool {
        NSDictionary *record = recordOf(a.identifier);
        if (!record || !describes(record, a) || conditionOf(a) != Patched) continue;
        try {
            if (makeTrustMarker(a) && ![record[@"trustMarker"] boolValue]) {     // adapted by an older version, which did not record it
                NSMutableDictionary *marked = [record mutableCopy]; marked[@"trustMarker"] = @YES; record = marked;
                if (![marked writeToFile:[recordFolder(a.identifier) stringByAppendingPathComponent:@"record.plist"] atomically:YES]) fail(@"cannot write the record");
                say(@"%@: marked as trusted", a.name);
            }
            if (![record[@"embedded"] count]) continue;
            NSString *now = digestOf(record[@"embedded"]), *then = text(record[@"library"]);
            if (!manual || sameFiles(now, then)) { updateLibraries(a, record); continue; }
            // The user decides about the libraries, but those in the app have to find the jailbreak.
            NSString *root = [now substringFromIndex:filesEnd(now)]; struct stat like;
            if ([root isEqual:[then substringFromIndex:filesEnd(then)]]) continue;
            if (stat([a.path stringByAppendingPathComponent:a.executable].fileSystemRepresentation, &like)) fail(@"%@ cannot be read", a.name);
            noteRoot(a, like);
            NSMutableDictionary *updated = [record mutableCopy]; updated[@"library"] = [[then substringToIndex:filesEnd(then)] stringByAppendingString:root];
            if (![updated writeToFile:[recordFolder(a.identifier) stringByAppendingPathComponent:@"record.plist"] atomically:YES]) fail(@"cannot write the record");
        } catch (const std::exception &e) { say(@"%@: libraries not updated: %@", a.name, why(e)); }
    }
}

static NSString *const kStopped = @"iOS stopped it before it was finished, probably because memory was short";
static NSString *buildOf(const App &a) { return [NSString stringWithFormat:@"%@ %@", a.path, a.version]; }

// What this version patches with. nil if its files cannot be read: then no app counts as outdated.
static NSString *adapterNow() {
    static NSString *const adapter = []() -> NSString * {
        try { return adapterOf(settingsFrom(kData, kCompat)); } catch (const std::exception &) { return nil; }
    }();
    return adapter;
}
// Whether this version would change a patched app: its programs, or the libraries in it.
static bool outdated(const App &a, NSDictionary *record) {
    if (!record || !describes(record, a)) return false;
    if (adapterNow() && ![record[@"adapter"] isEqual:adapterNow()]) return true;
    if (!kEmbeds || ![record[@"embedded"] count]) return false;
    try { return !sameFiles(digestOf(record[@"embedded"]), text(record[@"library"])); } catch (const std::exception &) { return false; }
}
// How failures.plist names the update of a patched app.
static NSString *updateOf(const App &a, NSString *adapter) { return [NSString stringWithFormat:@"%@ %@", buildOf(a), adapter]; }

// The space that the kept files of an app take.
static unsigned long long keptBytes(NSString *identifier) {
    NSString *folder = [recordFolder(identifier) stringByAppendingPathComponent:@"originals"]; unsigned long long size = 0;
    for (NSString *rel in [NSFileManager.defaultManager enumeratorAtPath:folder]) @autoreleasepool {
        struct stat st; if (!lstat([folder stringByAppendingPathComponent:rel].fileSystemRepresentation, &st) && S_ISREG(st.st_mode)) size += (unsigned long long)st.st_blocks * 512;
    }
    return size;
}
// Frees that space. The app keeps working, but cannot be restored.
static void discardKept(const App &a) {
    NSString *folder = recordFolder(a.identifier); NSDictionary *record = recordOf(a.identifier);
    if (!record && access(folder.fileSystemRepresentation, F_OK)) fail(@"no App Store files kept for %@", a.name);
    if (!record || !describes(record, a)) { remove(folder); return; }          // copied before a patch that failed, or of another version
    // As the App Store delivered it, with a record: a swap was cut off, and the next one starts from the kept files.
    if (conditionOf(a) == Store) fail(@"%@ still needs them, patch it first", a.name);
    NSMutableDictionary *updated = [record mutableCopy]; updated[@"discarded"] = @YES;
    if (![updated writeToFile:[folder stringByAppendingPathComponent:@"record.plist"] atomically:YES]) fail(@"cannot write the record");
    remove([folder stringByAppendingPathComponent:@"originals"]);
}

// What the control app shows. `state`: unsupported, waiting, restored, failed, patched, outdated (patched by a version
// that did it differently or had other libraries; with a `reason` if the update failed), elsewhere, changed or unreadable.
// Always about what is installed now, and by one thread at a time (NewApps): an older list must not replace a newer one.
static void report() {
    static std::mutex one; std::lock_guard<std::mutex> lock(one);
    NSArray *skipped = [NSArray arrayWithContentsOfFile:statePath(@"skip.plist")];
    NSDictionary *failures = [NSDictionary dictionaryWithContentsOfFile:statePath(@"failures.plist")];
    NSMutableArray *out = [NSMutableArray array];
    for (auto &a : installedApps()) @autoreleasepool {
        if (!needsNewer(a) || access(a.path.fileSystemRepresentation, F_OK)) continue;
        NSDictionary *record = recordOf(a.identifier), *failure = failures[a.identifier];
        const bool ours = record && describes(record, a);
        const Condition c = conditionOf(a); NSString *state = @"unreadable";
        if (c == Unreadable && access([a.path stringByAppendingPathComponent:a.executable].fileSystemRepresentation, F_OK)) continue;  // still arriving
        const bool old = c == Patched && outdated(a, record);
        const bool busy = [[NSDictionary dictionaryWithContentsOfFile:statePath(@"working.plist")][@"id"] isEqual:a.identifier]
            && [failure[@"reason"] isEqual:kStopped];              // counted before it started: no failure yet
        const bool failed = !busy && (old || c == Store) && [failure[@"build"] isEqual:old && adapterNow() ? updateOf(a, adapterNow()) : buildOf(a)];
        if (c == Patched) state = old ? @"outdated" : ours ? @"patched" : @"elsewhere";
        else if (c == Foreign) state = @"changed";
        else if (a.major >= 26) state = @"unsupported";
        else if (c == Store) state = [skipped containsObject:a.identifier] ? @"restored" : failed ? @"failed" : @"waiting";
        NSMutableDictionary *entry = [@{@"id": a.identifier, @"name": a.name, @"minimum": a.minimum, @"state": state, @"restorable": @(ours && c != Store && !record[@"discarded"]),
                                        @"kept": @(keptBytes(a.identifier))} mutableCopy];
        entry[@"version"] = text(infoOf(a.path)[@"CFBundleShortVersionString"] ?: a.version);
        if (c == Patched && ours && [record[@"date"] isKindOfClass:NSDate.class]) entry[@"date"] = record[@"date"];
        if (failed) { entry[@"reason"] = text(failure[@"reason"]); entry[@"tries"] = @([failure[@"tries"] intValue]); }
        [out addObject:entry];
    }
    tell(@"status.plist", out);
}

// Tells EncoreLaunch which apps not to hold back, although they are as the App Store delivered them: those the user restored, and
// those that failed `tries` times, with the reason. Paths, because an update of an app has another one and is new again.
static void publish(const std::vector<App> &apps, NSArray *skipped, NSDictionary *failures, int tries) {
    NSMutableArray *left = [NSMutableArray array]; NSMutableDictionary *failed = [NSMutableDictionary dictionary], *names = [NSMutableDictionary dictionary];
    for (auto &a : apps) {
        names[a.identifier] = a.name;
        NSDictionary *failure = failures[a.identifier];
        if ([skipped containsObject:a.identifier]) [left addObject:a.path];
        else if ([failure[@"build"] isEqual:buildOf(a)] && [failure[@"tries"] intValue] >= tries) { [left addObject:a.path]; failed[a.path] = text(failure[@"reason"]); }
    }
    [@{@"left": left, @"failed": failed} writeToFile:kLaunchState atomically:YES];
    chmod(kLaunchState.fileSystemRepresentation, 0644);
    [names writeToFile:statePath(@"names.plist") atomically:YES];       // of what is installed, for the list in the control app
    report();
}
static void publishNow() {
    publish(installedApps(), [NSArray arrayWithContentsOfFile:statePath(@"skip.plist")], [NSDictionary dictionaryWithContentsOfFile:statePath(@"failures.plist")], 3);
}

// Versions before 0.3.2 left libraries alone that needed no rewriting, and 0.3.2 universal ones. Such an app goes back to its App Store files, to be patched anew.
static void undoHalfSigned(const App &a) {
    NSDictionary *record = recordOf(a.identifier);
    if (!signsEverything() || !record || record[@"allSigned"] || record[@"discarded"] || !describes(record, a) || conditionOf(a) != Patched) return;
    if (storeLibraries(a, nil).count) { say(@"%@: patching it again, its libraries were not all signed", a.name); stopApp(a); putBack(a, record); return; }
    NSMutableDictionary *checked = [record mutableCopy]; checked[@"allSigned"] = @0;
    [checked writeToFile:[recordFolder(a.identifier) stringByAppendingPathComponent:@"record.plist"] atomically:YES];
}

// Adapts one app in a process of its own. If iOS ends that one, the apps after it still get their turn, and its memory is free again.
static void separately(const App &a, bool update, bool settle) {
    NSString *reason = [NSString stringWithFormat:@"%@/encore-patch-reason-%d", kWork, getpid()];
    unlink(reason.fileSystemRepresentation);
    int status = run(@[NSBundle.mainBundle.executablePath, @"one", a.identifier, update ? @"update" : settle ? @"settle" : @"patch", reason]);
    NSString *said = [NSString stringWithContentsOfFile:reason encoding:NSUTF8StringEncoding error:nil];
    unlink(reason.fileSystemRepresentation);
    if (!status) return;
    unlink(statePath(@"working.plist").fileSystemRepresentation);              // an ended one could not remove it
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:kWork error:nil])        // what an ended one left
        if ([name hasPrefix:@"encore-patch-"]) remove([kWork stringByAppendingPathComponent:name]);
    if (said.length) fail(@"%@", said);
    if (status == 128 + SIGKILL) fail(@"%@", kStopped);
    fail(@"encore-patch ended unexpectedly (%d)", status);
}
static int one(NSString *identifier, NSString *what, NSString *reason) {
    try {
        App a = findApp(identifier);
        if ([what isEqual:@"update"]) updateApp(a, recordOf(identifier), settingsFrom(kData, kCompat));
        else patchApp(a, [what isEqual:@"settle"]);
        return 0;
    } catch (const std::exception &e) {
        [why(e) writeToFile:reason atomically:YES encoding:NSUTF8StringEncoding error:nil];
        return 1;
    }
}

// Changes when an app arrives, is updated or goes.
static struct timespec appsChanged() { struct stat st; return stat(kApps.fileSystemRepresentation, &st) ? timespec{} : st.st_mtimespec; }

static void setSkipped(NSString *identifier, bool skipped) {
    NSString *path = statePath(@"skip.plist");
    NSMutableArray *list = [NSMutableArray arrayWithContentsOfFile:path] ?: [NSMutableArray array];
    [list removeObject:identifier]; if (skipped) [list addObject:identifier];
    makeFolder(kState); [list writeToFile:path atomically:YES];
    publishNow();
}

// Keeps the newest lines of the log. In place, because launchd has it open for us (automatic() makes that append).
static void shortenLog(off_t most = 256 << 10, size_t keep = 192 << 10) {
    int fd = open(kLog.fileSystemRepresentation, O_RDWR | O_NOFOLLOW | O_CLOEXEC); struct stat st;
    if (fd < 0) return;
    if (!fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_size > most) {
        std::string end(keep, 0); ssize_t got = keep ? pread(fd, &end[0], keep, st.st_size - (off_t)keep) : 0;
        if (got == (ssize_t)keep) {
            size_t line = end.find('\n'); end.erase(0, line == std::string::npos ? 0 : line + 1);
            if (pwrite(fd, end.data(), end.size(), 0) == (ssize_t)end.size()) ftruncate(fd, (off_t)end.size());
        }
    }
    close(fd);
}
static void clearLogs() {
    shortenLog(0, 0);
    unlink(kDecryptLog.fileSystemRepresentation); unlink([kState stringByAppendingPathComponent:@"decrypting.log"].fileSystemRepresentation);
    say(@"logs cleared");
}

// The control app asks by leaving a file in kChoices, named after the app, that says "adapt" (patch it, or update its patch), "leave"
// (as the App Store delivers it, from now on), "discard" (the kept files) or "libraries" (copy ours into it again). Or one that says
// "clear-logs", or "clean", for what a run that was cut off left in kWork: automaticPass has just removed that when it gets here.
// Anyone may write there, so whatever is in it is only a wish: nothing else can be asked for, and only for installed apps.
// While this file is there, an app that is patched already is only updated when that is asked for. The control app makes and removes
// it, which starts a run.
static NSString *const kManual = [kChoices stringByAppendingPathComponent:@".manual"];
static bool manualUpdates() { struct stat st; return !lstat(kManual.fileSystemRepresentation, &st); }
static NSArray<NSString *> *requests() {
    NSArray *names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:kChoices error:nil];
    return [names filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"NOT SELF BEGINSWITH '.'"]];         // .x: being written
}
static int sUpdated = 0;                    // by themselves, since the last notification about that
static void tellFailure(const App &a, bool update, NSString *reason, bool again) {
    notify(a.identifier, [NSString stringWithFormat:update ? @"%@ was not updated" : @"%@ could not be patched", a.name],
           [NSString stringWithFormat:@"%@.%@%@", reason, update ? @" It keeps its older patch." : @"", again ? @" It will be tried again by itself." : @""]);
}
static void serve(NSString *identifier, NSString *action) {
    if ([action isEqual:@"leave"]) {
        if (recordOf(identifier) && conditionOf(findApp(identifier)) != Store) restoreApp(identifier, true);
        else { findApp(identifier); setSkipped(identifier, true); say(@"%@: left alone from now on", identifier); }
        NSString *file = statePath(@"failures.plist");
        NSMutableDictionary *failures = [NSMutableDictionary dictionaryWithContentsOfFile:file];
        [failures removeObjectForKey:identifier]; [failures writeToFile:file atomically:YES];
        return;
    }
    if ([action isEqual:@"discard"]) { discardKept(findApp(identifier)); return; }
    if ([action isEqual:@"clean"]) return;
    if ([action isEqual:@"clear-logs"]) { clearLogs(); return; }
    if ([action isEqual:@"libraries"]) {
        App a = findApp(identifier); NSDictionary *record = recordOf(identifier);
        if (conditionOf(a) != Patched || !record || !describes(record, a)) fail(@"%@ is not patched", a.name);
        if (!updateLibraries(a, record, true)) fail(@"%@ has no libraries of Encore Lite in it", a.name);
        notify(identifier, [a.name stringByAppendingString:@" is ready"], @"Its libraries were installed again.");
        return;
    }
    setSkipped(identifier, false);
    App a = findApp(identifier);
    const bool update = conditionOf(a) == Patched; NSDictionary *record = recordOf(identifier);
    // Asked for while an automatic pass was at it.
    if (update && record && describes(record, a) && adapterNow() && !outdated(a, record)) return;
    NSString *file = statePath(@"failures.plist");
    NSMutableDictionary *failures = [NSMutableDictionary dictionaryWithContentsOfFile:file] ?: [NSMutableDictionary dictionary];
    // Asked for again after a failure: accept libraries that could not be decrypted, as the last automatic try does.
    const bool again = [failures[identifier][@"build"] isEqual:buildOf(a)];
    try {
        if (update) undoHalfSigned(a);
        patchApp(a, again); [failures removeObjectForKey:identifier];
        notify(identifier, [a.name stringByAppendingString:update ? @" is updated" : @" is ready"], update ? @"Its patch is up to date." : @"It is patched and can be opened.");
    }
    catch (const std::exception &e) {
        // Three tries: the next is up to the user.
        NSString *build = conditionOf(a) == Store ? buildOf(a) : update && adapterNow() ? updateOf(a, adapterNow()) : nil;
        if (build) { failures[identifier] = @{@"build": build, @"tries": @3, @"reason": why(e)}; [failures writeToFile:file atomically:YES]; }
        tellFailure(a, update, why(e), false);
        throw;
    }
    [failures writeToFile:file atomically:YES];
}
static void serveRequests() {
    for (NSString *identifier in requests()) @autoreleasepool {
        NSString *path = [kChoices stringByAppendingPathComponent:identifier]; char what[16] = {0}; struct stat st;
        int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
        if (fd >= 0) { if (fstat(fd, &st) || !S_ISREG(st.st_mode) || read(fd, what, sizeof what - 1) < 0) what[0] = 0; close(fd); }
        remove(path);                       // first, so that a request that ends badly is not repeated
        NSString *action = [@(what) ?: @"" stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (![@[@"adapt", @"leave", @"discard", @"clean", @"libraries", @"clear-logs"] containsObject:action]) continue;
        say(@"%@: asked for: %@", identifier, action);
        NSString *error = @"";
        try { serve(identifier, action); } catch (const std::exception &e) { error = why(e); say(@"%@: %@", identifier, error); }
        publishNow();
        NSMutableDictionary *results = [NSMutableDictionary dictionaryWithContentsOfFile:statePath(@"result.plist")] ?: [NSMutableDictionary dictionary];
        for (NSString *old in results.allKeys)
            if (![results[old] isKindOfClass:NSDictionary.class] || [results[old][@"date"] timeIntervalSinceNow] < -3600) [results removeObjectForKey:old];
        results[identifier] = @{@"action": action, @"error": error, @"date": NSDate.date};
        tell(@"result.plist", results);
    }
}

// Patches what the App Store installed or updated since the last run. An app that fails is tried again on later runs
// (the phone may have been locked), three times for each version.
// Says whether another pass is needed: launchd does not report apps that arrive meanwhile.
static bool automaticPass() {
    shortenLog();
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:kWork error:nil])        // of a killed run
        if ([name hasPrefix:@"encore-patch-"]) remove([kWork stringByAppendingPathComponent:name]);
    finishRestoring();
    serveRequests();
    sleep(4);                               // an app is registered shortly after its folder appears
    const struct timespec before = appsChanged();
    int patched = 0; auto apps = installedApps(); const bool manual = manualUpdates();
    refreshEmbedded(apps, manual);
    NSArray *skipped = [NSArray arrayWithContentsOfFile:statePath(@"skip.plist")];
    for (auto &a : apps) if (!manual && ![skipped containsObject:a.identifier]) @autoreleasepool {
        try { undoHalfSigned(a); } catch (const std::exception &e) { say(@"%@: %@", a.name, why(e)); }
    }
    NSMutableDictionary *failures = [NSMutableDictionary dictionaryWithContentsOfFile:statePath(@"failures.plist")] ?: [NSMutableDictionary dictionary];
    std::unique_ptr<RewriteSettings> settings; NSString *adapter = nil;
    publish(apps, skipped, failures, 3);
    // New apps first: those patched by an older version work already.
    std::vector<std::pair<App, bool>> todo;
    auto stopped = [&](const App &a) { return [failures[a.identifier][@"reason"] isEqual:kStopped]; };       // last: it may happen again
    for (bool update : {false, true}) for (bool late : {false, true}) for (auto &a : apps)
        if (stopped(a) == late && needsNewer(a) && a.major < 26 && ![skipped containsObject:a.identifier]) todo.push_back({a, update});
    for (auto &[a, update] : todo) @autoreleasepool {
        if (requests().count) return true;  // somebody waits for those
        shortenLog();
        if (update && manualUpdates()) break;
        NSDictionary *record = nil;
        if (conditionOf(a) != (update ? Patched : Store)) continue;
        if (update) {
            if (!(record = recordOf(a.identifier)) || !describes(record, a)) continue;
            if (!settings) { settings = std::make_unique<RewriteSettings>(settingsFrom(kData, kCompat)); adapter = adapterOf(*settings); }
            if ([record[@"adapter"] isEqual:adapter]) continue;
        }
        NSString *build = update ? updateOf(a, adapter) : buildOf(a);
        NSDictionary *failure = failures[a.identifier]; int tries = [failure[@"build"] isEqual:build] ? [failure[@"tries"] intValue] : 0;
        if (tries >= 3) continue;
        // Counted before it starts, for the case that this program is ended meanwhile.
        failures[a.identifier] = @{@"build": build, @"tries": @(tries + 1), @"reason": kStopped};
        [failures writeToFile:statePath(@"failures.plist") atomically:YES];
        try {
            separately(a, update, tries == 2);
            if (update) sUpdated++;
            else notify(a.identifier, [a.name stringByAppendingString:@" is ready"], @"It is patched and can be opened.");
            patched++; [failures removeObjectForKey:a.identifier];
        }
        catch (const std::exception &e) {
            say(@"%@: %@", a.name, why(e));
            failures[a.identifier] = @{@"build": build, @"tries": @(tries + 1), @"reason": why(e)};
            // The first time and the last.
            if (tries != 1) tellFailure(a, update, why(e), tries == 0);
        }
        [failures writeToFile:statePath(@"failures.plist") atomically:YES];
        report();
    }
    const struct timespec now = appsChanged();
    const bool again = patched || requests().count || manual != manualUpdates() || now.tv_sec != before.tv_sec || now.tv_nsec != before.tv_nsec;
    if (!again) publish(apps, skipped, failures, 1);        // what failed waits for half an hour
    if (!again && sUpdated) {
        notify(@"updates", @"Patches updated", [NSString stringWithFormat:@"%d %s up to date with this version of Encore Lite.", sUpdated, sUpdated == 1 ? "app is" : "apps are"]);
        sUpdated = 0;
    }
    // Forget the files of apps that are gone.
    NSMutableSet *present = [NSMutableSet set]; for (auto &a : apps) [present addObject:a.identifier];
    if (present.count) for (NSString *identifier in [NSFileManager.defaultManager contentsOfDirectoryAtPath:statePath(@"apps") error:nil])
        if (![present containsObject:identifier]) remove(recordFolder(identifier));
    return again;
}
// Lists apps that arrive while another one is patched, which takes minutes. They are patched in the next pass.
class NewApps {
    std::atomic<bool> stop{false}; std::thread thread;
    void watch() {
        struct timespec seen = appsChanged(); int due = 0;
        while (!stop) @autoreleasepool {
            usleep(500000);
            const struct timespec now = appsChanged();
            // Its files may follow shortly after its folder: look for some seconds.
            if (now.tv_sec != seen.tv_sec || now.tv_nsec != seen.tv_nsec) { seen = now; due = 12; }
            if (due && due-- % 4 == 0) try { report(); } catch (const std::exception &) {}
        }
    }
public:
    NewApps() : thread([this] { watch(); }) {}
    ~NewApps() { stop = true; thread.join(); }
};
static int automatic() {
    sLogging = true;
    for (int fd : {1, 2}) if (int flags = fcntl(fd, F_GETFL); flags >= 0) (void)fcntl(fd, F_SETFL, flags | O_APPEND);
    // At once, so that nobody opens an app before the first pass looks at it: after an installation of the package there is no list.
    publishNow();
    // launchd forgets what changes while this runs. So look once more after the last pass, which may end with a notification.
    for (;;) {
        struct timespec seen; bool manual;
        { NewApps watcher; do { seen = appsChanged(); manual = manualUpdates(); } while (automaticPass()); }
        const struct timespec now = appsChanged();
        if (!requests().count && manual == manualUpdates() && now.tv_sec == seen.tv_sec && now.tv_nsec == seen.tv_nsec) return 0;
    }
}

static int restoreAll() {
    int failed = 0;
    remove(kLaunchState);                   // nothing will be adapted any more
    for (NSString *identifier in [NSFileManager.defaultManager contentsOfDirectoryAtPath:statePath(@"apps") error:nil]) {
        try { restoreApp(identifier, false); } catch (const std::exception &e) { say(@"%@: %@", identifier, why(e)); failed = 1; }
    }
    return failed;
}

static int lockState() {                    // one run at a time
    // The control app reads what is in this folder, but not the kept files of the apps.
    makeFolder(kState);
    for (NSString *identifier in [NSFileManager.defaultManager contentsOfDirectoryAtPath:statePath(@"apps") error:nil])
        chmod([recordFolder(identifier) stringByAppendingPathComponent:@"originals"].fileSystemRepresentation, 0700);
    chmod(kState.fileSystemRepresentation, 0755);
    mkdir(kChoices.fileSystemRepresentation, 0777); chmod(kChoices.fileSystemRepresentation, 0777);     // launchd watches it, the control app writes there
    int fd = open([kState stringByAppendingPathComponent:@"lock"].fileSystemRepresentation, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    if (fd < 0 || flock(fd, LOCK_EX)) fail(@"cannot lock %@ (run as root)", kState);
    return fd;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSArray<NSString *> *args = NSProcessInfo.processInfo.arguments; (void)argv;
        raiseMemoryLimit(getpid());
        NSString *command = argc > 1 ? args[1] : @"";
        try {
            if ([command isEqual:@"list"]) {
                for (auto &a : installedApps()) {
                    if (!needsNewer(a)) continue;
                    Condition c = conditionOf(a);
                    say(@"%@ %@ iOS %@ %s", padded(a.name, 28), padded(a.identifier, 38), padded(a.minimum, 6),
                        a.major >= 26 ? "cannot run" : c == Store ? "not patched" : c == Patched ? (recordOf(a.identifier) ? "patched" : "patched elsewhere") : "changed by something else");
                }
                return 0;
            }
            if ([command isEqual:@"notify"] && argc == 5) return postNotification(args[2], args[3], args[4]);
            if ([command isEqual:@"probe"] && argc == 3) return probe(args[2]);
            if ([command isEqual:@"patch"] && argc == 3) { int l = lockState(); setSkipped(args[2], false); patchApp(findApp(args[2])); publishNow(); close(l); return 0; }
            if ([command isEqual:@"restore"] && argc == 3) { int l = lockState(); restoreApp(args[2], true); publishNow(); close(l); return 0; }
            if ([command isEqual:@"restore-all"] && argc == 2) { int l = lockState(), r = restoreAll(); close(l); return r; }
            if ([command isEqual:@"one"] && argc == 5) return one(args[2], args[3], args[4]);          // for auto, which has the lock
            if ([command isEqual:@"auto"] && argc == 2) { stayAlive(); int l = lockState(), r = automatic(); close(l); return r; }
            if ([command isEqual:@"metallib"] && argc == 4) {
                MetallibResult r = encore_retarget_metallib(readFile(args[2]));
                say(@"%d converted, %d left", r.converted, r.failed); for (auto &w : r.reasons) say(@"  %s", w.c_str());
                if (!r.data.empty()) writeFile(args[3], r.data.data(), r.data.size(), nullptr);
                return 0;
            }
            if ([command isEqual:@"chain"] && argc == 4) {      // tweak/tests/classic_fixups.py
                Bytes b = encore_chain_fixups(readFile(args[2])); writeFile(args[3], b.data(), b.size(), nullptr);
                return 0;
            }
            if ([command isEqual:@"rewrite"] && argc >= 6) {
                RewriteSettings settings = settingsFrom(args[4], args[5]); Findings found; NSString *tbds = nil, *embed = nil; bool again = false, moves = false;
                for (int i = 6; i + 1 < argc; i += 2) {
                    if ([args[i] isEqual:@"--tbds"]) tbds = args[i + 1];
                    if ([args[i] isEqual:@"--embed"]) embed = args[i + 1];
                    if ([args[i] isEqual:@"--again"]) again = true;
                    if ([args[i] isEqual:@"--relocate"]) moves = true;
                    if ([args[i] isEqual:@"--findings"]) { std::ifstream in(args[i + 1].fileSystemRepresentation); if (!in) fail(@"missing %@", args[i + 1]); addFindings(found, in); }
                }
                auto exports = tbds ? encore_tbd_exports(tbds.fileSystemRepresentation) : encore_cache_exports();
                std::set<std::string> libraries;
                auto changes = rewriteApp(args[2], settings, found, *exports, true, embed ? &libraries : nullptr, again);
                if (moves) relocate(args[2], changes);
                for (auto &l : libraries) {
                    NSString *name = @(fileName(l).c_str()), *to = [[args[3] stringByAppendingPathComponent:kEmbedded] stringByAppendingPathComponent:name];
                    makeFolder(to.stringByDeletingLastPathComponent);
                    Bytes b = readFile([embed stringByAppendingPathComponent:name]); writeFile(to, b.data(), b.size(), nullptr);
                }
                if (!libraries.empty()) linkShort(args[3], nullptr);
                for (auto &c : changes) {
                    NSString *to = [args[3] stringByAppendingPathComponent:c.path]; makeFolder(to.stringByDeletingLastPathComponent);
                    writeFile(to, c.data.data(), c.data.size(), nullptr);
                }
                return 0;
            }
        } catch (const std::exception &e) {
            fprintf(stderr, "encore-patch: %s\n", e.what());
            return 1;
        }
        fprintf(stderr, "usage: encore-patch list | patch <bundle id> | restore <bundle id> | auto\n");
        return 2;
    }
}
