// Weak references to an object while it goes away, and otherwise. Without shims/mobile/WeakReferences.c the runtime ends the process.
#import <Foundation/Foundation.h>
void *swift_unknownObjectWeakInit(void *reference, void *object);
void *swift_unknownObjectWeakAssign(void *reference, void *object);
void *swift_unknownObjectWeakLoadStrong(void *reference);
void swift_unknownObjectWeakDestroy(void *reference);

static void *first[2], *second[2]; static int gone;
@interface Leaving : NSObject @end
@implementation Leaving
- (void)dealloc { swift_unknownObjectWeakInit(first, (__bridge void *)self); swift_unknownObjectWeakAssign(second, (__bridge void *)self); gone++; }
@end

int main(void) {
    NSObject *kept = [NSObject new];
    swift_unknownObjectWeakInit(second, (__bridge void *)kept);
    void *strong = swift_unknownObjectWeakLoadStrong(second);
    if (strong != (__bridge void *)kept) return puts("a living object was lost"), 1;
    CFRelease(strong);
    @autoreleasepool { (void)[Leaving new]; }
    if (gone != 1 || swift_unknownObjectWeakLoadStrong(first) || swift_unknownObjectWeakLoadStrong(second)) return puts("a leaving object was kept"), 1;
    swift_unknownObjectWeakAssign(first, (__bridge void *)kept);
    kept = nil;
    if (swift_unknownObjectWeakLoadStrong(first)) return puts("not weak"), 1;
    swift_unknownObjectWeakAssign(first, NULL); swift_unknownObjectWeakInit(second, (__bridge void *)@7);    // nil and a tagged pointer
    void *number = swift_unknownObjectWeakLoadStrong(second);
    if (![(__bridge id)number isEqual:@7]) return puts("a tagged pointer was lost"), 1;
    swift_unknownObjectWeakDestroy(first); swift_unknownObjectWeakDestroy(second);
    puts("Weak references passed"); return 0;
}
