// Pictures and the photo picker.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// iOS 16 drops the fraction of an image's scale when SwiftUI shows it, so a scale below 1 (a large photo made to look small)
// becomes 0 and aborts. Only CoreUI's copy of the image is told 1.
static CGFloat (*imageScale)(id, SEL);
static CGFloat wholeScale(id description, SEL sel) {
    CGFloat scale = imageScale(description, sel);
    return scale > 0 && scale < 1 ? 1 : scale;
}
__attribute__((constructor)) static void keepSmallScales() {
    Method method = class_getInstanceMethod(NSClassFromString(@"CUINamedImageDescription"), @selector(scale));
    if (method) imageScale = (CGFloat (*)(id, SEL))method_setImplementation(method, (IMP)wholeScale);
}

// iOS 17's photo picker can tell of each photo at once, without its Cancel and Add. iOS 16's can too, for Messages.
static bool pickerIsEmbedded;
extern "C" void extraEmbedPicker() { pickerIsEmbedded = true; }
@interface PHPickerConfiguration : NSObject
- (void)_setAllowsContinuousSelection:(BOOL)allows;
- (void)_setUsesEmbeddedMessagesLayout:(BOOL)uses;
@end
static id (*pickerInit)(id, SEL, PHPickerConfiguration *);
static id initPicker(id self, SEL selector, PHPickerConfiguration *configuration) {
    if (pickerIsEmbedded && [configuration respondsToSelector:@selector(_setAllowsContinuousSelection:)] && [configuration respondsToSelector:@selector(_setUsesEmbeddedMessagesLayout:)]) {
        [configuration _setAllowsContinuousSelection:YES];
        [configuration _setUsesEmbeddedMessagesLayout:YES];
    }
    pickerIsEmbedded = false;
    return pickerInit(self, selector, configuration);
}
__attribute__((constructor)) static void watchPicker() {
    Method method = class_getInstanceMethod(NSClassFromString(@"PHPickerViewController"), NSSelectorFromString(@"initWithConfiguration:"));
    if (method) pickerInit = (id (*)(id, SEL, PHPickerConfiguration *))method_setImplementation(method, (IMP)initPicker);
}
