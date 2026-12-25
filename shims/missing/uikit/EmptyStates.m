// The Objective-C side of EmptyStates.swift: the classes Swift names, and the calls UIKit makes to a view controller that
// says what it shows when it is empty.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#pragma clang diagnostic ignored "-Wincomplete-implementation"
#pragma clang diagnostic ignored "-Wobjc-designated-initializers"
#pragma clang diagnostic ignored "-Wprotocol"
#pragma clang diagnostic ignored "-Wunguarded-availability-new"

extern void encoreUpdateEmptyState(const void *controller);

// What a Swift class overrides: UIKit gives the Swift spellings selectors of their own.
@interface UIViewController (EncoreEmptyStates)
- (void)_bridgedUpdateContentUnavailableConfigurationUsingState:(id)state;
@end

@implementation UIContentUnavailableConfigurationState { UITraitCollection *_traits; NSMutableDictionary *_custom; NSString *_text; }
- (instancetype)initWithTraitCollection:(UITraitCollection *)traits {
    if ((self = [super init])) { _traits = traits; _custom = [NSMutableDictionary new]; }
    return self;
}
- (instancetype)initWithCoder:(NSCoder *)coder { return [self initWithTraitCollection:UITraitCollection.currentTraitCollection]; }
- (void)encodeWithCoder:(NSCoder *)coder {}
+ (BOOL)supportsSecureCoding { return YES; }
- (id)copyWithZone:(NSZone *)zone { return self; }
- (UITraitCollection *)traitCollection { return _traits; }
- (void)setTraitCollection:(UITraitCollection *)traits { _traits = traits; }
- (NSString *)searchText { return _text; }
- (void)setSearchText:(NSString *)text { _text = [text copy]; }
- (id)customStateForKey:(NSString *)key { return _custom[key]; }
- (void)setCustomState:(id)state forKey:(NSString *)key { _custom[key] = state; }
- (id)objectForKeyedSubscript:(NSString *)key { return _custom[key]; }
- (void)setObject:(id)object forKeyedSubscript:(NSString *)key { _custom[key] = object; }
@end

@implementation UIContentUnavailableView { BOOL _scrolls; }
- (BOOL)isScrollEnabled { return _scrolls; }
- (void)setScrollEnabled:(BOOL)scrolls { _scrolls = scrolls; }
@end

static char pending;
static void nothing(id self, SEL _cmd, id state) {}
static void update(UIViewController *self, SEL _cmd, id state) { [self _bridgedUpdateContentUnavailableConfigurationUsingState:state]; }
static BOOL overrides(UIViewController *controller) {
    Class own = object_getClass(controller);
    return class_getMethodImplementation(own, @selector(updateContentUnavailableConfigurationUsingState:)) != (IMP)update
        || class_getMethodImplementation(own, @selector(_bridgedUpdateContentUnavailableConfigurationUsingState:)) != (IMP)nothing;
}
static UIContentUnavailableConfigurationState *state(UIViewController *self, SEL _cmd) {
    UIContentUnavailableConfigurationState *made = [[UIContentUnavailableConfigurationState alloc] initWithTraitCollection:self.traitCollection];
    UISearchController *search = self.navigationItem.searchController;
    if (search.active) made.searchText = search.searchBar.text;
    return made;
}
static void setNeedsUpdate(UIViewController *self, SEL _cmd) {
    if (objc_getAssociatedObject(self, &pending) || !overrides(self)) return;
    objc_setAssociatedObject(self, &pending, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak UIViewController *weak = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *controller = weak;
        if (!controller) return;
        objc_setAssociatedObject(controller, &pending, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (controller.viewIfLoaded.window) encoreUpdateEmptyState((__bridge const void *)controller);
    });
}
static void (*isAppearing)(id, SEL, BOOL);
static void appearing(UIViewController *self, SEL _cmd, BOOL animated) {
    isAppearing(self, _cmd, animated);
    if (overrides(self)) encoreUpdateEmptyState((__bridge const void *)self);
}

__attribute__((constructor)) static void install(void) {
    Class controller = objc_getClass("UIViewController");
    if (!controller) return;
    class_replaceMethod(controller, @selector(updateContentUnavailableConfigurationUsingState:), (IMP)update, "v@:@");
    class_replaceMethod(controller, @selector(_bridgedUpdateContentUnavailableConfigurationUsingState:), (IMP)nothing, "v@:@");
    class_replaceMethod(controller, @selector(contentUnavailableConfigurationState), (IMP)state, "@@:");
    class_replaceMethod(controller, sel_registerName("_bridgedContentUnavailableConfigurationState"), (IMP)state, "@@:");
    class_replaceMethod(controller, @selector(setNeedsUpdateContentUnavailableConfiguration), (IMP)setNeedsUpdate, "v@:");
    Method method = class_getInstanceMethod(controller, @selector(viewIsAppearing:));
    if (method) isAppearing = (void *)method_setImplementation(method, (IMP)appearing);
}
