// Color.Resolved, the iOS 17 ShapeStyle additions, and ShapeView.
import SwiftUI
import UIKit

private func encoreLinear(_ c: Float) -> Float {
    let a = abs(c)
    let v = a <= 0.04045 ? a / 12.92 : powf((a + 0.055) / 1.055, 2.4)
    return c < 0 ? -v : v
}

// SwiftUI keeps its environment in the traits while it updates a view, and a color it made reads its value from there; without it
// the light one (Claude's chat turned white in dark mode: it also asks outside an update). So the last traits that had it are kept,
// one for light and one for dark.
private final class EncoreEnvironmentTraits: @unchecked Sendable {
    static let shared = EncoreEnvironmentTraits()
    private let lock = NSLock()
    private var seen: [UIUserInterfaceStyle: UITraitCollection] = [:]
    func current(for style: UIUserInterfaceStyle) -> UITraitCollection {
        let traits = UITraitCollection.current, key = "_environmentWrapper"
        lock.lock(); defer { lock.unlock() }
        guard traits.responds(to: NSSelectorFromString(key)) else { return traits }
        if traits.value(forKey: key) != nil { seen[style] = traits; return traits }
        return seen[style] ?? traits
    }
}

private func encoreGamma(_ c: Float) -> Float {
    let a = abs(c)
    let v = a <= 0.0031308 ? a * 12.92 : 1.055 * powf(a, 1 / 2.4) - 0.055
    return c < 0 ? -v : v
}

extension Color {
    @available(iOS 17.0, *)
    @frozen public struct Resolved: Hashable {
        public var linearRed: Float
        public var linearGreen: Float
        public var linearBlue: Float
        public var opacity: Float

        public init(colorSpace: Color.RGBColorSpace = .sRGB, red: Float, green: Float, blue: Float, opacity: Float = 1) {
            var (r, g, b) = (red, green, blue)
            if colorSpace == .displayP3 {
                // Display P3 shares sRGB's transfer curve; convert the linear values between primaries.
                let (lr, lg, lb) = (encoreLinear(r), encoreLinear(g), encoreLinear(b))
                linearRed = 1.2249401 * lr - 0.2249402 * lg
                linearGreen = -0.0420569 * lr + 1.0420571 * lg
                linearBlue = -0.0196376 * lr - 0.0786361 * lg + 1.0982735 * lb
            } else {
                if colorSpace != .sRGBLinear { (r, g, b) = (encoreLinear(r), encoreLinear(g), encoreLinear(b)) }
                (linearRed, linearGreen, linearBlue) = (r, g, b)
            }
            self.opacity = opacity
        }

        public var red: Float { encoreGamma(linearRed) }
        public var green: Float { encoreGamma(linearGreen) }
        public var blue: Float { encoreGamma(linearBlue) }

        public var cgColor: CGColor {
            UIColor(red: CGFloat(red), green: CGFloat(green), blue: CGFloat(blue), alpha: CGFloat(opacity)).cgColor
        }
    }

    @available(iOS 17.0, *)
    public func resolve(in environment: EnvironmentValues) -> Color.EncoreSwiftUIMissing::Resolved {
        let style: UIUserInterfaceStyle = environment.colorScheme == .dark ? .dark : .light
        let traits = UITraitCollection(traitsFrom: [
            EncoreEnvironmentTraits.shared.current(for: style),
            UITraitCollection(userInterfaceStyle: style),
            UITraitCollection(accessibilityContrast: environment.colorSchemeContrast == .increased ? .high : .normal),
        ])
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        let color = UIColor(self).resolvedColor(with: traits)
        if !color.getRed(&r, green: &g, blue: &b, alpha: &a) { (r, g, b, a) = (0, 0, 0, 0) }
        return Color.EncoreSwiftUIMissing::Resolved(red: Float(r), green: Float(g), blue: Float(b), opacity: Float(a))
    }
}

@_silgen_name("encoreResolveCustomStyle")
private func resolveCustomStyle(_ result: UnsafeMutableRawPointer, _ environment: UnsafeRawPointer, _ style: UnsafeRawPointer, _ type: UnsafeRawPointer) -> Bool

// The body of `dispatch thunk of ShapeStyle.resolve(in:)` (Styles.s passes the indirect result register).
// iOS 16's ShapeStyle has no such requirement, so there is no witness to call. An app's own style is found in its conformance
// (shims/mobile/CustomStyle.c); for the system's, a generic caller can only allocate the result when it knows Resolved is
// Color.Resolved, so that is what gets written.
@available(iOS 17.0, *)
@_cdecl("encore_shape_style_resolve")
public func encoreShapeStyleResolve(_ result: UnsafeMutableRawPointer, _ environment: UnsafeRawPointer,
                             _ style: UnsafeRawPointer, _ type: UnsafeRawPointer) {
    if resolveCustomStyle(result, environment, style, type) { return }
    let metadata = unsafeBitCast(type, to: Any.Type.self)
    let values = environment.assumingMemoryBound(to: EnvironmentValues.self).pointee
    let color = metadata == Color.self ? style.load(as: Color.self) : Color.primary
    result.assumingMemoryBound(to: Color.EncoreSwiftUIMissing::Resolved.self).initialize(to: color.resolve(in: values))
}

// Styles whose Resolved is Never are primitive: the iOS 16 system draws them through _apply.
@available(iOS 17.0, *)
extension ShapeStyle where Resolved == Never {
    @available(iOS 17.0, *)
    public static func _apply(to type: inout _ShapeStyle_ShapeType) {}

    // Unreachable, as on iOS 17: there is no value of type Never to return.
    @available(iOS 17.0, *)
    public func resolve(in environment: EnvironmentValues) -> Never {
        preconditionFailure("\(Self.self) has no resolved style")
    }
}

// Inlined into clients as `.secondary` on an arbitrary style: the layout is Apple's frozen one.
@available(iOS 17.0, *)
@frozen public struct HierarchicalShapeStyleModifier<Base: ShapeStyle>: ShapeStyle {
    @usableFromInline var base: Base
    @usableFromInline var level: Int
    @usableFromInline init(base: Base, level: Int) {
        self.base = base
        self.level = level
    }
    public func _apply(to shape: inout _ShapeStyle_Shape) {
        // `.background.secondary` is a color of its own, for cards on a page; faded, it would draw nothing.
        if base is BackgroundStyle, level > 0 {
            let color: UIColor = level == 1 ? .secondarySystemBackground : level == 2 ? .tertiarySystemBackground : .quaternarySystemFill
            return AnyShapeStyle(Color(uiColor: color))._apply(to: &shape)
        }
        // iOS 16 cannot give an arbitrary style a level; fade it the way the levels look.
        let opacity: Double = level <= 0 ? 1 : level == 1 ? 0.5 : level == 2 ? 0.25 : 0.18
        base.opacity(opacity)._apply(to: &shape)
    }
    public static func _apply(to type: inout _ShapeStyle_ShapeType) {
        Base._apply(to: &type)
    }
}

@available(iOS 17.0, *)
public protocol ShapeView<Content>: View {
    associatedtype Content: Shape
    var shape: Content { get }
}

@available(iOS 17.0, *)
extension _ShapeView: ShapeView {}
