// A layout that asks for the data source while it is being set, and an app that makes the data source the first time it is asked for
// (shims/mobile/DataSourceInvalidation.m). The view here stands for iOS 16's, where setting the data source invalidates the layout at once.
#import <UIKit/UIKit.h>
#include <objc/message.h>

static int made, reloads;

// Newer systems leave the layout alone here. Put iOS 16's order back, before the fix is installed.
static void (*set)(id, SEL, id);
static void setAndInvalidate(UICollectionView *self, SEL s, id source) {
    set(self, s, source);
    ((void (*)(id, SEL))objc_msgSend)(self, sel_registerName("_invalidateLayoutForReload"));
}
static void invalidateAsBefore(UICollectionView *self, SEL s) {
    UICollectionViewLayout *layout = self.collectionViewLayout;
    [layout invalidateLayoutWithContext:[[layout.class invalidationContextClass] new]];
}
__attribute__((constructor(101))) static void asOnSixteen(void) {
    Method m = class_getInstanceMethod(objc_getClass("UICollectionView"), @selector(setDataSource:));
    method_setImplementation(class_getInstanceMethod(objc_getClass("UICollectionView"), sel_registerName("_invalidateLayoutForReload")), (IMP)invalidateAsBefore);
    set = (void *)method_setImplementation(m, (IMP)setAndInvalidate);
}

@interface Layout : UICollectionViewFlowLayout @property (nonatomic, copy) void (^ask)(void); @end
@implementation Layout
- (void)invalidateLayoutWithContext:(UICollectionViewLayoutInvalidationContext *)context { if (self.ask) self.ask(); [super invalidateLayoutWithContext:context]; }
@end
@interface Source : NSObject <UICollectionViewDataSource> @end
@implementation Source
- (NSInteger)collectionView:(UICollectionView *)view numberOfItemsInSection:(NSInteger)section { return 3; }
- (UICollectionViewCell *)collectionView:(UICollectionView *)view cellForItemAtIndexPath:(NSIndexPath *)path { return [view dequeueReusableCellWithReuseIdentifier:@"c" forIndexPath:path]; }
@end
@interface Screen : NSObject @property (nonatomic, strong) UICollectionView *view; @property (nonatomic, strong) Source *lazySource; @end
@implementation Screen
- (Source *)source {
    if (!_lazySource) {
        if (++made > 50) { puts("made data sources without end"); exit(1); }
        Source *source = [Source new]; self.view.dataSource = source; _lazySource = source;
    }
    return _lazySource;
}
@end

int main(void) { @autoreleasepool {
    Method m = class_getInstanceMethod(UICollectionView.class, sel_registerName("_invalidateLayoutForReload"));
    printf("_invalidateLayoutForReload %s here\n", m ? "is" : "is not");
    Screen *screen = [Screen new]; Layout *layout = [Layout new];
    screen.view = [[UICollectionView alloc] initWithFrame:CGRectMake(0, 0, 300, 300) collectionViewLayout:layout];
    [screen.view registerClass:UICollectionViewCell.class forCellWithReuseIdentifier:@"c"];
    __weak Screen *weak = screen; layout.ask = ^{ reloads++; (void)[weak source]; };
    Source *source = [screen source];
    if (made != 1 || screen.view.dataSource != source) { printf("%d data sources, the view has %s\n", made, screen.view.dataSource == source ? "the right one" : "another"); return 1; }
    const int before = reloads;
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    [screen.view layoutIfNeeded];
    if (m && reloads == before) return puts("the layout was never told"), 1;
    if ([screen.view numberOfItemsInSection:0] != 3 || made != 1) return puts("the items are missing"), 1;
    puts("Lazy data source passed"); return 0;
} }
