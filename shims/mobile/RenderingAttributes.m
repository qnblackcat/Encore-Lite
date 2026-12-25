// Rendering attributes of a TextKit 2 text view that change after it was drawn.
//
// iOS 17 shows a new color once the view is told to display itself again. iOS 16 has the color in the lines it laid out, and
// -[UITextView setNeedsDisplay] reaches neither those nor the views they are drawn in: the text stays as it was until it is laid out anew.
// Gemini fades its answers in that way, and they stopped halfway (issue 12, which also describes the way out taken here).
//
// The range that changed is noted for each layout manager. When its text view is to be displayed, that part is laid out again.
#import <UIKit/UIKit.h>
#include <objc/runtime.h>
#include <objc/message.h>

static char changed;            // on a layout manager: the NSTextRange whose attributes are newer than what is on screen
static BOOL showing;

static void note(NSTextLayoutManager *manager, NSTextRange *range) {
    if (!range || showing || !NSThread.isMainThread) return;        // while laying out, an app adds what is shown right away
    NSTextRange *before = objc_getAssociatedObject(manager, &changed);
    objc_setAssociatedObject(manager, &changed, before ? [before textRangeByFormingUnionWithTextRange:range] : range, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void displayFragments(UIView *view) {
    for (UIView *sub in view.subviews) {
        if (strstr(object_getClassName(sub), "TextLayoutFragment")) [sub setNeedsDisplay];
        displayFragments(sub);
    }
}

static void show(UITextView *view) {
    if (showing || !NSThread.isMainThread) return;
    NSTextLayoutManager *manager = view.textLayoutManager;
    NSTextRange *range = manager ? objc_getAssociatedObject(manager, &changed) : nil;
    if (!range) return;
    objc_setAssociatedObject(manager, &changed, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    range = [range textRangeByIntersectingWithTextRange:manager.documentRange];     // the text can be shorter by now
    if (!range || range.empty) return;
    showing = YES;                                          // laying out displays the view again
    [manager invalidateLayoutForRange:range];
    if (view.window && !CGRectIsEmpty(view.bounds)) [manager.textViewportLayoutController layoutViewport];
    else [view setNeedsLayout];
    displayFragments(view);
    showing = NO;
}

static void (*addAttribute)(id, SEL, id, id, NSTextRange *);
static void add(id self, SEL s, id name, id value, NSTextRange *range) { addAttribute(self, s, name, value, range); note(self, range); }
static void (*removeAttribute)(id, SEL, id, NSTextRange *);
static void removeOne(id self, SEL s, id name, NSTextRange *range) { removeAttribute(self, s, name, range); note(self, range); }
static void (*setAttributes)(id, SEL, id, NSTextRange *);
static void setAll(id self, SEL s, id attributes, NSTextRange *range) { setAttributes(self, s, attributes, range); note(self, range); }

static IMP replace(Class cls, SEL s, IMP imp) {
    Method m = class_getInstanceMethod(cls, s);
    return m ? method_setImplementation(m, imp) : NULL;
}

// UITextView may have these from a class above it, which other views share.
static void after(Class cls, SEL s, id (^make)(IMP)) {
    Method m = class_getInstanceMethod(cls, s);
    if (!m) return;
    IMP old = method_getImplementation(m), now = imp_implementationWithBlock(make(old));
    if (!class_addMethod(cls, s, now, method_getTypeEncoding(m))) method_setImplementation(m, now);
}

__attribute__((constructor)) static void install(void) {
    Class manager = objc_getClass("NSTextLayoutManager"), view = objc_getClass("UITextView");
    if (!manager || !view) return;
    addAttribute = (void *)replace(manager, @selector(addRenderingAttribute:value:forTextRange:), (IMP)add);
    removeAttribute = (void *)replace(manager, @selector(removeRenderingAttribute:forTextRange:), (IMP)removeOne);
    setAttributes = (void *)replace(manager, @selector(setRenderingAttributes:forTextRange:), (IMP)setAll);
    after(view, @selector(setNeedsDisplay), ^id(IMP old) {
        return ^(UITextView *self) { ((void (*)(id, SEL))old)(self, @selector(setNeedsDisplay)); show(self); };
    });
    after(view, @selector(setNeedsDisplayInRect:), ^id(IMP old) {
        return ^(UITextView *self, CGRect rect) { ((void (*)(id, SEL, CGRect))old)(self, @selector(setNeedsDisplayInRect:), rect); show(self); };
    });
}
