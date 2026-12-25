// In Encore17.dylib. On iOS 16 shims/mobile/RenderingAttributes.m, in EncoreApps16.dylib, does this.
//
// A UITextView with TextKit 2 draws each paragraph in a view of its own. From iOS 18 on, asking the text view to draw again also
// draws those views again; iOS 16 and 17 only mark the text view, which draws nothing itself. Gemini fades in new words by changing
// their color and then asking for this, so its answers stayed as faint as they were when they appeared.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static Class fragmentView;

static void redraw(UIView *view, UITextView *text, CGRect rect, int depth) {
    for (UIView *child in view.subviews) {
        if ([child isKindOfClass:fragmentView]) {
            CGRect part = CGRectIntersection([child convertRect:rect fromView:text], child.bounds);
            if (!CGRectIsEmpty(part)) [child setNeedsDisplay];
        } else if (depth) redraw(child, text, rect, depth - 1);
    }
}

__attribute__((constructor)) static void install(void) {
    if (!(fragmentView = objc_getClass("_UITextLayoutFragmentView"))) return;
    Class c = UITextView.class;
    SEL all = @selector(setNeedsDisplay), some = @selector(setNeedsDisplayInRect:);
    void (*drawAll)(id, SEL) = (void *)class_getMethodImplementation(c, all);
    void (*drawSome)(id, SEL, CGRect) = (void *)class_getMethodImplementation(c, some);
    class_replaceMethod(c, all, imp_implementationWithBlock(^(UITextView *text) {
        drawAll(text, all);
        if (text.textLayoutManager) redraw(text, text, CGRectInfinite, 2);
    }), "v@:");
    class_replaceMethod(c, some, imp_implementationWithBlock(^(UITextView *text, CGRect rect) {
        drawSome(text, some, rect);
        if (text.textLayoutManager) redraw(text, text, rect, 2);
    }), method_getTypeEncoding(class_getInstanceMethod(UIView.class, some)));
}
