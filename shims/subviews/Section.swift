import SwiftUI

// SwiftUI's public initializer in the iOS 17 SDK stores a fourth field for
// expansion. Older UIKit hosts use SwiftUI.Section with three fields. Keep the
// newer layout at the call site, and build a native section for display.
@frozen public struct Section<Parent, Content, Footer> {
    public var header: Parent
    public var content: Content
    public var footer: Footer
    public var isExpanded: Binding<Bool>?

    @_silgen_name("$s7EncoreX7SectionV6create10isExpanded7content6header6footerACyxq_q0_GAA7BindingVySbGSg_q_xq0_tFZ")
    public static func create(isExpanded: Binding<Bool>?, content: Content, header: Parent, footer: Footer) -> Self {
        Self(header: header, content: content, footer: footer, isExpanded: isExpanded)
    }
}

extension Section: View where Parent: View, Content: View, Footer: View {
    public var body: some View {
        SwiftUI.Section(header: header, footer: footer) {
            if isExpanded?.wrappedValue ?? true { content }
        }
    }
}

extension Section where Parent: View, Content: View, Footer == EmptyView {
    @_silgen_name("$s7EncoreX7SectionVA2A4ViewRzAaDR_AA05EmptyD0VRs0_rlE6header7contentACyxq_AFGx_q_yXEtcfC")
    public init(header: Parent, content: () -> Content) {
        self.init(header: header, content: content(), footer: EmptyView(), isExpanded: nil)
    }
}

// SwiftUI's own initializers, for an app whose Section has the newer layout: the ones of iOS 16 write three fields (issue 14).
// The names are those of SwiftUI with this library's module; shims/mobile/SectionABI.h pairs them.
extension Section where Parent: View, Content: View, Footer: View {
    @_silgen_name("$s7EncoreX7SectionVA2A4ViewRzAaDR_AaDR0_rlE6header6footer7contentACyxq_q0_Gx_q0_q_yXEtcfC")
    public init(header: Parent, footer: Footer, content: () -> Content) {
        self.init(header: header, content: content(), footer: footer, isExpanded: nil)
    }
}

extension Section where Parent == EmptyView, Content: View, Footer: View {
    @_silgen_name("$s7EncoreX7SectionVA2A9EmptyViewVRszAA0E0R_AaFR0_rlE6footer7contentACyAEq_q0_Gq0__q_yXEtcfC")
    public init(footer: Footer, content: () -> Content) {
        self.init(header: EmptyView(), content: content(), footer: footer, isExpanded: nil)
    }
}

extension Section where Parent == EmptyView, Content: View, Footer == EmptyView {
    @_silgen_name("$s7EncoreX7SectionVA2A9EmptyViewVRszAA0E0R_AERs0_rlE7contentACyAEq_AEGq_yXE_tcfC")
    public init(content: () -> Content) {
        self.init(header: EmptyView(), content: content(), footer: EmptyView(), isExpanded: nil)
    }
}

extension Section where Parent == Text, Content: View, Footer == EmptyView {
    @_silgen_name("$s7EncoreX7SectionVA2A4TextVRszAA4ViewR_AA05EmptyE0VRs0_rlE_7contentACyAEq_AHGAA18LocalizedStringKeyV_q_yXEtcfC")
    public init(_ titleKey: LocalizedStringKey, content: () -> Content) {
        self.init(header: Text(titleKey), content: content(), footer: EmptyView(), isExpanded: nil)
    }
    @_silgen_name("$s7EncoreX7SectionVA2A4TextVRszAA4ViewR_AA05EmptyE0VRs0_rlE_7contentACyAEq_AHGqd___q_yXEtcSyRd__lufC")
    public init<S: StringProtocol>(_ title: S, content: () -> Content) {
        self.init(header: Text(title), content: content(), footer: EmptyView(), isExpanded: nil)
    }
}

extension Section where Parent: View, Content: View, Footer == EmptyView {
    @_silgen_name("$s7EncoreX7SectionVA2A4ViewRzAaDR_AA05EmptyD0VRs0_rlE10isExpanded7content6headerACyxq_AFGAA7BindingVySbG_q_yXExyXEtcfC")
    public init(isExpanded: Binding<Bool>, content: () -> Content, header: () -> Parent) {
        self.init(header: header(), content: content(), footer: EmptyView(), isExpanded: isExpanded)
    }
}
