// Whether an installed app still waits for encore-patch. Shared by EncoreLaunch and its test on the Mac.
#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <string.h>
#include <unistd.h>

// Written by encore-patch (publish in patcher/main.mm): the paths of the apps it will not adapt now, because the user restored them
// or adapting them failed ("left"), and why it failed ("failed"). Without the file nothing is held back.
#define ENCORE_LAUNCH_STATE @"/private/var/tmp/encore-launch.plist"
#define ENCORE_LAUNCH_MARKS @"/private/var/tmp/encore-decrypted"

// Is the program as the App Store delivered it? encore-patch replaces it last, so this also tells when it has finished.
// `built`: the iOS it was built for, as 0x00MMmmpp, or 0.
static BOOL encoreProgram(NSString *program, uint32_t *built) {
    *built = 0;
    int fd = open(program.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return NO;
    uint32_t header[8] = {0}; NSMutableData *commands = nil;
    if (pread(fd, header, 32, 0) == 32 && header[0] == 0xFEEDFACF && header[5] < (16 << 20)) {
        commands = [NSMutableData dataWithLength:header[5]];
        if (pread(fd, commands.mutableBytes, header[5], 32) != (ssize_t)header[5]) commands = nil;
    }
    close(fd);
    const uint8_t *bytes = commands.bytes; size_t size = commands.length; BOOL encrypted = NO;
    for (size_t at = 0, i = 0; i < header[4] && at + 24 <= size; i++) {
        uint32_t c[6]; memcpy(c, bytes + at, 24);
        if (c[1] < 8 || c[1] > size - at) return NO;
        if (c[0] == 0x2c) encrypted = c[4] != 0;            // LC_ENCRYPTION_INFO_64, cryptid
        if (c[0] == 0x32) *built = c[3];                    // LC_BUILD_VERSION
        if (c[0] == 0x25) *built = c[2];                    // LC_VERSION_MIN_IPHONEOS
        at += c[1];
    }
    return encrypted;
}
static BOOL encoreEncrypted(NSString *program) { uint32_t built; return encoreProgram(program, &built); }

// Why encore-patch could not adapt the app, if it is still as the App Store delivered it.
static NSString *encoreFailure(NSString *app, NSString *state) {
    NSDictionary *failed = [NSDictionary dictionaryWithContentsOfFile:state][@"failed"];
    if (![failed isKindOfClass:NSDictionary.class]) return nil;
    NSString *(^plain)(NSString *) = ^(NSString *path) { return [path hasPrefix:@"/private/"] ? [path substringFromIndex:8] : path; };
    for (NSString *path in failed) {
        if (![plain(path) isEqual:plain(app)] || ![failed[path] isKindOfClass:NSString.class]) continue;
        NSString *program = [NSDictionary dictionaryWithContentsOfFile:[app stringByAppendingPathComponent:@"Info.plist"]][@"CFBundleExecutable"];
        return [program isKindOfClass:NSString.class] && encoreEncrypted([app stringByAppendingPathComponent:program]) ? failed[path] : nil;
    }
    return nil;
}

static BOOL encoreWaits(NSString *app, NSString *state, NSString *marks) {
    if (![app containsString:@"/containers/Bundle/Application/"]) return NO;
    NSArray *left = [NSDictionary dictionaryWithContentsOfFile:state][@"left"];
    if (![left isKindOfClass:NSArray.class]) return NO;
    NSString *(^plain)(NSString *) = ^(NSString *path) { return [path hasPrefix:@"/private/"] ? [path substringFromIndex:8] : path; };
    for (NSString *path in left) if ([path isKindOfClass:NSString.class] && [plain(path) isEqual:plain(app)]) return NO;
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[app stringByAppendingPathComponent:@"Info.plist"]];
    NSString *minimum = info[@"MinimumOSVersion"], *program = info[@"CFBundleExecutable"], *identifier = info[@"CFBundleIdentifier"];
    for (id value in @[minimum ?: @0, program ?: @0, identifier ?: @0]) if (![value isKindOfClass:NSString.class]) return NO;
    if (minimum.intValue >= 26 || [identifier hasPrefix:@"com.apple."]) return NO;      // as in automaticPass
    uint32_t built; BOOL encrypted = encoreProgram([app stringByAppendingPathComponent:program], &built);
    // Installed from decrypt.day: not encrypted, but marked until it is signed again (waitingMark in patcher/main.mm).
    // The mark names the copy that is being replaced, if there is one.
    NSString *replaced = [NSString stringWithContentsOfFile:[marks stringByAppendingPathComponent:identifier] encoding:NSUTF8StringEncoding error:nil];
    if (!encrypted && replaced && ![plain(replaced) isEqual:plain(app)]) return YES;
    // As needsNewer in patcher/main.mm: Info.plist may ask for more than the program does.
    if (built && [NSProcessInfo.processInfo isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion){built >> 16, built >> 8 & 255, built & 255}]) return NO;
    return encrypted && minimum.intValue >= 17;
}
