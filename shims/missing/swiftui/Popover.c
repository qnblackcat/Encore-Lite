// SwiftUI's popoverCore (iOS 18.1), which `popover` of newer SDKs calls from inside the app, made of the popover iOS 16 has.
//
// It has to be that one, and not a sheet or another view of ours. The app has two copies of the question whether this is iOS 18.1: one in the
// code that makes the view, and one where the type of that view is looked up. An app for iOS 18.1 and later has the first one compiled away
// and always comes here, while the second one is asked at run time, says no, and takes the type of iOS 16's popover. SwiftUI then reads the
// view as that type. With the same view behind both names the two agree, whatever the answer. The names of the types, which end in QOMQ,
// are in Popover.s.
#include <stdbool.h>
#include <stdint.h>
#define SWIFT __attribute__((swiftcall))
#define OUT __attribute__((swift_indirect_result))
#define SELF __attribute__((swift_context))
#define NAME(core, rest) __asm__("_$s7SwiftUI4ViewPAAE" core rest)

extern SWIFT void popover(OUT void *out, void *transaction, void *location, bool value, const void *anchor, uint8_t edge, void *content, void *context,
                          const void *view, const void *contentType, const void *isView, const void *contentIsView, SELF const void *self)
    NAME("7popover11isPresented16attachmentAnchor9arrowEdge7contentQrAA7BindingVySbG_AA017PopoverAttachmentH0OAA0J0Oqd__yctAaBRd__lF", "");
extern SWIFT void popoverOfItem(OUT void *out, const void *item, const void *anchor, uint8_t edge, void *content, void *context, const void *view, const void *itemType,
                                const void *contentType, const void *isView, const void *identifiable, const void *contentIsView, SELF const void *self)
    NAME("7popover4item16attachmentAnchor9arrowEdge7contentQrAA7BindingVyqd__SgG_AA017PopoverAttachmentG0OAA0I0Oqd_0_qd__cts12IdentifiableRd__AaBRd_0_r0_lF", "");

// Edge.Set? to Edge: a bit per edge, in the order of Edge, and bit 8 for nil, which means the top edge.
static uint8_t edge(uint16_t edges) { edges &= edges >> 8 & 1 ? 0 : 15; return edges ? (uint8_t)__builtin_ctz(edges) : 0; }

SWIFT void popoverCore(OUT void *out, void *transaction, void *location, bool value, const void *anchor, uint16_t edges, bool detachable, void *content, void *context,
                       const void *view, const void *contentType, const void *isView, const void *contentIsView, SELF const void *self)
    NAME("11popoverCore11isPresented16attachmentAnchor10arrowEdges0F10Detachable7contentQrAA7BindingVySbG_AA017PopoverAttachmentI0OAA4EdgeO3SetVSgSbqd__yctAaBRd__lF", "");
SWIFT void popoverCore(OUT void *out, void *transaction, void *location, bool value, const void *anchor, uint16_t edges, bool detachable, void *content, void *context,
                       const void *view, const void *contentType, const void *isView, const void *contentIsView, SELF const void *self) {
    popover(out, transaction, location, value, anchor, edge(edges), content, context, view, contentType, isView, contentIsView, self);
}
SWIFT void popoverCoreOfItem(OUT void *out, const void *item, const void *anchor, uint16_t edges, void *content, void *context, const void *view, const void *itemType,
                             const void *contentType, const void *isView, const void *identifiable, const void *contentIsView, SELF const void *self)
    NAME("11popoverCore4item16attachmentAnchor10arrowEdges7contentQrAA7BindingVyqd__SgG_AA017PopoverAttachmentH0OAA4EdgeO3SetVSgqd_0_qd__cts12IdentifiableRd__AaBRd_0_r0_lF", "");
SWIFT void popoverCoreOfItem(OUT void *out, const void *item, const void *anchor, uint16_t edges, void *content, void *context, const void *view, const void *itemType,
                             const void *contentType, const void *isView, const void *identifiable, const void *contentIsView, SELF const void *self) {
    popoverOfItem(out, item, anchor, edge(edges), content, context, view, itemType, contentType, isView, identifiable, contentIsView, self);
}
