// encore-patch: make installed App Store apps that require iOS 17 or 18 run on iOS 16, on the phone itself.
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
#import "../Localization.h"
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
static NSString *jailbreakPath(NSString *path) { return [jailbreakRoot() stringByAppendingString:path]; }

// Backups and what was patched. On the volume of the apps, so that the kept files share their storage.
static NSString *const kState = ENCORE_JAILBREAK == ENCORE_ROOTLESS ? @"/var/root/Library/encore-lite" : jailbreakPath(@"/var/lib/encore-lite");
static NSString *const kData = jailbreakPath(@"/usr/share/encore-lite");                // catalog.tsv, forced.txt, split-overlays.txt
static NSString *const kHelper = jailbreakPath(@"/usr/libexec/encore-lite/decrypt");
static NSString *const kDecryptLog = jailbreakPath(@"/var/log/encore-decrypt.log");
static NSString *const kSigner = jailbreakPath(@"/usr/bin/ldid");
static NSString *const kLibraries = kEmbeds ? jailbreakPath(@"/usr/lib/encore-lite") : @"/usr/lib";     // when embedding: all of kProvided, side by side
static NSString *const kCompatName = @"/usr/lib/EncoreApps16.dylib";       // as the rewriter names it, wherever the file is
static NSString *const kCompat = kEmbeds ? jailbreakPath(@"/usr/lib/encore-lite/EncoreApps16.dylib") : kCompatName;
static NSString *const kRootNote = @"jailbreak-root";                      // next to EncoreApps16 in an app: see shims/common/ElleKit.h
static NSString *const kEmbedded = @"Frameworks/encore-lite";              // in an app; shims/mobile/CompatLibrary.h knows this name
static NSString *const kEmbeddedShort = @"Frameworks/e";                   // a link to encore-lite, for programs whose header has to stay short
static const uint64_t kHeaderLimit = 16384;                                // of a program: iOS 16 refuses longer ones with EBADEXEC on some phones
static NSString *const kMarkers = @"encore27/show-jailbreak";              // next to EncoreApps16 (shims/mobile/JailbreakHiding.m)
static NSString *const kWork = @"/private/var/tmp";
static NSString *const kApps = @"/var/containers/Bundle/Application";
static NSString *const kLaunchState = @"/private/var/tmp/encore-launch.plist";    // read by EncoreLaunch in SpringBoard: launch/Waiting.h
// The control app (tweak/app/EncoreLite.m) asks for something by leaving a file here, named after the app (serveRequests). launchd
// starts this program when one appears.
static NSString *const kChoices = @"/private/var/tmp/encore-choices";
static NSString *const kLog = jailbreakPath(@"/var/log/encore-patch.log");              // where launchd puts what `auto` says
static bool sAuto = false;

[[noreturn]] static void fail(NSString *format, ...) {
    va_list args; va_start(args, format);
    NSString *s = [[NSString alloc] initWithFormat:format arguments:args]; va_end(args);
    throw std::runtime_error(s.UTF8String);
}
static void say(NSString *format, ...) {
    va_list args; va_start(args, format);
    NSString *s = [[NSString alloc] initWithFormat:format arguments:args]; va_end(args);
    time_t now = time(nullptr); struct tm at; char stamp[16];
    localtime_r(&now, &at); strftime(stamp, sizeof stamp, "[%H:%M:%S] ", &at);
    printf("%s%s\n", stamp, s.UTF8String); fflush(stdout);
}

// ---------------------------------------------------------------------------------------------------- files

static Bytes readFile(NSString *path) {
    NSData *d = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (!d) fail(@"cannot read %@", path);
    const uint8_t *p = (const uint8_t *)d.bytes;
    return Bytes(p, p + d.length);
}
static MetallibResult retarget(NSString *path) { Bytes b = readFile(path); return encore_retarget_metallib({b.begin(), b.end()}); }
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

static NSString *sha256(NSString *path) {
    Bytes b = readFile(path); unsigned char h[32]; CC_SHA256(b.data(), (CC_LONG)b.size(), h);
    NSMutableString *s = [NSMutableString string]; for (unsigned char c : h) [s appendFormat:@"%02x", c]; return s;
}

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
    if (!sAuto) return;                     // somebody types the commands, and sees what comes of them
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

// Install name -> path to load from the app's binary at `rel`.
static std::map<std::string, std::string> embeddedPaths(NSString *rel) {
    std::string up = "@loader_path/"; for (size_t i = 1; i < rel.pathComponents.count; i++) up += "../";
    std::map<std::string, std::string> out;
    for (const char *p : kProvided) out[p] = up + kEmbedded.UTF8String + "/" + fileName(p);
    return out;
}
// The same with short paths. Claude's header has 16256 bytes, and the usual paths made it longer than iOS 16 takes on an A15 (issue 7).
static std::map<std::string, std::string> shortEmbeddedPaths(NSString *rel, const Bytes &image) {
    std::string up; for (size_t i = 1; i < rel.pathComponents.count; i++) up += "../";
    const bool rpath = encore_has_rpath(image, "@loader_path/" + up + "Frameworks")
        || (encore_is_executable(image) && encore_has_rpath(image, "@executable_path/" + up + "Frameworks"));
    const std::string prefix = rpath ? "@rpath/e/" : "@loader_path/" + up + kEmbeddedShort.UTF8String + "/";
    std::map<std::string, std::string> out;
    for (const char *p : kProvided) out[p] = prefix + fileName(p);
    return out;
}
static Bytes moveEmbedded(Bytes image, NSString *rel, std::set<std::string> &moved) {
    auto paths = embeddedPaths(rel);
    const bool program = encore_is_executable(image);
    if (encore_header_size(image, paths) > std::min(encore_header_room(image), program ? kHeaderLimit : UINT64_MAX)) {
        paths = shortEmbeddedPaths(rel, image);
        if (const uint64_t size = encore_header_size(image, paths); program && size > kHeaderLimit)
            say(@"  %@: its header has %llu bytes, which iOS 16 refuses on some phones", rel, size);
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
static std::string openPath(const std::string &library) {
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
    encore_read_library(readFile(compatLibrary), s.compatExports, s.reexportedLibraries);
    if (s.compatExports.empty()) fail(@"%@ exports nothing", compatLibrary);
    return s;
}

// Identifies what decides how a program is rewritten. A name an older library lacked is NULL in the apps patched with it, so they
// have to be rewritten when the library learns more.
static NSString *adapterOf(const RewriteSettings &s) {
    CC_SHA256_CTX c; CC_SHA256_Init(&c);
    auto add = [&](const std::string &t) { CC_SHA256_Update(&c, t.c_str(), (CC_LONG)t.size() + 1); };
    add(kEmbeds ? "9" : "8");               // the rules in rewrite.cpp: count up when they change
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
            const Bytes program = readFile(path); t = encore_parse_imports(program);
            try { for (auto &e : encore_parse_reexports(program)) t.entries.push_back(std::move(e)); } catch (const std::runtime_error &) {}
        } catch (const std::runtime_error &) { continue; }
        for (auto &e : t.entries) {
            const std::string lib = encore_present_path(e.library, *exports);
            if (lib.compare(0, 16, "/System/Library/") && lib.compare(0, 9, "/usr/lib/")) continue;
            if (lib.find("EncoreApps16") != std::string::npos || !lib.compare(0, 15, "/usr/lib/encore")) continue;
            bool unlisted = !exports->listed(lib);
            if (e.weak && !unlisted) continue;
            auto it = libraries.find(lib);
            if (it == libraries.end()) {
                Library l = {dlopen(openPath(lib).c_str(), RTLD_LAZY | RTLD_LOCAL), nullptr};
                if (!lib.compare(0, 8, "/System/")) l.overlay = dlopen(("/usr/lib/swift/libswift" + lib.substr(lib.rfind('/') + 1) + ".dylib").c_str(), RTLD_LAZY | RTLD_LOCAL);
                it = libraries.emplace(lib, l).first;
            }
            const Library &l = it->second; const std::string leaf = encore_library_leaf(lib);
            const char *key = e.name.c_str() + (e.name[0] == '_');
            if (e.name == "dyld_stub_binder") continue;
            if (!l.handle) { line(e.weak ? "unresolved" : "unavailable", leaf, e.name); continue; }
            // dlsym also looks in what the library links. dyld does not when it binds: libc++ of iOS 16 links libc++abi but passes on less of it.
            if (dlsym(l.handle, key) && (unlisted || exports->has(lib, e.name))) continue;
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

struct Signing { NSData *entitlements; NSString *identifier; };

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
    // Not no-container: it replaces the app sandbox with a profile in which web views cannot start.
    [merged removeObjectForKey:@"com.apple.private.security.no-container"];
    for (NSString *k in @[@"platform-application", @"get-task-allow", @"run-unsigned-code", @"com.apple.private.skip-library-validation"]) merged[k] = @YES;
    return {[NSPropertyListSerialization dataWithPropertyList:merged format:NSPropertyListXMLFormat_v1_0 options:0 error:nil], identifier};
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
        if (isEmbedded(rel)) continue;          // ours: embed() puts them there
        NSString *path = [app stringByAppendingPathComponent:rel];
        if ([rel.pathExtension isEqual:@"metallib"]) {
            MetallibResult r = retarget(path);
            if (verbose && (r.converted || r.failed)) say(@"  %@: %d shaders converted%@", rel, r.converted, r.failed ? [NSString stringWithFormat:@", %d left", r.failed] : @"");
            if (!r.data.empty()) changed(rel, Bytes(r.data.begin(), r.data.end()), {});
            continue;
        }
        if (!looksLikeMacho(path)) continue;
        bool widget = false; for (NSString *w in widgets) widget |= [rel hasPrefix:w];
        RewriteReport report; bool present = false, prepared = false; Signing signing;
        auto prepare = [&] {
            Bytes image = encore_present_libraries(readFile(path), exports, present);
            if (again) {                        // the rewriter knows the libraries by their usual names
                std::map<std::string, std::string> usual; std::set<std::string> moved;
                for (auto &p : embedded ? embeddedPaths(rel) : relocatedPaths()) usual[p.second] = p.first;
                if (embedded) for (auto &p : shortEmbeddedPaths(rel, image)) usual[p.second] = p.first;
                image = encore_move_libraries(std::move(image), usual, moved);
            }
            return image;
        };
        try {
            Bytes out = prepare(); prepared = true;
            if (encore_has_classic_fixups(out) && !encore_is_executable(out) && !encore_needs_rewrite(out, settings, found, exports))
                throw std::runtime_error("an older format, and nothing is missing");
            signing = signingFor(out);
            out = encore_rewrite_macho(std::move(out), settings, found, exports, widget, report);
            if (embedded) out = moveEmbedded(std::move(out), rel, *embedded);
            if (verbose) say(@"  %@: %d redirected, %d weak, %d stand-ins", rel, report.redirected, report.weakened, report.standIns);
            changed(rel, std::move(out), signing);
        } catch (const std::runtime_error &e) {
            if (verbose) say(@"  %@: left as it is (%s)", rel, e.what());
            Bytes original = prepared ? prepare() : readFile(path);
            // A binary that needs nothing from us (an Objective-C or prebuilt SDK framework) keeps its original file. Encrypted
            // is fine there: it was not re-signed, so iOS still decrypts it at runtime as the App Store delivered it. Only one
            // we must edit but cannot read (still encrypted) is fatal, and an extension is skipped rather than blocking the whole app.
            if (encore_is_encrypted(original) && [rel rangeOfString:@".appex/"].location == NSNotFound
                    && (encore_needs_rewrite(original, settings, found, exports) || (embedded && encore_requires(original, embeddedPaths(rel)))))
                fail(@"%@ is still encrypted", rel);
            // Left as it is, but what it loads from this package is not at the system's path.
            if (embedded && !encore_is_encrypted(original)) {
                std::set<std::string> moved; signing = signingFor(original); Bytes out = moveEmbedded(std::move(original), rel, moved);
                if (!moved.empty() || present) { embedded->insert(moved.begin(), moved.end()); changed(rel, std::move(out), signing); }
            } else if (present && !encore_is_encrypted(original)) { signing = signingFor(original); changed(rel, std::move(original), signing); }
        }
    }
    if (embedded && !embedded->empty()) embedded->insert(kCompatName.UTF8String);       // the others may need it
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

// `decrypted`: the control app installed it from decrypt.day (tweak/app/Install.m). It has no encryption to know it by, and its
// signatures do not fit the decrypted code: also one for iOS 16 has to be signed again. `waits`: that is still to be done.
// `outside`: an app for iOS 17 or 18 that something else installed and nobody adapted yet, TrollStore for example (issue 21). It is not
// encrypted either, and is treated like those.
struct App { NSString *path, *identifier, *name, *version, *minimum, *executable; int major; bool decrypted, waits, outside; };
enum Condition { Store, Patched, Foreign, Unreadable };

static NSString *recordFolder(NSString *identifier) { return [[kState stringByAppendingPathComponent:@"apps"] stringByAppendingPathComponent:identifier]; }
static NSDictionary *recordOf(NSString *identifier) { return [NSDictionary dictionaryWithContentsOfFile:[recordFolder(identifier) stringByAppendingPathComponent:@"record.plist"]]; }

// A file for each app that waits, created by the control app before it installs the app. It has the path of the copy that is being
// replaced, if there is one: that copy does not wait. launch/Waiting.h reads it too.
static NSString *waitingMark(NSString *identifier) { return [@"/private/var/tmp/encore-decrypted" stringByAppendingPathComponent:identifier]; }
static bool marked(NSString *identifier, NSString *path) {
    NSString *replaced = [NSString stringWithContentsOfFile:waitingMark(identifier) encoding:NSUTF8StringEncoding error:nil];
    return replaced && ![replaced.stringByStandardizingPath isEqual:path.stringByStandardizingPath];
}

static Condition conditionOf(const App &a, uint32_t *built = nullptr);
static std::vector<App> installedApps() {
    std::vector<App> out; NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *uuid in [fm contentsOfDirectoryAtPath:kApps error:nil]) {
        NSString *folder = [kApps stringByAppendingPathComponent:uuid];
        for (NSString *n in [fm contentsOfDirectoryAtPath:folder error:nil]) {
            if (![n.pathExtension isEqual:@"app"]) continue;
            NSString *path = [folder stringByAppendingPathComponent:n]; NSDictionary *i = infoOf(path);
            App a = {path, text(i[@"CFBundleIdentifier"]), text(i[@"CFBundleDisplayName"] ?: i[@"CFBundleName"]), text(i[@"CFBundleVersion"]), text(i[@"MinimumOSVersion"]), text(i[@"CFBundleExecutable"]), 0, false, false, false};
            a.major = a.minimum.intValue;
            NSDictionary *record = a.identifier.length ? recordOf(a.identifier) : nil;
            a.waits = a.identifier.length && marked(a.identifier, path);
            a.decrypted = a.waits || ([record[@"decrypted"] boolValue] && [path isEqual:record[@"path"]] && [a.version isEqual:record[@"version"]]);
            // Info.plist may ask for more than the program does: the App Store thins apps for the iOS that the phone reports and puts
            // that there. Such an app runs here as it is. One that was patched although it does is still looked after.
            uint32_t built = 0;
            if (a.identifier.length && a.executable.length && a.major >= 17 && a.major < 26 && conditionOf(a, &built) != Patched && built
                && [NSProcessInfo.processInfo isOperatingSystemAtLeastVersion:{built >> 16, built >> 8 & 255, built & 255}]) a.major = built >> 16;
            if (a.identifier.length && a.executable.length && !a.decrypted && a.major >= 17 && a.major < 26 && conditionOf(a) == Foreign) a.decrypted = a.outside = true;
            if (!a.name.length) a.name = n.stringByDeletingPathExtension;
            if (a.identifier.length && a.executable.length && ![a.identifier hasPrefix:@"com.apple."]) out.push_back(a);
        }
    }
    std::sort(out.begin(), out.end(), [](const App &a, const App &b) { return [a.name caseInsensitiveCompare:b.name] == NSOrderedAscending; });
    return out;
}
// Reads the load commands only: this runs for every newer app each time something is installed.
// `built`: the iOS the program was built for, as 0x00MMmmpp, if it says.
static Condition conditionOf(const App &a, uint32_t *built) {
    int fd = open([a.path stringByAppendingPathComponent:a.executable].fileSystemRepresentation, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) return Unreadable;
    uint32_t header[8] = {0}; Bytes d;
    bool ok = pread(fd, header, 32, 0) == 32 && header[0] == 0xFEEDFACF && header[5] < (16 << 20);
    if (ok) { d.resize(header[5]); ok = pread(fd, d.data(), d.size(), 32) == (ssize_t)d.size(); }
    close(fd);
    if (!ok) return Unreadable;
    bool patched = false, encrypted = false;
    for (size_t at = 0, i = 0; i < header[4] && at + 24 <= d.size(); i++) {
        uint32_t c[6]; memcpy(c, d.data() + at, 24);
        if (c[1] < 8 || at + c[1] > d.size()) return Unreadable;
        if (c[0] == 0x2c && c[4]) encrypted = true;         // LC_ENCRYPTION_INFO_64, cryptid
        if (built && (c[0] == 0x32 || c[0] == 0x25)) *built = c[0] == 0x32 ? c[3] : c[2];    // LC_BUILD_VERSION, LC_VERSION_MIN_IPHONEOS
        if (c[0] == 0xc && c[2] < c[1]) {
            const char *name = (const char *)d.data() + at + c[2]; std::string library(name, strnlen(name, c[1] - c[2]));
            patched |= !library.compare(0, 15, "/usr/lib/Encore") || library.find("/encore-lite/EncoreApps16.dylib") != std::string::npos
                || library.find("/e/EncoreApps16.dylib") != std::string::npos;
        }
        at += c[1];
    }
    if (encrypted || a.waits || (a.outside && !patched)) return Store;
    return patched || a.decrypted ? Patched : Foreign;                     // Foreign: decrypted by something else, or on another library
}
static App findApp(NSString *identifier) {
    for (auto &a : installedApps()) if ([a.identifier isEqual:identifier]) return a;
    fail(@"%@ is not installed", identifier);
}
static void remove(NSString *path) { [NSFileManager.defaultManager removeItemAtPath:path error:nil]; }
static void makeFolder(NSString *path) {
    if (![NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil]) fail(@"cannot create %@", path);
}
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
static bool makeTrustMarker(const App &a) {             // says whether it was missing
    if (ENCORE_JAILBREAK != ENCORE_ROOTHIDE) return false;
    int fd = open(trustMarker(a).fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
    if (fd < 0) { if (errno != EEXIST) fail(@"cannot create %@: %s", trustMarker(a), strerror(errno)); return false; }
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
    if (names.count) linkShort(a.path, &folder);
    if (names.count) noteRoot(a, like);
}
// Identifies the version of the embedded files.
static NSString *digestOf(NSArray<NSString *> *names) {
    static NSMutableDictionary<NSString *, NSString *> *known = [NSMutableDictionary dictionary];       // asked for each app, and they are large
    NSMutableString *s = [NSMutableString string];
    @synchronized (known) { for (NSString *n in names) {
        if (!known[n]) known[n] = sha256([kLibraries stringByAppendingPathComponent:n]);
        [s appendFormat:@"%@ %@\n", known[n], n];
    } }
    if (ENCORE_JAILBREAK == ENCORE_ROOTHIDE) [s appendString:jailbreakRoot()];
    return s;
}
// On RootHide: the libraries in the app are these, but the jailbreak's folder has another name since. That is no update: without the new
// name they do not find the function hooks.
static bool onlyMoved(NSString *now, id recorded) {
    if (ENCORE_JAILBREAK != ENCORE_ROOTHIDE || ![recorded isKindOfClass:NSString.class] || [now isEqual:recorded]) return false;
    return [recorded hasPrefix:[now substringToIndex:now.length - jailbreakRoot().length]];
}

// Puts the kept files back. The main program goes last in both directions, so its state tells whether a swap finished.
static void putBack(const App &a, NSDictionary *record) {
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
    if ([record[@"trustMarker"] boolValue]) unlink(trustMarker(a).fileSystemRepresentation);
    if (![record[@"embedded"] count]) return;
    unlink([a.path stringByAppendingPathComponent:kEmbeddedShort].fileSystemRepresentation);
    remove([a.path stringByAppendingPathComponent:kEmbedded]);
    rmdir([a.path stringByAppendingPathComponent:kEmbedded.stringByDeletingLastPathComponent].fileSystemRepresentation);     // if nothing else is in it
}
static bool describes(NSDictionary *record, const App &a) { return [a.path isEqual:record[@"path"]] && [a.version isEqual:record[@"version"]]; }

static NSString *const kEntitlements = @".encore-entitlements";
static void writeSigned(std::vector<Change> &changes, NSString *folder) {
    for (auto &c : changes) @autoreleasepool {
        NSString *path = [folder stringByAppendingPathComponent:c.path];
        if (!c.stored) keep(c, folder);
        if (!c.signing.entitlements) continue;
        // Both files by their names alone, from their folder: on RootHide a whole path depends on a link in the jailbreak's folder, and one
        // phone signed nothing any more ("entitlements.plist: No such file", issue 35).
        NSString *plist = [path.stringByDeletingLastPathComponent stringByAppendingPathComponent:kEntitlements]; NSError *error = nil;
        if (![c.signing.entitlements writeToFile:plist options:0 error:&error]) fail(@"cannot write %@: %@", kEntitlements, error.localizedDescription);
        NSString *identifier = c.signing.identifier.length ? c.signing.identifier : c.path.lastPathComponent;
        if (chdir(path.stringByDeletingLastPathComponent.fileSystemRepresentation)) fail(@"cannot sign %@: %s", c.path, strerror(errno));
        const int status = run(@[kSigner, [@"-S" stringByAppendingString:kEntitlements], @"-Cadhoc", [@"-I" stringByAppendingString:identifier], [@"./" stringByAppendingString:path.lastPathComponent]]);
        chdir("/"); unlink(plist.fileSystemRepresentation);
        if (status) fail(@"cannot sign %@ (%d)", c.path, status);
    }
}

// For the control app, which is not root: it reads these files in kState.
//   status.plist    the apps that need a newer iOS, and what became of each (report)
//   working.plist   what is being done at the moment
//   result.plist    how its last requests ended, by app
//   decrypting.log  what the helper says while it decrypts an app
static void tell(NSString *name, id contents) {
    NSString *path = [kState stringByAppendingPathComponent:name];
    if ([contents writeToFile:path atomically:YES]) chmod(path.fileSystemRepresentation, 0644);
}
struct Working {
    Working(const App &a, NSString *step) { tell(@"working.plist", @{@"id": a.identifier, @"step": step, @"pid": @(getpid())}); }
    ~Working() { unlink([kState stringByAppendingPathComponent:@"working.plist"].fileSystemRepresentation); }
};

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
        writeSigned(changes, next);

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
        || (ENCORE_JAILBREAK == ENCORE_ROOTHIDE && !access(jailbreakPath(@"/basebin/jbctl").fileSystemRepresentation, F_OK));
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

// `settle`: accept libraries that could not be decrypted. The app may not need them at launch.
static void patchApp(const App &a, bool settle = false) {
    if (a.waits && encore_is_encrypted(readFile([a.path stringByAppendingPathComponent:a.executable]))) {    // the App Store's after all
        unlink(waitingMark(a.identifier).fileSystemRepresentation);
        App plain = a; plain.decrypted = plain.waits = false;
        if (a.major >= 17) patchApp(plain, settle);
        return;
    }
    const bool signOnly = a.major < 17;
    if (signOnly && !a.decrypted) fail(@"%@ supports iOS 16 already", a.name);
    if (a.major >= 26) fail(@"%@ needs iOS %@: iOS 16 cannot open its encryption", a.name, a.minimum);
    switch (conditionOf(a)) {
    case Patched: {
        NSDictionary *record = recordOf(a.identifier);
        if (record && describes(record, a)) {
            RewriteSettings settings = settingsFrom(kData, kCompat);
            if (![record[@"adapter"] isEqual:adapterOf(settings)]) { updateApp(a, record, settings); return; }
        }
        fail(@"%@ is patched already", a.name);
    }
    case Foreign: fail(@"%@ is not as the App Store delivered it", a.name);
    case Unreadable: fail(@"%@ cannot be read", a.name);
    case Store: break;
    }
    say(@"%@ %@", a.name, a.version);
    // Its program is original but there is a record: an earlier swap was cut off, and some files are already replaced.
    if (NSDictionary *unfinished = recordOf(a.identifier); unfinished && describes(unfinished, a)) putBack(a, unfinished);
    NSString *work = [NSString stringWithFormat:@"%@/encore-patch-%d", kWork, getpid()], *copy = [work stringByAppendingPathComponent:a.path.lastPathComponent];
    remove(work); makeFolder(work); chmod(work.fileSystemRepresentation, 0700);
    Working working(a, a.decrypted ? @"Patching" : @"Decrypting");
    // A new file each time, so that the control app can tell it from the one it was reading.
    NSString *log = [kState stringByAppendingPathComponent:@"decrypting.log"]; unlink(log.fileSystemRepresentation);
    if (int fd = open(log.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644); fd >= 0) { fchmod(fd, 0644); close(fd); }
    try {
        unsigned long long size = 0;
        for (NSString *rel in filesBelow(a.path)) size += [NSFileManager.defaultManager attributesOfItemAtPath:[a.path stringByAppendingPathComponent:rel] error:nil].fileSize;
        struct statfs fs; if (!statfs("/private/var", &fs) && (unsigned long long)fs.f_bavail * fs.f_bsize < size + (300ULL << 20)) fail(@"not enough free space");

        stopApp(a);                         // a running copy would be reused instead of launched
        if (a.decrypted) {
            if (copyfile(a.path.fileSystemRepresentation, copy.fileSystemRepresentation, nullptr, COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_CLONE)) fail(@"cannot copy the app: %s", strerror(errno));
        } else {
            say(@"  decrypting");
            int status = run(@[kHelper, @"-v", @"decrypt", @"--out-dir", a.identifier, a.path, work], log);
            if (status || !looksLikeMacho([copy stringByAppendingPathComponent:a.executable])) fail(@"decryption failed (%d)", status);
        }

        // What gets signed again is one program: keep only the part of a universal library that apps load.
        if (kEmbeds || a.decrypted) for (NSString *rel in filesBelow(copy)) @autoreleasepool {
            NSString *path = [copy stringByAppendingPathComponent:rel]; struct stat st;
            if (!isUniversal(path) || stat(path.fileSystemRepresentation, &st)) continue;
            Bytes part = arm64Part(readFile(path));
            if (!part.empty()) writeFile(path, part.data(), part.size(), &st);
        }

        RewriteSettings settings = settingsFrom(kData, kCompat);
        std::set<std::string> libraries;
        std::vector<Change> changes;
        if (!signOnly) {
            say(@"  checking what iOS 16 lacks");
            NSString *findings = [work stringByAppendingPathComponent:@"findings.tsv"];
            if (run(@[NSBundle.mainBundle.executablePath, @"probe", copy], findings)) fail(@"the check did not finish");
            Findings found; { std::ifstream in(findings.fileSystemRepresentation); addFindings(found, in); }
            auto exports = encore_cache_exports();
            changes = rewriteApp(copy, settings, found, *exports, true, kEmbeds ? &libraries : nullptr, false, copy);
            if (!kEmbeds) relocate(copy, changes, copy);
        }
        if (a.decrypted) {                  // the other programs do not fit their signatures either
            std::set<std::string> seen; for (auto &c : changes) seen.insert(c.path.UTF8String);
            for (NSString *rel in filesBelow(copy)) @autoreleasepool {
                NSString *path = [copy stringByAppendingPathComponent:rel];
                if (seen.count(rel.UTF8String) || !looksLikeMacho(path) || (!signOnly && [rel isEqual:a.executable])) continue;
                Bytes plain = readFile(path);
                if (encore_is_encrypted(plain)) { say(@"  %@: still encrypted", rel); continue; }
                Signing s = signingFor(plain); changes.push_back({rel, std::move(plain), s}); keep(changes.back(), copy);
            }
        }
        bool main = false; for (auto &c : changes) main |= [c.path isEqual:a.executable];
        if (!main) fail(@"its program could not be rewritten");
        int unsettled = 0; NSMutableSet *changing = [NSMutableSet set];
        for (auto &c : changes) [changing addObject:c.path];
        if (kEmbeds && !a.decrypted) for (NSString *rel in storeLibraries(a, changing)) @autoreleasepool {
            Bytes plain = readFile([copy stringByAppendingPathComponent:rel]);
            if (!encore_is_encrypted(plain)) { say(@"  %@: signed again", rel); Signing s = signingFor(plain); changes.push_back({rel, std::move(plain), s}); keep(changes.back(), copy); continue; }
            if (signsEverything() && !settle) fail(@"%@ is still encrypted", rel);
            say(@"  %@: still encrypted", rel); unsettled++;
        }

        say(@"  signing %zu files", changes.size());
        NSMutableArray *names = [NSMutableArray array];
        for (auto &c : changes) if (![c.path isEqual:a.executable]) [names addObject:c.path];
        [names addObject:a.executable];
        writeSigned(changes, copy);

        // Keep the App Store files, then swap. The record is complete before the first file changes.
        NSString *record = recordFolder(a.identifier), *originals = [record stringByAppendingPathComponent:@"originals"];
        remove(record); makeFolder(originals); chmod(originals.fileSystemRepresentation, 0700); chmod(kState.fileSystemRepresentation, 0755);
        for (NSString *rel in names) {
            NSString *to = [originals stringByAppendingPathComponent:rel]; makeFolder(to.stringByDeletingLastPathComponent);
            if (copyfile([a.path stringByAppendingPathComponent:rel].fileSystemRepresentation, to.fileSystemRepresentation, nullptr, COPYFILE_ALL | COPYFILE_CLONE)) fail(@"cannot keep %@: %s", rel, strerror(errno));
        }
        NSMutableArray *embedded = [NSMutableArray array];
        for (auto &l : libraries) [embedded addObject:@(fileName(l).c_str())];
        if (kEmbeds && !signOnly) [embedded addObjectsFromArray:markersOf(a.identifier)];
        // The marker is made first and the record says so: an app that is given back does not keep it.
        NSDictionary *entry = @{@"trustMarker": @(makeTrustMarker(a)), @"path": a.path, @"version": a.version, @"files": names, @"embedded": embedded,
                                @"library": kEmbeds ? digestOf(embedded) : sha256(kCompat), @"adapter": adapterOf(settings), @"allSigned": @(unsettled), @"decrypted": @(a.decrypted), @"outside": @(a.outside), @"date": NSDate.date};
        if (![entry writeToFile:[record stringByAppendingPathComponent:@"record.plist"] atomically:YES]) fail(@"cannot write the record");
        stopApp(a);
        try {
            if (embedded.count) embed(a, embedded);
            for (NSString *rel in names) @autoreleasepool {
                NSString *to = [a.path stringByAppendingPathComponent:rel]; struct stat st;
                if (stat(to.fileSystemRepresentation, &st)) fail(@"%@ disappeared", rel);
                Bytes b = readFile([copy stringByAppendingPathComponent:rel]);
                writeFile(to, b.data(), b.size(), &st);
            }
            if (a.waits && unlink(waitingMark(a.identifier).fileSystemRepresentation)) fail(@"cannot remove the mark: %s", strerror(errno));
        } catch (const std::exception &) { putBack(a, entry); throw; }
        say(@"  done");
    } catch (...) {                         // the reason is often in the helper's log: keep the last one
        copyfile(log.fileSystemRepresentation, kDecryptLog.fileSystemRepresentation, nullptr, COPYFILE_DATA);
        chmod(kDecryptLog.fileSystemRepresentation, 0644);       // the control app exports it, and it is not root
        remove(work); throw;
    }
    remove(work);
}

static void restoreApp(NSString *identifier) {
    NSDictionary *record = recordOf(identifier);
    if (!record) fail(@"no App Store files kept for %@", identifier);
    App a = findApp(identifier);
    if (!describes(record, a)) { remove(recordFolder(identifier)); fail(@"%@ was reinstalled or updated since; nothing to restore", a.name); }
    if (a.decrypted && a.major < 17) fail(@"%@ was only signed again, and does not open without that", a.name);
    if (record[@"discarded"]) fail(@"the App Store files of %@ were deleted: get it from the App Store again", a.name);
    Working working(a, @"Restoring");
    stopApp(a);
    if (a.decrypted && ![record[@"outside"] boolValue]) { makeFolder(waitingMark(identifier).stringByDeletingLastPathComponent); [NSData.data writeToFile:waitingMark(identifier) atomically:NO]; }
    putBack(a, record);
    remove(recordFolder(identifier));
    say(@"%@ is back to its App Store files", a.name);
}

static NSString *statePath(NSString *name) { return [kState stringByAppendingPathComponent:name]; }

// An update of the package reaches apps that carry its libraries only when they are copied again.
static void refreshEmbedded(const std::vector<App> &apps, bool manual) {
    if (!kEmbeds) return;
    for (auto &a : apps) @autoreleasepool {
        NSDictionary *record = recordOf(a.identifier);
        if (!record || !describes(record, a) || conditionOf(a) != Patched) continue;
        try {
            if (makeTrustMarker(a)) {           // adapted by an older version, which did not know about it
                NSMutableDictionary *marked = [record mutableCopy]; marked[@"trustMarker"] = @YES; record = marked;
                if (![marked writeToFile:[recordFolder(a.identifier) stringByAppendingPathComponent:@"record.plist"] atomically:YES]) fail(@"cannot write the record");
                say(@"%@: marked as trusted", a.name);
            }
            if (![record[@"embedded"] count]) continue;
            NSString *now = digestOf(record[@"embedded"]);
            if ([now isEqual:record[@"library"]]) continue;
            if (manual && !onlyMoved(now, record[@"library"])) {        // it keeps its libraries, but has to find the jailbreak
                struct stat like;
                if (!stat([a.path stringByAppendingPathComponent:a.executable].fileSystemRepresentation, &like)) noteRoot(a, like);
                continue;
            }
            embed(a, record[@"embedded"]);
            NSMutableDictionary *updated = [record mutableCopy]; updated[@"library"] = now;
            if (![updated writeToFile:[recordFolder(a.identifier) stringByAppendingPathComponent:@"record.plist"] atomically:YES]) fail(@"cannot write the record");
            say(@"%@: libraries updated", a.name);
        } catch (const std::exception &e) { say(@"%@: libraries not updated: %s", a.name, e.what()); }
    }
}

static NSString *const kStopped = @"iOS stopped it before it was finished, probably because memory was short";
static NSString *buildOf(const App &a) { return [NSString stringWithFormat:@"%@ %@", a.path, a.version]; }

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

static NSString *adapterNow() {
    static NSString *const adapter = []() -> NSString * {
        try { return adapterOf(settingsFrom(kData, kCompat)); } catch (const std::exception &) { return nil; }
    }();
    return adapter;
}
static bool outdated(const App &a, NSDictionary *record) {
    if (!record || !describes(record, a)) return false;
    if (adapterNow() && ![record[@"adapter"] isEqual:adapterNow()]) return true;
    if (!kEmbeds || ![record[@"embedded"] count]) return false;
    try { return ![digestOf(record[@"embedded"]) isEqual:record[@"library"]]; } catch (const std::exception &) { return false; }
}
// How failures.plist names the update of a patched app.
static NSString *updateOf(const App &a, NSString *adapter) { return [NSString stringWithFormat:@"%@ %@", buildOf(a), adapter]; }

// What the control app shows. `state`: unsupported, waiting, restored, failed, patched, outdated (patched by a version
// that did it differently or had other libraries; with a `reason` if the update failed), elsewhere, changed or unreadable.
// Always about what is installed now, and by one thread at a time (NewApps): an older list must not replace a newer one.
static void report() {
    static std::mutex one; std::lock_guard<std::mutex> lock(one);
    NSArray *skipped = [NSArray arrayWithContentsOfFile:statePath(@"skip.plist")];
    NSDictionary *failures = [NSDictionary dictionaryWithContentsOfFile:statePath(@"failures.plist")];
    NSMutableArray *out = [NSMutableArray array];
    for (auto &a : installedApps()) @autoreleasepool {
        if ((a.major < 17 && !a.decrypted) || access(a.path.fileSystemRepresentation, F_OK)) continue;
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
        if (kEmbeds && ours && [record[@"embedded"] count]) entry[@"libraries"] = @YES;          // "libraries" can be asked for
        entry[@"version"] = infoOf(a.path)[@"CFBundleShortVersionString"] ?: a.version;
        if (c == Patched && ours && [record[@"date"] isKindOfClass:NSDate.class]) entry[@"date"] = record[@"date"];
        if (failed) { entry[@"reason"] = failure[@"reason"] ?: @""; entry[@"tries"] = @([failure[@"tries"] intValue]); }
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
        [@(e.what()) writeToFile:reason atomically:YES encoding:NSUTF8StringEncoding error:nil];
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
// Anyone may write to kWork too, and put a link in the place of this folder. What follows it would then be done to another folder: it is
// opened to everyone and emptied. So it has to be a folder, and root's, which nobody else can move away because kWork is sticky.
static bool ownChoices() {
    const char *path = kChoices.fileSystemRepresentation;
    for (int look = 0; look < 3; look++) {
        mkdir(path, 0777);
        int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC); struct stat opened, there;
        if (fd >= 0) {
            const bool ours = !fchown(fd, 0, 0) && !fchmod(fd, 0777) && !fstat(fd, &opened) && !lstat(path, &there)
                && opened.st_dev == there.st_dev && opened.st_ino == there.st_ino;
            close(fd);
            if (ours) return true;
        } else unlink(path);                // the link itself, or a file
    }
    return false;
}
static int sUpdated = 0;                    // by themselves, since the last notification about that
static void tellReady(const App &a, bool libraries = false) {
    notify(a.identifier, [NSString stringWithFormat:ELText(@"%@ is ready", @"“%@”已准备就绪"), a.name],
           libraries ? ELText(@"Its libraries were installed again.", @"已重新安装兼容库。")
                     : ELText(@"It is patched and can be opened.", @"已打好补丁，现在可以打开 App。"));
}
static void tellFailure(const App &a, bool update, NSString *reason, bool again) {
    NSString *title = update ? ELText(@"%@ was not updated", @"“%@”补丁更新失败") : ELText(@"%@ could not be patched", @"无法为“%@”打补丁");
    notify(a.identifier, [NSString stringWithFormat:title, a.name],
           [NSString stringWithFormat:ELText(@"%@.%@%@", @"%@。%@%@"), ELReason(reason),
            update ? ELText(@" It keeps its older patch.", @"将继续使用旧补丁。") : @"",
            again ? ELText(@" It will be tried again by itself.", @"稍后会自动重试。") : @""]);
}
static void forgetFailure(NSString *identifier) {
    NSString *file = statePath(@"failures.plist");
    NSMutableDictionary *failures = [NSMutableDictionary dictionaryWithContentsOfFile:file];
    [failures removeObjectForKey:identifier]; [failures writeToFile:file atomically:YES];
}
static void serve(NSString *identifier, NSString *action) {
    if ([action isEqual:@"clean"]) return;
    if ([action isEqual:@"clear-logs"]) { clearLogs(); return; }
    App a = findApp(identifier); NSDictionary *record = recordOf(identifier);
    if ([action isEqual:@"leave"]) {
        if (record && conditionOf(a) == Patched) restoreApp(identifier);
        setSkipped(identifier, true); forgetFailure(identifier);
        say(@"%@: left alone from now on", a.name);
        return;
    }
    if ([action isEqual:@"discard"]) { discardKept(a); return; }
    if ([action isEqual:@"libraries"]) {
        if (conditionOf(a) != Patched || !record || !describes(record, a)) fail(@"%@ is not patched", a.name);
        if (!kEmbeds || ![record[@"embedded"] count]) fail(@"%@ has no libraries of Encore Lite in it", a.name);
        Working working(a, @"Updating");
        stopApp(a);                         // a running one would go on with the old ones
        embed(a, record[@"embedded"]);
        NSMutableDictionary *updated = [record mutableCopy]; updated[@"library"] = digestOf(record[@"embedded"]); updated[@"date"] = NSDate.date;
        if (![updated writeToFile:[recordFolder(identifier) stringByAppendingPathComponent:@"record.plist"] atomically:YES]) fail(@"cannot write the record");
        tellReady(a, true);
        return;
    }
    setSkipped(identifier, false);
    const bool update = conditionOf(a) == Patched;
    // Asked for while an automatic pass was at it.
    if (update && record && describes(record, a) && adapterNow() && !outdated(a, record)) return;
    NSString *file = statePath(@"failures.plist");
    NSMutableDictionary *failures = [NSMutableDictionary dictionaryWithContentsOfFile:file] ?: [NSMutableDictionary dictionary];
    // Asked for again after a failure: accept libraries that could not be decrypted, as the last automatic try does.
    const bool again = [failures[identifier][@"build"] isEqual:buildOf(a)];
    try {
        if (update) undoHalfSigned(a);
        separately(a, update && conditionOf(a) == Patched, again);
        [failures removeObjectForKey:identifier];
        if (update) notify(identifier, [NSString stringWithFormat:ELText(@"%@ is updated", @"“%@”已更新"), a.name],
                           ELText(@"Its patch is up to date.", @"补丁已更新至最新版本。"));
        else tellReady(a);
    }
    catch (const std::exception &e) {
        // Three tries: the next is up to the user.
        NSString *build = conditionOf(a) == Store ? buildOf(a) : update && adapterNow() ? updateOf(a, adapterNow()) : nil;
        if (build) { failures[identifier] = @{@"build": build, @"tries": @3, @"reason": @(e.what()) ?: @""}; [failures writeToFile:file atomically:YES]; }
        tellFailure(a, update, @(e.what()), false);
        throw;
    }
    [failures writeToFile:file atomically:YES];
}
// Says whether there was anything to do.
static bool serveRequests() {
    bool any = false;
    for (NSString *identifier in requests()) @autoreleasepool {
        NSString *path = [kChoices stringByAppendingPathComponent:identifier]; char what[16] = {0}; struct stat st;
        int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
        if (fd >= 0) { if (fstat(fd, &st) || !S_ISREG(st.st_mode) || read(fd, what, sizeof what - 1) < 0) what[0] = 0; close(fd); }
        remove(path);                       // first, so that a request that ends badly is not repeated
        NSString *action = [@(what) ?: @"" stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (![@[@"adapt", @"leave", @"discard", @"clean", @"libraries", @"clear-logs"] containsObject:action]) continue;
        say(@"%@: asked for: %@", identifier, action);
        NSString *error = @""; any = true;
        try { serve(identifier, action); } catch (const std::exception &e) { error = @(e.what()) ?: @"unknown error"; say(@"%@: %@", identifier, error); }
        publishNow();
        NSMutableDictionary *results = [NSMutableDictionary dictionaryWithContentsOfFile:statePath(@"result.plist")] ?: [NSMutableDictionary dictionary];
        for (NSString *old in results.allKeys)
            if (![results[old] isKindOfClass:NSDictionary.class] || [results[old][@"date"] timeIntervalSinceNow] < -3600) [results removeObjectForKey:old];
        results[identifier] = @{@"action": action, @"error": error, @"date": NSDate.date};
        tell(@"result.plist", results);
    }
    return any;
}

// Patches what the App Store installed or updated since the last run. An app that fails is tried again on later runs
// (the phone may have been locked), three times for each version.
// Says whether another pass is needed: launchd does not report apps that arrive meanwhile.
static bool automaticPass() {
    shortenLog();
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:kWork error:nil])        // of a killed run
        if ([name hasPrefix:@"encore-patch-"]) remove([kWork stringByAppendingPathComponent:name]);
    serveRequests();
    sleep(4);                               // an app is registered shortly after its folder appears
    const struct timespec before = appsChanged();
    int patched = 0; auto apps = installedApps(); const bool manual = manualUpdates();
    refreshEmbedded(apps, manual);
    NSMutableDictionary *failures = [NSMutableDictionary dictionaryWithContentsOfFile:statePath(@"failures.plist")] ?: [NSMutableDictionary dictionary];
    NSArray *skipped = [NSArray arrayWithContentsOfFile:statePath(@"skip.plist")];
    for (auto &a : apps) if (!manual && ![skipped containsObject:a.identifier]) @autoreleasepool {
        try { undoHalfSigned(a); } catch (const std::exception &e) { say(@"%@: %s", a.name, e.what()); }
    }
    std::unique_ptr<RewriteSettings> settings; NSString *adapter = nil;
    publish(apps, skipped, failures, 3);
    // New apps first: those patched by an older version work already.
    std::vector<std::pair<App, bool>> todo;
    auto stopped = [&](const App &a) { return [failures[a.identifier][@"reason"] isEqual:kStopped]; };       // last: it may happen again
    for (bool update : {false, true}) for (bool late : {false, true}) for (auto &a : apps) if (stopped(a) == late && (a.major >= 17 || (a.decrypted && !update)) && a.major < 26 && ![skipped containsObject:a.identifier]) todo.push_back({a, update});
    bool chosen = false;
    for (auto &[a, update] : todo) @autoreleasepool {
        if (serveRequests()) {              // somebody waits for those: not only after all the others
            chosen = true; skipped = [NSArray arrayWithContentsOfFile:statePath(@"skip.plist")];
            failures = [NSMutableDictionary dictionaryWithContentsOfFile:statePath(@"failures.plist")] ?: [NSMutableDictionary dictionary];
        }
        shortenLog();
        if (update && manualUpdates()) break;
        if ([skipped containsObject:a.identifier]) continue;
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
            else tellReady(a);
            patched++; [failures removeObjectForKey:a.identifier];
        }
        catch (const std::exception &e) {
            say(@"%@: %s", a.name, e.what());
            failures[a.identifier] = @{@"build": build, @"tries": @(tries + 1), @"reason": @(e.what())};
            if (tries != 1) tellFailure(a, update, @(e.what()), tries == 0);        // the first time and the last
        }
        [failures writeToFile:statePath(@"failures.plist") atomically:YES];
        report();
    }
    const struct timespec now = appsChanged();
    const bool again = patched || chosen || requests().count || manual != manualUpdates() || now.tv_sec != before.tv_sec || now.tv_nsec != before.tv_nsec;
    if (!again) publish(apps, skipped, failures, 1);        // what failed waits for half an hour
    if (!again && sUpdated) {
        NSString *format = ELText(sUpdated == 1 ? @"%d app is up to date with this version of Encore Lite."
                                                : @"%d apps are up to date with this version of Encore Lite.",
                                  @"已为 %d 个 App 更新补丁，以适配当前版本的 Encore Lite。");
        notify(@"updates", ELText(@"Patches updated", @"补丁已更新"), [NSString stringWithFormat:format, sUpdated]);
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
    sAuto = true;
    for (int fd : {1, 2}) if (int flags = fcntl(fd, F_GETFL); flags >= 0) (void)fcntl(fd, F_SETFL, flags | O_APPEND);
    if (!ownChoices()) say(@"%@ cannot be used: %s", kChoices, strerror(errno));      // launchd watches it, the control app writes there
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
        try { restoreApp(identifier); } catch (const std::exception &e) { say(@"%@: %s", identifier, e.what()); failed = 1; }
    }
    return failed;
}

static int lockState() {                    // one run at a time
    makeFolder(kState); chmod(kState.fileSystemRepresentation, 0755);   // the control app (mobile) reads records; originals stay 0700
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
                    if (a.major < 17) continue;
                    Condition c = conditionOf(a);
                    printf("%-28s %-38s iOS %-6s %s\n", a.name.UTF8String, a.identifier.UTF8String, a.minimum.UTF8String,
                        a.major >= 26 ? "cannot run" : c == Store ? "not patched" : c == Patched ? (recordOf(a.identifier) ? "patched" : "patched elsewhere") : "changed by something else");
                }
                return 0;
            }
            if ([command isEqual:@"notify"] && argc == 5) return postNotification(args[2], args[3], args[4]);
            if ([command isEqual:@"probe"] && argc == 3) return probe(args[2]);
            if ([command isEqual:@"patch"] && argc == 3) { int l = lockState(); setSkipped(args[2], false); patchApp(findApp(args[2])); publishNow(); close(l); return 0; }
            if ([command isEqual:@"restore"] && argc == 3) { int l = lockState(); restoreApp(args[2]); setSkipped(args[2], true); close(l); return 0; }
            if ([command isEqual:@"restore-all"] && argc == 2) { int l = lockState(), r = restoreAll(); close(l); return r; }
            if ([command isEqual:@"one"] && argc == 5) return one(args[2], args[3], args[4]);          // for auto, which has the lock
            if ([command isEqual:@"auto"] && argc == 2) { stayAlive(); int l = lockState(), r = automatic(); close(l); return r; }
            if ([command isEqual:@"metallib"] && argc == 4) {
                MetallibResult r = retarget(args[2]);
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
