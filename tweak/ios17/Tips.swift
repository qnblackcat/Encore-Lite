import SwiftUI
import TipKit

// popoverTip(any Tip?, ...) of iOS 18. EncoreApps16 has it for its own TipKit, which takes a tip of iOS 17's for one of its own and
// crashes on showing it (Shazam, on a match). These hand the tip to iOS 17's. theos.py exports them under the names starting with
// _$E, to which the patcher then renames what an app imports (tweak/patcher/rewrite.cpp).
@available(iOS 17.0, *)
extension View {
    public func encorePopoverTip(_ tip: (any Tip)?, arrowEdge: Edge, action: @escaping (Tips.Action) -> Void) -> some View {
        encoreShow(tip, arrowEdge, action)
    }

    public func encorePopoverTip(_ tip: (any Tip)?, arrowEdge: Edge?, action: @escaping (Tips.Action) -> Void) -> some View {
        encoreShow(tip, arrowEdge ?? .top, action)
    }

    private func encoreShow(_ tip: (any Tip)?, _ edge: Edge, _ action: @escaping (Tips.Action) -> Void) -> AnyView {
        func show<T: Tip>(_ tip: T) -> AnyView { AnyView(popoverTip(tip, arrowEdge: edge, action: action)) }
        guard let tip else { return AnyView(self) }
        return show(tip)
    }
}
