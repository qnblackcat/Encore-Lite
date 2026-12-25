// Custom symbols built with newer asset tools keep their paths under a scaled and shifted group
// (`<g id="s" transform="matrix(...)">`). iOS 16's CoreSVG draws such a document correctly, but CoreUI takes the
// symbol's paths from it without that transform, so the symbol comes out blank or as a clipped corner. Apply the
// transform to the coordinates before the document is parsed.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <dlfcn.h>
#import <mach-o/dyld_images.h>
#import <mach/mach.h>
#include <ctype.h>
#include <math.h>
#include <stdlib.h>
#include "../common/ElleKit.h"
static void EncoreBakePath(NSString *d, const double m[6], NSMutableString *out) {
    const char *p = d.UTF8String;
    char command = 0;
    int index = 0;
    while (*p) {
        if (isspace((unsigned char)*p) || *p == ',') { p++; continue; }
        if (isalpha((unsigned char)*p) && *p != 'e' && *p != 'E') {
            command = *p++; index = 0;
            [out appendFormat:@"%c", command];
            continue;
        }
        char *end = NULL;
        double v = strtod(p, &end);
        if (end == p) { p++; continue; }
        p = end;
        int relative = islower((unsigned char)command);
        char kind = toupper((unsigned char)command);
        double a = m[0], scaleY = m[3], e = relative ? 0 : m[4], f = relative ? 0 : m[5];
        if (kind == 'H') v = a * v + e;
        else if (kind == 'V') v = scaleY * v + f;
        else if (kind == 'A') {            // rx ry rotation large sweep x y
            int slot = index % 7;
            if (slot == 0) v *= fabs(a);
            else if (slot == 1) v *= fabs(scaleY);
            else if (slot == 5) v = a * v + e;
            else if (slot == 6) v = scaleY * v + f;
        } else v = (index % 2 == 0) ? a * v + e : scaleY * v + f;
        [out appendFormat:@" %.5g", v];
        index++;
    }
}

// PoomSmart's SFSymbols tweak brings the system symbols of iOS 18, which have such a transform too, and applies it to them itself.
// Applied twice it moves them out of sight. Asked at the first of them, when all tweaks are loaded, and from dyld's own list:
// JailbreakHiding.m leaves tweaks out of what _dyld_get_image_name() tells.
static BOOL EncoreSystemSymbolsAreDone(void) {
    static BOOL done;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        struct task_dyld_info dyld;
        mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
        if (task_info(mach_task_self(), TASK_DYLD_INFO, (task_info_t)&dyld, &count)) return;
        const struct dyld_all_image_infos *all = (const void *)dyld.all_image_info_addr;
        const struct dyld_image_info *images = all->infoArray;      // NULL while dyld changes it
        for (uint32_t i = 0; images && i < all->infoArrayCount; i++) {
            const char *path = images[i].imageFilePath, *name = path ? strrchr(path, '/') : NULL;
            if (name && !strcmp(name, "/SFSymbols.dylib")) done = YES;
        }
    });
    return done;
}

// nil when the document needs no change.
static NSData *EncoreBakedSymbol(NSData *data) {
    if (data.length < 64 || data.length > (1 << 20)) return nil;
    NSString *svg = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (![svg containsString:@"-sfsymbols-"]) return nil;
    NSRegularExpression *group = [NSRegularExpression regularExpressionWithPattern:
        @"(<g id=\"s\")\\s+transform=\"matrix\\(([^)\"]+)\\)\"" options:0 error:NULL];
    NSTextCheckingResult *match = [group firstMatchInString:svg options:0 range:NSMakeRange(0, svg.length)];
    if (!match) return nil;
    double m[6] = {0};
    NSScanner *scanner = [NSScanner scannerWithString:[svg substringWithRange:[match rangeAtIndex:2]]];
    scanner.charactersToBeSkipped = [NSCharacterSet characterSetWithCharactersInString:@" ,"];
    for (int i = 0; i < 6; i++) if (![scanner scanDouble:&m[i]]) return nil;
    if (m[1] != 0 || m[2] != 0) return nil;       // only scale and translation
    if (fabs(m[0] - 17.0 / 2048) < 1e-6 && EncoreSystemSymbolsAreDone()) return nil;     // the scale of all system symbols, and only theirs
    // CoreUI then places the paths higher than their own canvas would; 0.09 of its height brings them level with a
    // system symbol (measured at 30 pt, regular and bold; below about 20 pt iOS 16 uses the stored bitmaps).
    NSRange box = [svg rangeOfString:@"viewBox=\"0 0 "];
    if (box.location == NSNotFound) return nil;
    NSScanner *sizes = [NSScanner scannerWithString:[svg substringFromIndex:NSMaxRange(box)]];
    double width = 0, height = 0;
    if (![sizes scanDouble:&width] || ![sizes scanDouble:&height]) return nil;
    m[5] += 0.09 * height;
    NSMutableString *result = [svg mutableCopy];
    NSRegularExpression *paths = [NSRegularExpression regularExpressionWithPattern:@"\\sd=\"([^\"]*)\"" options:0 error:NULL];
    for (NSTextCheckingResult *path in [[paths matchesInString:svg options:0 range:NSMakeRange(0, svg.length)] reverseObjectEnumerator]) {
        if (path.range.location < match.range.location) continue;
        NSMutableString *baked = [NSMutableString new];
        EncoreBakePath([svg substringWithRange:[path rangeAtIndex:1]], m, baked);
        [result replaceCharactersInRange:[path rangeAtIndex:1] withString:baked];
    }
    [result replaceCharactersInRange:match.range withString:@"<g id=\"s\""];
    return [result dataUsingEncoding:NSUTF8StringEncoding];
}

static CFTypeRef (*EncoreSVGDocument)(CFDataRef, CFDictionaryRef);

static CFTypeRef EncoreSymbolDocument(CFDataRef data, CFDictionaryRef options) {
    @autoreleasepool {
        NSData *baked = data ? EncoreBakedSymbol((__bridge NSData *)data) : nil;
        return EncoreSVGDocument(baked ? (__bridge CFDataRef)baked : data, options);
    }
}

__attribute__((constructor)) static void EncoreInstallSymbolTransforms(void) {
    void *svg = dlopen("/System/Library/PrivateFrameworks/CoreSVG.framework/CoreSVG", RTLD_LAZY);
    void *target = svg ? dlsym(svg, "CGSVGDocumentCreateFromData") : NULL;
    EncoreHookFunction hook = encoreHookFunction();
    if (target && hook) hook(target, (void *)EncoreSymbolDocument, (void **)&EncoreSVGDocument);
}
