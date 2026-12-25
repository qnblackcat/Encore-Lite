// Translate the Objective-C mutation block to iOS 16's immutable trait API.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

@interface EncoreTraitBuilder : NSObject
@property (nonatomic,strong) UITraitCollection *current;
@property (nonatomic,strong) NSMapTable *extra;
@property (nonatomic) NSInteger imageDynamicRange, sceneCaptureState, listEnvironment;
@property (nonatomic,copy) NSString *typesettingLanguage;
@end
@implementation EncoreTraitBuilder
#define TRAIT(Type, name, Name) \
- (Type)name { return self.current.name; } \
- (void)set##Name:(Type)x { \
    UITraitCollection *next = [UITraitCollection traitCollectionWith##Name:x]; \
    self.current = [UITraitCollection traitCollectionWithTraitsFromCollections:@[self.current,next]]; \
}
TRAIT(UIUserInterfaceIdiom, userInterfaceIdiom, UserInterfaceIdiom)
TRAIT(UIUserInterfaceStyle, userInterfaceStyle, UserInterfaceStyle)
TRAIT(UITraitEnvironmentLayoutDirection, layoutDirection, LayoutDirection)
TRAIT(CGFloat, displayScale, DisplayScale)
TRAIT(UIUserInterfaceSizeClass, horizontalSizeClass, HorizontalSizeClass)
TRAIT(UIUserInterfaceSizeClass, verticalSizeClass, VerticalSizeClass)
TRAIT(UIForceTouchCapability, forceTouchCapability, ForceTouchCapability)
TRAIT(UIContentSizeCategory, preferredContentSizeCategory, PreferredContentSizeCategory)
TRAIT(UIDisplayGamut, displayGamut, DisplayGamut)
TRAIT(UIAccessibilityContrast, accessibilityContrast, AccessibilityContrast)
TRAIT(UIUserInterfaceLevel, userInterfaceLevel, UserInterfaceLevel)
TRAIT(UILegibilityWeight, legibilityWeight, LegibilityWeight)
#undef TRAIT
- (void)setObject:(id)value forTrait:(id)trait {
    if (value) [self.extra setObject:value forKey:trait]; else [self.extra removeObjectForKey:trait];
}
- (id)objectForTrait:(id)trait { return [self.extra objectForKey:trait]; }
- (void)setCGFloatValue:(CGFloat)value forTrait:(id)trait { [self setObject:@(value) forTrait:trait]; }
- (CGFloat)valueForCGFloatTrait:(id)trait { return [[self objectForTrait:trait] doubleValue]; }
- (void)setNSIntegerValue:(NSInteger)value forTrait:(id)trait { [self setObject:@(value) forTrait:trait]; }
- (NSInteger)valueForNSIntegerTrait:(id)trait { return [[self objectForTrait:trait] integerValue]; }
@end

typedef void (^Mutate)(EncoreTraitBuilder *);
static id modifyTraits(id receiver, SEL selector, Mutate mutate) {
    EncoreTraitBuilder *builder = [EncoreTraitBuilder new];
    builder.current = object_isClass(receiver) ? [UITraitCollection new] : receiver;
    builder.extra = [NSMapTable strongToStrongObjectsMapTable];
    if (mutate) mutate(builder);
    return builder.current;
}
__attribute__((constructor)) static void installTraitConstruction(void) {
    Class traits = objc_getClass("UITraitCollection");
    if (!traits) return;
    // Not class_addMethod: AppSelectorGaps.m comes first with ones that change nothing, and those stayed. Shazam asked for a dark
    // color, got the light one, and stopped because it was out of range.
    class_replaceMethod(object_getClass(traits), sel_registerName("traitCollectionWithTraits:"), (IMP)modifyTraits, "@@:@?");
    class_replaceMethod(traits, sel_registerName("traitCollectionByModifyingTraits:"), (IMP)modifyTraits, "@@:@?");
}
