import SwiftUI

// Approximate the iOS 17 safe-area inset with layout padding on iOS 16.
public struct SafeAreaPaddingModifier: ViewModifier {
    private let edges: Edge.Set
    private let insets: EdgeInsets?

    @_silgen_name("$s7SwiftUI23SafeAreaPaddingModifierV5edges6insetsAcA4EdgeO3SetV_AA0I6InsetsVSgtcfC")
    public init(edges: Edge.Set, insets: EdgeInsets?) {
        self.edges = edges
        self.insets = insets
    }

    // Not padding: a scroll view goes on to the edge, with its content inset, so that the next card shows there.
    public func body(content: Content) -> some View {
        let given = insets ?? EdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 16)
        return content._safeAreaInsets(EdgeInsets(
            top: edges.contains(.top) ? given.top : 0,
            leading: edges.contains(.leading) ? given.leading : 0,
            bottom: edges.contains(.bottom) ? given.bottom : 0,
            trailing: edges.contains(.trailing) ? given.trailing : 0
        ))
    }
}

// iOS 16 uses NavigationBarItem.TitleDisplayMode for the inline title.
public struct ToolbarTitleDisplayMode {
    var isLarge = false
    var isInlineLarge = false
    public static var automatic: Self { Self(isLarge: true) }
    public static var inlineLarge: Self { Self(isInlineLarge: true) }
    public static var inline: Self { Self() }
    public static var large: Self {
        @_silgen_name("$s7SwiftUI23ToolbarTitleDisplayModeV5largeACvgZ") get { Self(isLarge: true) }
    }
}

extension View {
    @_silgen_name("$s7SwiftUI4ViewPAAE23toolbarTitleDisplayModeyQrAA07ToolbarefG0VF")
    public func encoreTitleMode(_ mode: ToolbarTitleDisplayMode) -> some View {
        #if os(iOS)
        return navigationBarTitleDisplayMode(mode.isLarge ? .large : .inline)
        #else
        return self
        #endif
    }
}

// Leave hardware key events with UIKit on iOS 16. The controls retain their
// touch and software keyboard behavior.
public struct KeyPress: Sendable, CustomDebugStringConvertible {
    public var characters: String { String(key.character) }
    public var debugDescription: String { "KeyPress(\(characters))" }
    public struct Phases: OptionSet, Sendable, CustomDebugStringConvertible {
        public static let up = Phases(rawValue: 4)
        public static let all: Phases = [.down, .repeat, .up]
        public var debugDescription: String { "KeyPress.Phases(\(rawValue))" }
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let down = Phases(rawValue: 1)
        public static let `repeat` = Phases(rawValue: 2)
    }
    public enum Result { case handled, ignored }
    public let phase: Phases
    public let key: KeyEquivalent
    public let modifiers: EventModifiers
}

extension View {
    @available(iOS 17.0, *)
    @_silgen_name("$s7SwiftUI4ViewPAAE10onKeyPress4keys6phases6actionQrShyAA0E10EquivalentVG_AA0eF0V6PhasesVAL6ResultOALctF")
    public func encoreKeySet(keys: Set<KeyEquivalent>, phases: KeyPress.Phases,
                             action: @escaping (KeyPress) -> KeyPress.Result) -> some View { self }

    @_silgen_name("$s7SwiftUI4ViewPAAE10onKeyPress6phases6actionQrAA0eF0V6PhasesV_AH6ResultOAHctF")
    public func encoreKeyPhases(phases: KeyPress.Phases,
                                action: @escaping (KeyPress) -> KeyPress.Result) -> some View { self }

    @_silgen_name("$s7SwiftUI4ViewPAAE10onKeyPress_6actionQrAA0E10EquivalentV_AA0eF0V6ResultOyctF")
    public func encoreKeySingle(_ key: KeyEquivalent,
                                action: @escaping () -> KeyPress.Result) -> some View { self }
}

extension View {
    @_silgen_name("$s7SwiftUI4ViewPAAE21navigationDestination4item11destinationQrAA7BindingVyqd__SgG_qd_0_qd__ctSHRd__AaBRd_0_r0_lF")
    public func encoreDestination<Item: Hashable, Destination: View>(
        item: Binding<Item?>, destination: @escaping (Item) -> Destination
    ) -> some View {
        navigationDestination(isPresented: Binding<Bool>(
            get: { item.wrappedValue != nil },
            set: { if !$0 { item.wrappedValue = nil } }
        )) {
            if let value = item.wrappedValue { destination(value) }
        }
    }
}

// Use the last committed value to limit transaction changes to the update
// in which the observed value changes. The initial render has no previous value.
@frozen public struct _ValueTransactionModifier<Value: Equatable>: ViewModifier {
    public var value: Value
    public var transform: (inout Transaction) -> Void

    @_silgen_name("$s7SwiftUI25_ValueTransactionModifierV5value9transformACyxGx_yAA0D0VzctcfC")
    public init(value: Value, transform: @escaping (inout Transaction) -> Void) {
        self.value = value
        self.transform = transform
    }

    public func body(content: Content) -> some View {
        content.modifier(TransactionObserver(value, transform))
    }
}

private struct TransactionObserver<Value: Equatable>: ViewModifier {
    let value: Value
    let transform: (inout Transaction) -> Void
    private var previous: SwiftUI.State<Value>

    init(_ value: Value, _ transform: @escaping (inout Transaction) -> Void) {
        self.value = value
        self.transform = transform
        previous = SwiftUI.State(initialValue: value)
    }

    public func body(content: Content) -> some View {
        content.transaction { transaction in
            if previous.wrappedValue != value { transform(&transaction) }
        }.onChange(of: value) { previous.wrappedValue = $0 }
    }
}

import UIKit

// Resolve dimensions against the active iPhone window on systems that predate
// SwiftUI's container-relative layout API.
extension View {
    @_silgen_name("$s7SwiftUI4ViewPAAE22containerRelativeFrame_9alignment_QrAA4AxisO3SetV_AA9AlignmentV12CoreGraphics7CGFloatVAN_AGtctF")
    public func encoreContainerLength(_ axes: Axis.Set, alignment: Alignment,
                                      _ length: @escaping (CGFloat, Axis) -> CGFloat) -> some View {
        let window = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        let size = window?.safeAreaLayoutGuide.layoutFrame.size ?? UIScreen.main.bounds.size
        return frame(width: axes.contains(.horizontal) ? max(0, length(size.width, .horizontal)) : nil,
                     height: axes.contains(.vertical) ? max(0, length(size.height, .vertical)) : nil,
                     alignment: alignment)
    }

    @_silgen_name("$s7SwiftUI4ViewPAAE22containerRelativeFrame_9alignmentQrAA4AxisO3SetV_AA9AlignmentVtF")
    public func encoreContainerFull(_ axes: Axis.Set, alignment: Alignment) -> some View {
        encoreContainerLength(axes, alignment: alignment) { length, _ in length }
    }

    @_silgen_name("$s7SwiftUI4ViewPAAE22containerRelativeFrame_5count4span7spacing9alignmentQrAA4AxisO3SetV_S2i12CoreGraphics7CGFloatVAA9AlignmentVtF")
    public func encoreContainerSpan(_ axes: Axis.Set, count: Int, span: Int,
                                    spacing: CGFloat, alignment: Alignment) -> some View {
        encoreContainerLength(axes, alignment: alignment) { length, _ in
            (length + spacing) * CGFloat(span) / CGFloat(max(1, count)) - spacing
        }
    }

#if !ENCORE_MOBILE      // MobileScroll.swift
    @_silgen_name("$s7SwiftUI4ViewPAAE18scrollClipDisabledyQrSbF")
    public func encoreScrollClip(_ disabled: Bool) -> some View { self }
#endif

#if !ENCORE_MOBILE      // ScrollTargets.swift
    @_silgen_name("$s7SwiftUI4ViewPAAE18scrollTargetLayout9isEnabledQrSb_tF")
    public func encoreScrollTargets(isEnabled: Bool) -> some View { self }
#endif
}

@frozen public struct _GeometryGroupEffect: ViewModifier {
    public init() {}
    public func body(content: Content) -> some View { content }
}

@frozen public struct StrokeShapeView<ShapeType: Shape, Style: ShapeStyle, Background: View>: View {
    public var view: ModifiedContent<_ShapeView<_StrokedShape<ShapeType>, Style>, _BackgroundModifier<Background>>
    public var body: some View { view }
}

@frozen public struct StrokeBorderShapeView<ShapeType: InsettableShape, Style: ShapeStyle, Background: View>: View {
    public var shape: ShapeType
    public var view: ModifiedContent<_ShapeView<_StrokedShape<ShapeType.InsetShape>, Style>, _BackgroundModifier<Background>>
    public var body: some View { view }
}

public struct SensoryFeedback: Equatable, Sendable {
    public struct Weight: Equatable, Sendable {
        let style: UIImpactFeedbackGenerator.FeedbackStyle
        public static var light: Self { Self(style: .light) }
        public static var medium: Self { Self(style: .medium) }
        #if ENCORE_MOBILE
        public static var heavy: Self { Self(style: .heavy) }
        #endif
    }
    public struct Flexibility: Equatable, Sendable {
        let style: UIImpactFeedbackGenerator.FeedbackStyle
        public static var soft: Self { Self(style: .soft) }
        #if ENCORE_MOBILE
        public static var solid: Self { Self(style: .rigid) }
        public static var rigid: Self { Self(style: .rigid) }
        #endif
    }
    private let style: UIImpactFeedbackGenerator.FeedbackStyle?
    private let intensity: Double

    #if ENCORE_MOBILE
    private var notification: UINotificationFeedbackGenerator.FeedbackType? = nil
    public static var success: Self { Self(style: nil, intensity: 1, notification: .success) }
    public static var error: Self { Self(style: nil, intensity: 1, notification: .error) }
    public static var warning: Self { Self(style: nil, intensity: 1, notification: .warning) }
    public static var impact: Self { Self(style: .medium, intensity: 1) }
    // The iOS 17 vocabulary maps onto the closest iOS 16 haptic.
    public static var increase: Self { Self(style: .light, intensity: 1) }
    public static var decrease: Self { Self(style: .light, intensity: 0.7) }
    public static var start: Self { Self(style: .medium, intensity: 1) }
    public static var stop: Self { Self(style: .medium, intensity: 1) }
    public static var alignment: Self { Self(style: nil, intensity: 1) }
    public static var levelChange: Self { Self(style: .rigid, intensity: 1) }
    public static var pathComplete: Self { Self(style: .medium, intensity: 1) }
    public struct SelectionFeedback: Hashable, Sendable {
        let raw: Int
        public static var maximum: Self { Self(raw: 0) }
        public static var minimum: Self { Self(raw: 1) }
        public static var on: Self { Self(raw: 2) }
        public static var off: Self { Self(raw: 3) }
    }
    public struct PressFeedback: Hashable, Sendable {
        let raw: Int
        public static var button: Self { Self(raw: 0) }
        public static var buttonIconOnly: Self { Self(raw: 1) }
        public static var slider: Self { Self(raw: 2) }
        public static var toggle: Self { Self(raw: 3) }
        public static var tab: Self { Self(raw: 4) }
    }
    public struct ReleaseFeedback: Hashable, Sendable {
        let raw: Int
        public static var slider: Self { Self(raw: 0) }
    }
    public static func selection(_ feedback: SelectionFeedback) -> Self { Self(style: nil, intensity: 1) }
    public static func press(_ feedback: PressFeedback) -> Self { Self(style: .light, intensity: 1) }
    public static func release(_ feedback: ReleaseFeedback) -> Self { Self(style: .light, intensity: 0.6) }
    #endif
    public static var selection: Self { Self(style: nil, intensity: 1) }
    public static func impact(weight: Weight, intensity: Double) -> Self {
        Self(style: weight.style, intensity: intensity)
    }
    public static func impact(flexibility: Flexibility, intensity: Double) -> Self {
        Self(style: flexibility.style, intensity: intensity)
    }
    @MainActor func play() {
        #if ENCORE_MOBILE
        if let notification {
            UINotificationFeedbackGenerator().notificationOccurred(notification)
            return
        }
        #endif
        if let style {
            UIImpactFeedbackGenerator(style: style).impactOccurred(intensity: min(1, max(0, intensity)))
        } else {
            UISelectionFeedbackGenerator().selectionChanged()
        }
    }
}

extension View {
    @_silgen_name("$s7SwiftUI4ViewPAAE15sensoryFeedback7trigger_Qrqd___AA07SensoryE0VSgqd___qd__tctSQRd__lF")
    public func encoreDynamicFeedback<T: Equatable>(trigger: T, _ feedback: @escaping (T, T) -> SensoryFeedback?) -> some View {
        onChange(of: trigger) { [trigger] value in feedback(trigger, value)?.play() }
    }

    @_silgen_name("$s7SwiftUI4ViewPAAE15sensoryFeedback_7trigger9conditionQrAA07SensoryE0V_qd__Sbqd___qd__tctSQRd__lF")
    public func encoreConditionalFeedback<T: Equatable>(_ feedback: SensoryFeedback, trigger: T,
                                                        condition: @escaping (T, T) -> Bool) -> some View {
        onChange(of: trigger) { [trigger] value in if condition(trigger, value) { feedback.play() } }
    }

    @_silgen_name("$s7SwiftUI4ViewPAAE15sensoryFeedback_7triggerQrAA07SensoryE0V_qd__tSQRd__lF")
    public func encoreFeedback<T: Equatable>(_ feedback: SensoryFeedback, trigger: T) -> some View {
        onChange(of: trigger) { _ in feedback.play() }
    }
}

public struct ContentMarginPlacement {
    let indicatorsOnly: Bool
    public static var scrollContent: Self { Self(indicatorsOnly: false) }
    public static var automatic: Self { Self(indicatorsOnly: false) }
    public static var scrollIndicators: Self { Self(indicatorsOnly: true) }
}

public struct ScrollAnchorRole: Hashable, Sendable {
    private let kind: UInt8
    public static var alignment: Self { Self(kind: 0) }
    public static var initialOffset: Self { Self(kind: 1) }
    public static var sizeChanges: Self { Self(kind: 2) }
}

extension View {
    @_silgen_name("$s7SwiftUI4ViewPAAE14contentMargins__3forQrAA4EdgeO3SetV_12CoreGraphics7CGFloatVSgAA22ContentMarginPlacementVtF")
    public func encoreMargin(_ edges: Edge.Set, _ length: CGFloat?, for placement: ContentMarginPlacement) -> some View {
        modifier(SafeAreaPaddingModifier(edges: placement.indicatorsOnly ? [] : edges, insets: length.map { EdgeInsets(top: $0, leading: $0, bottom: $0, trailing: $0) }))
    }

    @_silgen_name("$s7SwiftUI4ViewPAAE14contentMargins__3forQrAA4EdgeO3SetV_AA0G6InsetsVAA22ContentMarginPlacementVtF")
    public func encoreInsets(_ edges: Edge.Set, _ insets: EdgeInsets, for placement: ContentMarginPlacement) -> some View {
        modifier(SafeAreaPaddingModifier(edges: placement.indicatorsOnly ? [] : edges, insets: insets))
    }

    @_silgen_name("$s7SwiftUI4ViewPAAE19defaultScrollAnchor_3forQrAA9UnitPointVSg_AA0eF4RoleVtF")
    public func encoreAnchorRole(_ anchor: UnitPoint?, for role: ScrollAnchorRole) -> some View {
        background(ScrollAnchorProbe(anchor: anchor, role: role))
    }

    @_silgen_name("$s7SwiftUI4ViewPAAE19defaultScrollAnchoryQrAA9UnitPointVSgF")
    public func encoreAnchor(_ anchor: UnitPoint?) -> some View {
        background(ScrollAnchorProbe(anchor: anchor, role: nil))
    }
}

extension View {
    // mapped_name("$s7SwiftUI4ViewPAAE7popover4item16attachmentAnchor7contentQrAA7BindingVyqd__SgG_AA017PopoverAttachmentG0Oqd_0_qd__cts12IdentifiableRd__AaBRd_0_r0_lF")
    public nonisolated func encoreItemPopover<Item: Identifiable, Destination: View>(
        item: Binding<Item?>, attachmentAnchor: PopoverAttachmentAnchor,
        content: @escaping (Item) -> Destination
    ) -> some View {
        popover(item: item, attachmentAnchor: attachmentAnchor, arrowEdge: .top, content: content)
    }

    // mapped_name("$s7SwiftUI4ViewPAAE7popover11isPresented16attachmentAnchor7contentQrAA7BindingVySbG_AA017PopoverAttachmentH0Oqd__yctAaBRd__lF")
    public nonisolated func encoreBoolPopover<Destination: View>(
        isPresented: Binding<Bool>, attachmentAnchor: PopoverAttachmentAnchor,
        content: @escaping () -> Destination
    ) -> some View {
        popover(isPresented: isPresented, attachmentAnchor: attachmentAnchor, arrowEdge: .top, content: content)
    }
}

extension View {
    @_silgen_name("$s7SwiftUI4ViewPAAE17accessibilityHint_9isEnabledAA15ModifiedContentVyxAA31AccessibilityAttachmentModifierVGqd___SbtSyRd__lF")
    public nonisolated func encore_accessibilityHint<S: StringProtocol>(_ value: S, isEnabled: Bool) -> ModifiedContent<Self, AccessibilityAttachmentModifier> {
        isEnabled ? accessibilityHint(value) : accessibilityAddTraits([])
    }

    @_silgen_name("$s7SwiftUI4ViewPAAE18accessibilityLabel_9isEnabledAA15ModifiedContentVyxAA31AccessibilityAttachmentModifierVGAA4TextV_SbtF")
    public nonisolated func encore_accessibilityLabel(_ value: Text, isEnabled: Bool) -> ModifiedContent<Self, AccessibilityAttachmentModifier> {
        isEnabled ? accessibilityLabel(value) : accessibilityAddTraits([])
    }

    @_silgen_name("$s7SwiftUI4ViewPAAE18accessibilityLabel_9isEnabledAA15ModifiedContentVyxAA31AccessibilityAttachmentModifierVGqd___SbtSyRd__lF")
    public nonisolated func encore_accessibilityLabel<S: StringProtocol>(_ value: S, isEnabled: Bool) -> ModifiedContent<Self, AccessibilityAttachmentModifier> {
        isEnabled ? accessibilityLabel(value) : accessibilityAddTraits([])
    }

    @_silgen_name("$s7SwiftUI4ViewPAAE18accessibilityValue_9isEnabledAA15ModifiedContentVyxAA31AccessibilityAttachmentModifierVGAA4TextV_SbtF")
    public nonisolated func encore_accessibilityValue(_ value: Text, isEnabled: Bool) -> ModifiedContent<Self, AccessibilityAttachmentModifier> {
        isEnabled ? accessibilityValue(value) : accessibilityAddTraits([])
    }

    @_silgen_name("$s7SwiftUI4ViewPAAE18accessibilityValue_9isEnabledAA15ModifiedContentVyxAA31AccessibilityAttachmentModifierVGqd___SbtSyRd__lF")
    public nonisolated func encore_accessibilityValue<S: StringProtocol>(_ value: S, isEnabled: Bool) -> ModifiedContent<Self, AccessibilityAttachmentModifier> {
        isEnabled ? accessibilityValue(value) : accessibilityAddTraits([])
    }

    @_silgen_name("$s7SwiftUI4ViewPAAE19accessibilityHidden_9isEnabledAA15ModifiedContentVyxAA31AccessibilityAttachmentModifierVGSb_SbtF")
    public nonisolated func encore_accessibilityHidden(_ value: Bool, isEnabled: Bool) -> ModifiedContent<Self, AccessibilityAttachmentModifier> {
        isEnabled ? accessibilityHidden(value) : accessibilityAddTraits([])
    }

    @_silgen_name("$s7SwiftUI4ViewPAAE23accessibilityIdentifier_9isEnabledAA15ModifiedContentVyxAA31AccessibilityAttachmentModifierVGSS_SbtF")
    public nonisolated func encore_accessibilityIdentifier(_ value: String, isEnabled: Bool) -> ModifiedContent<Self, AccessibilityAttachmentModifier> {
        isEnabled ? accessibilityIdentifier(value) : accessibilityAddTraits([])
    }

}

extension ModifiedContent where Modifier == AccessibilityAttachmentModifier {
    @_silgen_name("$s7SwiftUI15ModifiedContentVA2A31AccessibilityAttachmentModifierVRs_rlE18accessibilityLabel_9isEnabledACyxAEGqd___SbtSyRd__lF")
    public nonisolated func encore_accessibilityLabel<S: StringProtocol>(_ value: S, isEnabled: Bool) -> Self {
        isEnabled ? accessibilityLabel(value) : self
    }

    @_silgen_name("$s7SwiftUI15ModifiedContentVA2A31AccessibilityAttachmentModifierVRs_rlE18accessibilityValue_9isEnabledACyxAEGAA4TextV_SbtF")
    public nonisolated func encore_accessibilityValue(_ value: Text, isEnabled: Bool) -> Self {
        isEnabled ? accessibilityValue(value) : self
    }

    @_silgen_name("$s7SwiftUI15ModifiedContentVA2A31AccessibilityAttachmentModifierVRs_rlE18accessibilityValue_9isEnabledACyxAEGqd___SbtSyRd__lF")
    public nonisolated func encore_accessibilityValue<S: StringProtocol>(_ value: S, isEnabled: Bool) -> Self {
        isEnabled ? accessibilityValue(value) : self
    }

}

public protocol CustomHoverEffect {}
public struct AutomaticHoverEffect: CustomHoverEffect, Sendable { public init() {} }
public struct EmptyHoverEffect: CustomHoverEffect, Sendable {}
extension CustomHoverEffect where Self == AutomaticHoverEffect {
    public static var automatic: Self { Self() }
}
extension View {
    @ViewBuilder
    @_silgen_name("$s7SwiftUI4ViewPAAE11hoverEffect_9isEnabledQrqd___SbtAA011CustomHoverE0Rd__lF")
    public func encoreHover<H: CustomHoverEffect>(_ effect: H, isEnabled: Bool) -> some View {
        if isEnabled { hoverEffect(HoverEffect.automatic) } else { self }
    }
}

public protocol VisualEffect { var parameters: EffectParameters { get } }
public struct EffectParameters: VisualEffect, Equatable {
    var opacity = 1.0
    var x: CGFloat = 0
    var y: CGFloat = 0
    var sx: CGFloat = 1
    var sy: CGFloat = 1
    var anchor = UnitPoint.center
    var angle = Angle.zero
    var transform = CGAffineTransform.identity
    var blur: CGFloat = 0
    var brightness = 0.0, contrast = 1.0, grayscale = 0.0, saturation = 1.0, hue = Angle.zero, blend = BlendMode.normal
    var turn: EffectTurn?, turn2: EffectTurn?, shaders: [EffectShader] = []
    public var parameters: Self { self }
}
public struct EmptyVisualEffect: VisualEffect {
    public var parameters: EffectParameters { EffectParameters() }
}
extension VisualEffect {
    @_silgen_name("$s7SwiftUI12VisualEffectPAAE7opacityyQrSdF")
    public func encoreOpacity(_ opacity: Double) -> some VisualEffect {
        var result = parameters
        result.opacity *= opacity
        return result
    }
    @_silgen_name("$s7SwiftUI12VisualEffectPAAE6offset1x1yQr12CoreGraphics7CGFloatV_AItF")
    public func encoreOffset(x: CGFloat, y: CGFloat) -> some VisualEffect {
        var result = parameters
        result.x += x
        result.y += y
        return result
    }
    @_silgen_name("$s7SwiftUI12VisualEffectPAAE05scaleD01x1y6anchorQr12CoreGraphics7CGFloatV_AjA9UnitPointVtF")
    public func encoreScaleXY(x: CGFloat, y: CGFloat, anchor: UnitPoint) -> some VisualEffect {
        var result = parameters
        result.sx *= x
        result.sy *= y
        result.anchor = anchor
        return result
    }
    @_silgen_name("$s7SwiftUI12VisualEffectPAAE05scaleD0_6anchorQr12CoreGraphics7CGFloatV_AA9UnitPointVtF")
    public func encoreScale(_ scale: CGFloat, anchor: UnitPoint) -> some VisualEffect {
        encoreScaleXY(x: scale, y: scale, anchor: anchor)
    }
}

struct EffectColors: ViewModifier {
    let p: EffectParameters
    func body(content: Content) -> some View {
        content.brightness(p.brightness).contrast(p.contrast).grayscale(p.grayscale).saturation(p.saturation).hueRotation(p.hue).blendMode(p.blend)
    }
}
private struct GeometryEffectReader<Effect: VisualEffect>: ViewModifier {
    let effect: @Sendable (EmptyVisualEffect, GeometryProxy) -> Effect
    var current = SwiftUI.State(initialValue: EffectParameters())
    func body(content: Content) -> some View {
        content.modifier(EffectOutput(p: current.wrappedValue))
            .onGeometryChange(for: EffectParameters.self) { [effect] proxy in
                effect(EmptyVisualEffect(), proxy).parameters.finite
            } action: { current.wrappedValue = $0 }
    }
}
extension View {
    @_silgen_name("$s7SwiftUI4ViewPAAE12visualEffectyQrqd__AA011EmptyVisualE0V_AA13GeometryProxyVtYbcAA0gE0Rd__lF")
    public func encoreVisual<E: VisualEffect>(_ effect: @escaping @Sendable (EmptyVisualEffect, GeometryProxy) -> E) -> some View {
        modifier(GeometryEffectReader(effect: effect))
    }
}

// iOS 16 animates SwiftUI values across successive display passes. The
// underlying CA transaction may finish before even the first pass. Use
// the nominal duration only for finite timing curves we can recognize.
// Unknown representations (including springs) retain CA delivery.
private func curveDuration(_ animation: Animation) -> Double? {
    func duration(_ value: Any, depth: Int) -> Double? {
        guard depth < 12 else { return nil }
        let fields = Mirror(reflecting: value)
        if let seconds = fields.descendant("duration") as? Double,
           fields.descendant("curve") != nil { return seconds }
        guard let inner = fields.descendant("animation"),
              let seconds = duration(inner, depth: depth + 1) else { return nil }
        if let delay = fields.descendant("delay") as? Double { return seconds + delay }
        if let speed = fields.descendant("speed") as? Double, speed > 0 { return seconds / speed }
        return nil
    }
    guard let base = Mirror(reflecting: animation).descendant("base"),
          let seconds = duration(base, depth: 0), seconds.isFinite, seconds > 0,
          seconds < 3600 else { return nil }
    return seconds
}

private func scheduleCompletion(_ animation: Animation?, _ completion: @escaping () -> Void) {
    guard let duration = animation.flatMap(curveDuration) else {
        CATransaction.setCompletionBlock {
            DispatchQueue.main.async { completion() }
        }
        return
    }
    // Registration may precede the actual mutation by synchronous work.
    // Start the clock when the current main-queue work yields. Wait for
    // CA independently so a long CA transaction doesn't pay twice.
    let ready = DispatchGroup()
    ready.enter()
    ready.enter()
    CATransaction.setCompletionBlock { ready.leave() }
    DispatchQueue.main.async {
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 1.0 / 60) {
            ready.leave()
        }
    }
    ready.notify(queue: .main) { completion() }
}

public struct AnimationCompletionCriteria: Hashable, Sendable {
    private let whenRemoved: Bool
    public static var logicallyComplete: Self { Self(whenRemoved: false) }
    public static var removed: Self { Self(whenRemoved: true) }
}

extension Transaction {
    @_silgen_name("$s7SwiftUI11TransactionV22addAnimationCompletion8criteria_yAA0eF8CriteriaV_yyctF")
    public mutating func encoreCompletion(criteria: AnimationCompletionCriteria, _ completion: @escaping () -> Void) {
        // Core Animation owns the previous block and calls it when the
        // associated animations finish, even after a new block is installed.
        // Calling it manually delivers earlier completions more than once.
        scheduleCompletion(animation, completion)
    }
}

@_silgen_name("$s7SwiftUI13withAnimation_18completionCriteria_0E0xAA0D0VSg_AA0d10CompletionF0VxyKXEyyctKlF")
public func encoreWithAnimation<Result>(_ animation: Animation?, completionCriteria: AnimationCompletionCriteria,
                                         _ body: () throws -> Result, completion: @escaping () -> Void) rethrows -> Result {
    CATransaction.begin()
    defer { CATransaction.commit() }
    let result = try withAnimation(animation, body)
    scheduleCompletion(animation, completion)
    return result
}

extension ContentShapeKinds {
    @_silgen_name("$s7SwiftUI17ContentShapeKindsV13accessibilityACvgZ")
    public static func encoreAccessibleShape() -> Self { .interaction }
}

public enum LayoutDirectionBehavior: Hashable, Sendable {
    case fixed
    case mirrors(in: LayoutDirection)
    public static var mirrors: Self { .mirrors(in: .rightToLeft) }
}

// Shape.layoutDirectionBehavior as a caller asks for it: iOS 16's Shape has no such requirement, so every shape gives the default.
@_silgen_name("$s7SwiftUI5ShapeP23layoutDirectionBehaviorAA06LayouteF0OvgTj")
public func encoreShapeDirection() -> LayoutDirectionBehavior { .mirrors }

@frozen public struct _LayoutDirectionBehaviorEffect: ViewModifier {
    public var behavior: LayoutDirectionBehavior
    public func body(content: Content) -> some View {
        content.flipsForRightToLeftLayoutDirection(behavior == .mirrors)
    }
}

extension Color {
    @_silgen_name("$s7SwiftUI5ColorV3mix4with2by2inA2C_SdAA8GradientV0C5SpaceVtF")
    public func encoreMix(with other: Color, by amount: Double, in space: Gradient.ColorSpace) -> Color {
        let ratio = CGFloat(min(1, max(0, amount)))
        if ratio == 0 { return self }
        if ratio == 1 { return other }
        let first = UIColor(self), second = UIColor(other)
        return Color(uiColor: UIColor { traits in
            let a = first.resolvedColor(with: traits), b = second.resolvedColor(with: traits)
            var ar: CGFloat = 0, ag: CGFloat = 0, ab: CGFloat = 0, aa: CGFloat = 0
            var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
            guard a.getRed(&ar, green: &ag, blue: &ab, alpha: &aa),
                  b.getRed(&br, green: &bg, blue: &bb, alpha: &ba) else { return ratio < 0.5 ? a : b }
            let alpha = aa + (ba - aa) * ratio
            let t = alpha > 0 ? ba * ratio / alpha : ratio
            func blend(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + (y - x) * t }
            return UIColor(red: blend(ar, br), green: blend(ag, bg), blue: blend(ab, bb), alpha: alpha)
        })
    }
}

// GeometryProxy.global describes the window, not the visible part of a
// nested scroll view. Measure a passive sibling of the content in its
// enclosing viewports, including when scrolling causes no SwiftUI layout.
private struct ScrollVisibilityReader: UIViewRepresentable {
    let threshold: Double
    let action: (Bool) -> Void

    final class Probe: UIView {
        var threshold = 0.5
        var action: ((Bool) -> Void)?
        private var visible = false
        private var pending = false
        private var observations: [NSKeyValueObservation] = []

        override func didMoveToWindow() {
            super.didMoveToWindow()
            observeParents()
        }
        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            observeParents()
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            schedule()
        }
        override var center: CGPoint {
            didSet { if center != oldValue { schedule() } }
        }

        private func observeParents() {
            observations.removeAll()
            if window != nil {
                var parent = superview
                while let view = parent {
                    if view is UIScrollView || view.clipsToBounds {
                        observations.append(view.observe(\.bounds) { [weak self] _, _ in
                            DispatchQueue.main.async { self?.schedule() }
                        })
                    }
                    parent = view.superview
                }
            }
            schedule()
        }

        func schedule() {
            guard !pending else { return }
            pending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pending = false
                let next = self.meetsThreshold()
                guard self.visible != next else { return }
                self.visible = next
                self.action?(next)
            }
        }

        private func meetsThreshold() -> Bool {
            guard let window, !bounds.isEmpty else { return false }
            let area = convert(bounds, to: window)
            guard !area.isEmpty else { return false }
            var clipped = area.intersection(window.bounds)
            var parent = superview
            while let view = parent {
                if view is UIScrollView || view.clipsToBounds {
                    clipped = clipped.intersection(view.convert(view.bounds, to: window))
                }
                if clipped.isEmpty { return false }
                parent = view.superview
            }
            return clipped.width * clipped.height >= threshold * area.width * area.height
        }

        func detach() {
            observations.removeAll()
            let notify = action
            action = nil
            if visible {
                visible = false
                DispatchQueue.main.async { notify?(false) }
            }
        }
    }

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        return view
    }
    func updateUIView(_ view: Probe, context: Context) {
        view.threshold = threshold
        view.action = action
        view.schedule()
    }
    static func dismantleUIView(_ view: Probe, coordinator: ()) { view.detach() }
}

extension View {
    @_silgen_name("$s7SwiftUI4ViewPAAE24onScrollVisibilityChange9threshold_QrSd_ySbctF")
    public func encoreScrollVisibility(threshold: Double, _ action: @escaping (Bool) -> Void) -> some View {
        background(ScrollVisibilityReader(threshold: threshold, action: action))
    }

    @_silgen_name("$s7SwiftUI4ViewPAAE16labelsVisibilityyQrAA0E0OF")
    public func encoreLabelsVisibility(_ visibility: Visibility) -> some View {
        Group { if visibility == .hidden { labelsHidden() } else { self } }
    }
}

extension ToolbarItemPlacement {
    @_silgen_name("$s7SwiftUI20ToolbarItemPlacementV13topBarLeadingACvgZ")
    public static func encoreTopLeading() -> Self { .navigationBarLeading }
    @_silgen_name("$s7SwiftUI20ToolbarItemPlacementV14topBarTrailingACvgZ")
    public static func encoreTopTrailing() -> Self { .navigationBarTrailing }
}

public struct ContainerBackgroundPlacement: Hashable, Sendable {
    // Empty: see MobileWidgetBackground.swift.
    public static var navigation: Self { .of(.screen) }
    @_silgen_name("$s7SwiftUI28ContainerBackgroundPlacementV19navigationSplitViewACvgZ")
    public static func encoreSplitPlacement() -> Self { .of(.screen) }
}

extension View {
    @_silgen_name("$s7SwiftUI4ViewPAAE19containerBackground_3forQrqd___AA09ContainerE9PlacementVtAA10ShapeStyleRd__lF")
    public func encoreContainerBackground<S: ShapeStyle>(_ style: S, for placement: ContainerBackgroundPlacement) -> some View {
#if ENCORE_MOBILE
        EncoreWidgetContainer(content: self, background: Rectangle().fill(style), alignment: ContainerPlace.take().marked(.center))
#else
        background(style, ignoresSafeAreaEdges: .all)
#endif
    }
}

public struct ListSectionSpacing {
    let value: CGFloat
    public static func custom(_ value: CGFloat) -> Self { Self(value: value) }
    public static var `default`: Self { Self(value: 35) }
    public static var compact: Self { Self(value: 17) }
}

public struct ListSectionSpacingTraitKey: _ViewTraitKey, EnvironmentKey {
    public static var defaultValue: ListSectionSpacing? { nil }
}

extension EnvironmentValues {
    public var listSectionSpacing: ListSectionSpacing? {
        get { self[ListSectionSpacingTraitKey.self] }
        set { self[ListSectionSpacingTraitKey.self] = newValue }
    }
}

public struct ContentUnavailableView<Label: View, Description: View, Actions: View>: View {
    let label: Label
    let description: Description
    let actions: Actions

    @_silgen_name("$s7SwiftUI22ContentUnavailableViewV5label11description7actionsACyxq_q0_GxyXE_q_yXEq0_yXEtcfC")
    public init(label: () -> Label, description: () -> Description, actions: () -> Actions) {
        self.label = label()
        self.description = description()
        self.actions = actions()
    }

    public var body: some View {
        VStack(spacing: 12) {
            label.font(.title2.bold())
            description.foregroundColor(.secondary)
            actions
        }.multilineTextAlignment(.center).padding().frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// iOS 16 presents the same destination with its ordinary navigation animation.
// Supply real value metadata and witnesses even when a zoom effect is absent.
public protocol NavigationTransition {}
public struct AutomaticNavigationTransition: NavigationTransition, Sendable { public init() {} }
extension NavigationTransition where Self == AutomaticNavigationTransition { public static var automatic: AutomaticNavigationTransition { .init() } }
public struct ZoomNavigationTransition: NavigationTransition {}

extension NavigationTransition where Self == ZoomNavigationTransition {
    @_silgen_name("$s7SwiftUI20NavigationTransitionPA2A04ZoomcD0VRszrlE4zoom8sourceID2inAEqd___AA9NamespaceV0H0VtSHRd__lFZ")
    public static func zoom<ID: Hashable>(sourceID: ID, in namespace: Namespace.ID) -> ZoomNavigationTransition {
        ZoomNavigationTransition()
    }
}

public protocol MatchedTransitionSourceConfiguration {}
public struct EmptyMatchedTransitionSourceConfiguration: MatchedTransitionSourceConfiguration {}

extension MatchedTransitionSourceConfiguration {
    @_silgen_name("$s7SwiftUI36MatchedTransitionSourceConfigurationPAAE9clipShapeyQrAA16RoundedRectangleVF")
    public func encoreRoundClip(_ shape: RoundedRectangle) -> some MatchedTransitionSourceConfiguration { self }
}

extension View {
    @_silgen_name("$s7SwiftUI4ViewPAAE20navigationTransitionyQrqd__AA010NavigationE0Rd__lF")
    public func encoreNavigationTransition<T: NavigationTransition>(_ transition: T) -> some View {
        background(GalleryHeaderProbe().allowsHitTesting(false))
    }

    @_silgen_name("$s7SwiftUI4ViewPAAE23matchedTransitionSource2id2in13configurationQrqd___AA9NamespaceV2IDVqd_0_AA012EmptyMatchedeF13ConfigurationVXEtSHRd__AA0mefN0Rd_0_r0_lF")
    public func encoreConfiguredSource<ID: Hashable, C: MatchedTransitionSourceConfiguration>(
        id: ID, in namespace: Namespace.ID, configuration: (EmptyMatchedTransitionSourceConfiguration) -> C
    ) -> some View { self }

    @_silgen_name("$s7SwiftUI4ViewPAAE23matchedTransitionSource2id2inQrqd___AA9NamespaceV2IDVtSHRd__lF")
    public func encoreMatchedSource<ID: Hashable>(id: ID, in namespace: Namespace.ID) -> some View { self }
}

// The SwiftUI shape arrived one release after the underlying Core Graphics
// operation. Keep the frozen layout used by the caller's generic shape values.
@_silgen_name("encore_subtract_path")
private func subtractPath(_ lhs: CGPath, _ rhs: CGPath, _ evenOdd: Bool) -> Unmanaged<CGPath>?

@frozen public struct _ShapeSubtraction<T: Shape, U: Shape>: Shape {
    public var lhs: T
    public var rhs: U
    public var eoFill: Bool

    public nonisolated func path(in rect: CGRect) -> Path {
        let input = lhs.path(in: rect)
        guard let result = subtractPath(input.cgPath, rhs.path(in: rect).cgPath, eoFill) else { return input }
        return Path(result.takeRetainedValue())
    }
    public nonisolated func sizeThatFits(_ proposal: ProposedViewSize) -> CGSize {
        lhs.sizeThatFits(proposal)
    }
    public nonisolated var animatableData: AnimatablePair<T.AnimatableData, U.AnimatableData> {
        get { AnimatablePair(lhs.animatableData, rhs.animatableData) }
        set { lhs.animatableData = newValue.first; rhs.animatableData = newValue.second }
    }
}

// The one-value geometry callback back-deploys to iOS 16. Keep the
// previous sample in this view's state for the two-value iOS 18 overload.
private struct GeometryChangePair<Value: Equatable>: ViewModifier {
    let transform: (GeometryProxy) -> Value
    let action: (Value, Value) -> Void
    private var prior = SwiftUI.State<Value?>(initialValue: nil)

    init(transform: @escaping (GeometryProxy) -> Value, action: @escaping (Value, Value) -> Void) {
        self.transform = transform
        self.action = action
    }

    func body(content: Content) -> some View {
        content.onGeometryChange(for: Value.self) { [transform] in transform($0) } action: { new in
            let old = prior.wrappedValue
            guard old != .some(new) else { return }
            prior.wrappedValue = .some(new)
            action(old ?? new, new)
        }
    }
}

extension View {
    @_silgen_name("$s7SwiftUI4ViewPAAE16onGeometryChange3for2of6actionQrqd__m_qd__AA0E5ProxyVcyqd___qd__tctSQRd__lF")
    public func encoreGeometryPair<Value: Equatable>(for type: Value.Type,
            of transform: @escaping (GeometryProxy) -> Value, action: @escaping (Value, Value) -> Void) -> some View {
        modifier(GeometryChangePair(transform: transform, action: action))
    }
}

extension View {
    @_silgen_name("$s7SwiftUI4ViewPAAE22onScrollGeometryChange3for2of6actionQrqd__m_qd__AA0eF0Vcyqd___qd__tctSQRd__lF")
    public func encoreScrollGeometry<Value: Equatable>(for type: Value.Type,
            of transform: @escaping (ScrollGeometry) -> Value, action: @escaping (Value, Value) -> Void) -> some View {
        background(GeometryProbe(transform: { transform(ScrollGeometry($0)) },
                                 action: { old, new, _ in action(old, new) }, deliverInitial: true).allowsHitTesting(false))
    }
    @_silgen_name("$s7SwiftUI4ViewPAAE19onScrollPhaseChangeyQryAA0eF0O_AFtcF")
    public func encoreScrollPhase(_ action: @escaping (ScrollPhase, ScrollPhase) -> Void) -> some View {
        background(GeometryProbe(transform: phase, action: { old, new, _ in action(old, new) }).allowsHitTesting(false))
    }
    @_silgen_name("$s7SwiftUI4ViewPAAE19onScrollPhaseChangeyQryAA0eF0O_AfA0efG7ContextVtcF")
    public func encoreScrollContext(_ action: @escaping (ScrollPhase, ScrollPhase, ScrollPhaseChangeContext) -> Void) -> some View {
        background(GeometryProbe(transform: phase, action: { old, new, scroll in
            action(old, new, ScrollPhaseChangeContext(geometry: ScrollGeometry(scroll)))
        }).allowsHitTesting(false))
    }
}
