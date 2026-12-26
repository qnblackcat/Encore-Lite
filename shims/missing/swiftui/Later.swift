// What the compiler's own list of iOS 17 and 18's API still had after the SDK's stub files, which leave names out.
import SwiftUI
import UIKit
import Observation

// MARK: - Tables whose columns the user arranges

// An iPhone shows the first column only, and an iPad on iOS 16 cannot hide or move one: the app's choice is kept, not used.
@available(iOS 17.0, *)
extension Table {
    public init(of valueType: Value.Type, columnCustomization: Binding<EncoreSwiftUIMissing::TableColumnCustomization<Value>>, @TableColumnBuilder<Value, Never> columns: () -> Columns, @TableRowBuilder<Value> rows: () -> Rows) {
        self.init(of: valueType, columns: columns, rows: rows)
    }
    public init(of valueType: Value.Type, selection: Binding<Value.ID?>, columnCustomization: Binding<EncoreSwiftUIMissing::TableColumnCustomization<Value>>, @TableColumnBuilder<Value, Never> columns: () -> Columns, @TableRowBuilder<Value> rows: () -> Rows) {
        self.init(of: valueType, selection: selection, columns: columns, rows: rows)
    }
    public init(of valueType: Value.Type, selection: Binding<Set<Value.ID>>, columnCustomization: Binding<EncoreSwiftUIMissing::TableColumnCustomization<Value>>, @TableColumnBuilder<Value, Never> columns: () -> Columns, @TableRowBuilder<Value> rows: () -> Rows) {
        self.init(of: valueType, selection: selection, columns: columns, rows: rows)
    }
    public init<Sort: SortComparator>(of valueType: Value.Type = Value.self, sortOrder: Binding<[Sort]>, columnCustomization: Binding<EncoreSwiftUIMissing::TableColumnCustomization<Value>>, @TableColumnBuilder<Value, Sort> columns: () -> Columns, @TableRowBuilder<Value> rows: () -> Rows) where Sort.Compared == Value {
        self.init(of: valueType, sortOrder: sortOrder, columns: columns, rows: rows)
    }
    public init<Sort: SortComparator>(of valueType: Value.Type = Value.self, selection: Binding<Value.ID?>, sortOrder: Binding<[Sort]>, columnCustomization: Binding<EncoreSwiftUIMissing::TableColumnCustomization<Value>>, @TableColumnBuilder<Value, Sort> columns: () -> Columns, @TableRowBuilder<Value> rows: () -> Rows) where Sort.Compared == Value {
        self.init(of: valueType, selection: selection, sortOrder: sortOrder, columns: columns, rows: rows)
    }
    public init<Sort: SortComparator>(of valueType: Value.Type = Value.self, selection: Binding<Set<Value.ID>>, sortOrder: Binding<[Sort]>, columnCustomization: Binding<EncoreSwiftUIMissing::TableColumnCustomization<Value>>, @TableColumnBuilder<Value, Sort> columns: () -> Columns, @TableRowBuilder<Value> rows: () -> Rows) where Sort.Compared == Value {
        self.init(of: valueType, selection: selection, sortOrder: sortOrder, columns: columns, rows: rows)
    }
    public init<Data: RandomAccessCollection>(_ data: Data, columnCustomization: Binding<EncoreSwiftUIMissing::TableColumnCustomization<Value>>, @TableColumnBuilder<Value, Never> columns: () -> Columns) where Rows == TableForEachContent<Data>, Data.Element == Value {
        self.init(data, columns: columns)
    }
    public init<Data: RandomAccessCollection>(_ data: Data, selection: Binding<Value.ID?>, columnCustomization: Binding<EncoreSwiftUIMissing::TableColumnCustomization<Value>>, @TableColumnBuilder<Value, Never> columns: () -> Columns) where Rows == TableForEachContent<Data>, Data.Element == Value {
        self.init(data, selection: selection, columns: columns)
    }
    public init<Data: RandomAccessCollection>(_ data: Data, selection: Binding<Set<Value.ID>>, columnCustomization: Binding<EncoreSwiftUIMissing::TableColumnCustomization<Value>>, @TableColumnBuilder<Value, Never> columns: () -> Columns) where Rows == TableForEachContent<Data>, Data.Element == Value {
        self.init(data, selection: selection, columns: columns)
    }
    public init<Data: RandomAccessCollection, Sort: SortComparator>(_ data: Data, sortOrder: Binding<[Sort]>, columnCustomization: Binding<EncoreSwiftUIMissing::TableColumnCustomization<Value>>, @TableColumnBuilder<Value, Sort> columns: () -> Columns) where Rows == TableForEachContent<Data>, Data.Element == Value, Data.Element == Sort.Compared {
        self.init(data, sortOrder: sortOrder, columns: columns)
    }
    public init<Data: RandomAccessCollection, Sort: SortComparator>(_ data: Data, selection: Binding<Value.ID?>, sortOrder: Binding<[Sort]>, columnCustomization: Binding<EncoreSwiftUIMissing::TableColumnCustomization<Value>>, @TableColumnBuilder<Value, Sort> columns: () -> Columns) where Rows == TableForEachContent<Data>, Data.Element == Value, Data.Element == Sort.Compared {
        self.init(data, selection: selection, sortOrder: sortOrder, columns: columns)
    }
    public init<Data: RandomAccessCollection, Sort: SortComparator>(_ data: Data, selection: Binding<Set<Value.ID>>, sortOrder: Binding<[Sort]>, columnCustomization: Binding<EncoreSwiftUIMissing::TableColumnCustomization<Value>>, @TableColumnBuilder<Value, Sort> columns: () -> Columns) where Rows == TableForEachContent<Data>, Data.Element == Value, Data.Element == Sort.Compared {
        self.init(data, selection: selection, sortOrder: sortOrder, columns: columns)
    }
}
@available(iOS 17.0, *)
extension TableRowContent {
    @MainActor @preconcurrency public func selectionDisabled(_ isDisabled: Bool = true) -> some TableRowContent<Self.TableRowValue> { self }
}

// MARK: - Arrangements kept in the app's preferences

// AppStorage of iOS 16 takes raw values only. Each type here has a twin with the same contents that is one: the storage is made for
// the twin and handed out as the type's own, so that the type itself does not become a raw value, which would change how it is coded.
private struct EncoreStoredTabs: RawRepresentable {
    init() {}
    init?(rawValue: String) {}
    var rawValue: String { "" }
}
private struct EncoreStoredColumns: RawRepresentable {
    var hidden: [String: Bool]
    init(hidden: [String: Bool]) { self.hidden = hidden }
    init?(rawValue: String) { hidden = (try? JSONSerialization.jsonObject(with: Data(rawValue.utf8))) as? [String: Bool] ?? [:] }
    var rawValue: String { (try? String(decoding: JSONSerialization.data(withJSONObject: hidden), as: UTF8.self)) ?? "{}" }
}
private struct EncoreStoredLabels: RawRepresentable {
    var kind: UInt8
    init(kind: UInt8) { self.kind = kind }
    init?(rawValue: Int) { kind = UInt8(clamping: rawValue) }
    var rawValue: Int { Int(kind) }
}
private func same<A, B>(_ value: A, as type: B.Type) -> B {
    precondition(MemoryLayout<A>.size == MemoryLayout<B>.size)
    return withUnsafePointer(to: value) { UnsafeRawPointer($0).assumingMemoryBound(to: B.self).pointee }
}
@available(iOS 17.0, *)
extension AppStorage {
    @_disfavoredOverload public init(wrappedValue: Value = EncoreSwiftUIMissing::TabViewCustomization(), _ key: String, store: UserDefaults? = nil) where Value == EncoreSwiftUIMissing::TabViewCustomization {
        self = same(AppStorage<EncoreStoredTabs>(wrappedValue: EncoreStoredTabs(), key, store: store), as: Self.self)
    }
    @_disfavoredOverload public init<RowValue: Identifiable>(wrappedValue: Value = EncoreSwiftUIMissing::TableColumnCustomization<RowValue>(), _ key: String, store: UserDefaults? = nil) where Value == EncoreSwiftUIMissing::TableColumnCustomization<RowValue> {
        self = same(AppStorage<EncoreStoredColumns>(wrappedValue: EncoreStoredColumns(hidden: wrappedValue.hidden), key, store: store), as: Self.self)
    }
    @_disfavoredOverload public init(wrappedValue: Value = EncoreSwiftUIMissing::ToolbarLabelStyle.automatic, _ key: String, store: UserDefaults? = nil) where Value == EncoreSwiftUIMissing::ToolbarLabelStyle {
        self = same(AppStorage<EncoreStoredLabels>(wrappedValue: EncoreStoredLabels(kind: wrappedValue.kind), key, store: store), as: Self.self)
    }
}
@available(iOS 17.0, *)
extension SceneStorage {
    @_disfavoredOverload public init(wrappedValue: Value = EncoreSwiftUIMissing::TabViewCustomization(), _ key: String, store: UserDefaults? = nil) where Value == EncoreSwiftUIMissing::TabViewCustomization {
        self = same(SceneStorage<EncoreStoredTabs>(wrappedValue: EncoreStoredTabs(), key), as: Self.self)
    }
    @_disfavoredOverload public init<RowValue: Identifiable>(wrappedValue: Value = EncoreSwiftUIMissing::TableColumnCustomization<RowValue>(), _ key: String) where Value == EncoreSwiftUIMissing::TableColumnCustomization<RowValue> {
        self = same(SceneStorage<EncoreStoredColumns>(wrappedValue: EncoreStoredColumns(hidden: wrappedValue.hidden), key), as: Self.self)
    }
}

// MARK: - Observable objects of the focused view, for menus

private struct EncoreFocusedModel<Model>: FocusedValueKey { typealias Value = Model }
private struct EncoreModelType<Model>: Hashable {}
extension FocusedValues {
    fileprivate subscript<Model>(encoreModel type: EncoreModelType<Model>) -> Model? {
        get { self[EncoreFocusedModel<Model>.self] }
        set { self[EncoreFocusedModel<Model>.self] = newValue }
    }
}
// SwiftUI's own focusedValue and focusedSceneValue for an object compile into the app and ask for this key there.
@available(iOS 17.0, *)
extension Observable {
    public static var focusedValueKey: WritableKeyPath<FocusedValues, Self?> { \FocusedValues.[encoreModel: EncoreModelType<Self>()] }
}
@available(iOS 17.0, *)
extension FocusedValue {
    public init(_ objectType: Value.Type) where Value: AnyObject, Value: Observable { self.init(\FocusedValues.[encoreModel: EncoreModelType<Value>()]) }
}
@available(iOS 17.0, *)
extension View {
    nonisolated public func focusedValue<T: AnyObject & Observable>(_ object: T?) -> some View { focusedValue(\FocusedValues.[encoreModel: EncoreModelType<T>()], object) }
    nonisolated public func focusedSceneValue<T: AnyObject & Observable>(_ object: T?) -> some View { focusedSceneValue(\FocusedValues.[encoreModel: EncoreModelType<T>()], object) }
}

// MARK: - Animations asked for their values

@available(iOS 17.0, *)
private struct EncoreBaseAnimation: CustomAnimation {
    let animation: Animation
    static func == (a: Self, b: Self) -> Bool { a.animation == b.animation }
    func hash(into hasher: inout Hasher) { hasher.combine(String(describing: animation)) }
    func animate<V: VectorArithmetic>(value: V, time: TimeInterval, context: inout AnimationContext<V>) -> V? { curve(value, time) }
}
/// iOS 16 keeps an animation's curve to itself. An app that builds its own on another one gets the default spring's instead.
@available(iOS 17.0, *)
private func curve<V: VectorArithmetic>(_ value: V, _ time: TimeInterval) -> V? {
    guard time < 0.9 else { return nil }
    let rate = 2 * Double.pi / 0.5
    return value.scaled(by: 1 - exp(-rate * time) * (1 + rate * time))
}
@available(iOS 17.0, *)
extension Animation {
    public var base: any CustomAnimation { EncoreBaseAnimation(animation: self) }
    public func animate<V: VectorArithmetic>(value: V, time: TimeInterval, context: inout AnimationContext<V>) -> V? { curve(value, time) }
    public func velocity<V: VectorArithmetic>(value: V, time: TimeInterval, context: AnimationContext<V>) -> V? { nil }
    public func shouldMerge<V: VectorArithmetic>(previous: Animation, value: V, time: TimeInterval, context: inout AnimationContext<V>) -> Bool { false }
    public func logicallyComplete(after duration: TimeInterval) -> Animation { self }
}
@available(iOS 17.0, *)
extension Transaction {
    public var tracksVelocity: Bool { get { false } set {} }
}
@available(iOS 17.0, *)
extension Spring {
    public func force<V: VectorArithmetic>(target: V, position: V, velocity: V) -> V {
        (target - position).scaled(by: stiffness) - velocity.scaled(by: damping)
    }
    public func force<V: Animatable>(fromValue: V, toValue: V, position: V, velocity: V) -> V {
        var result = position
        result.animatableData = force(target: toValue.animatableData, position: position.animatableData, velocity: velocity.animatableData)
        return result
    }
    public func settlingDuration<V: Animatable>(fromValue: V, toValue: V, initialVelocity: V, epsilon: Double) -> TimeInterval {
        settlingDuration(target: toValue.animatableData - fromValue.animatableData, initialVelocity: initialVelocity.animatableData, epsilon: epsilon)
    }
}

// MARK: - Settings with nothing to act on

/// Whether materials look as in the window in front. An iPhone's always do.
@available(iOS 17.0, *)
public struct MaterialActiveAppearance: Equatable, Sendable {
    let kind: UInt8
    public static let automatic = Self(kind: 0), active = Self(kind: 1), inactive = Self(kind: 2), matchWindow = Self(kind: 3)
}
private struct EncoreAppearanceKey: EnvironmentKey { static var defaultValue: UInt8 { 0 } }
@available(iOS 17.0, *)
extension EnvironmentValues {
    public var materialActiveAppearance: EncoreSwiftUIMissing::MaterialActiveAppearance {
        get { EncoreSwiftUIMissing::MaterialActiveAppearance(kind: self[EncoreAppearanceKey.self]) }
        set { self[EncoreAppearanceKey.self] = newValue.kind }
    }
    public var accessibilityDimFlashingLights: Bool { false }
}
@available(iOS 17.0, *)
extension View { nonisolated public func materialActiveAppearance(_ appearance: EncoreSwiftUIMissing::MaterialActiveAppearance) -> some View { self } }
@available(iOS 17.0, *)
extension Material { public func materialActiveAppearance(_ appearance: EncoreSwiftUIMissing::MaterialActiveAppearance) -> Material { self } }
@available(iOS 17.0, *)
extension ShapeStyle { public func materialActiveAppearance(_ appearance: EncoreSwiftUIMissing::MaterialActiveAppearance) -> some ShapeStyle { self } }

@available(iOS 17.0, *)
public struct WindowBackgroundShapeStyle: ShapeStyle {
    public init() {}
    public func _apply(to shape: inout _ShapeStyle_Shape) { AnyShapeStyle(Color(uiColor: .systemBackground))._apply(to: &shape) }
    public static func _apply(to type: inout _ShapeStyle_ShapeType) { AnyShapeStyle._apply(to: &type) }
}
@available(iOS 17.0, *)
public struct InspectorCommands: Commands {
    public init() {}
    public var body: some Commands { EmptyCommands() }
}
@available(iOS 17.0, *)
extension Scene {
    nonisolated public func transformEnvironment<V>(_ keyPath: WritableKeyPath<EnvironmentValues, V>, transform: @escaping (inout V) -> Void) -> some Scene { self }
    nonisolated public func windowToolbarLabelStyle(_ toolbarLabelStyle: Binding<EncoreSwiftUIMissing::ToolbarLabelStyle>) -> some Scene { self }
    nonisolated public func windowToolbarLabelStyle(fixed: EncoreSwiftUIMissing::ToolbarLabelStyle) -> some Scene { self }
}

/// Which of a text's alternatives to show: iOS 16 has the first only.
@available(iOS 17.0, *)
public protocol TextVariantPreference {}
@available(iOS 17.0, *)
public struct FixedTextVariant: EncoreSwiftUIMissing::TextVariantPreference, Sendable { public init() {} }
@available(iOS 17.0, *)
public struct SizeDependentTextVariant: EncoreSwiftUIMissing::TextVariantPreference, Sendable { public init() {} }
@available(iOS 17.0, *)
extension EncoreSwiftUIMissing::TextVariantPreference where Self == EncoreSwiftUIMissing::FixedTextVariant { public static var fixed: EncoreSwiftUIMissing::FixedTextVariant { .init() } }
@available(iOS 17.0, *)
extension EncoreSwiftUIMissing::TextVariantPreference where Self == EncoreSwiftUIMissing::SizeDependentTextVariant { public static var sizeDependent: EncoreSwiftUIMissing::SizeDependentTextVariant { .init() } }
@available(iOS 17.0, *)
extension Text { nonisolated public func textVariant<V: EncoreSwiftUIMissing::TextVariantPreference>(_ preference: V) -> some View { self } }

@available(iOS 17.0, *)
extension EncoreSwiftUIMissing::ShaderLibrary {
    /// A Metal library the app has in memory. Libraries are read from files here, so it is written to one, named by its content.
    public init(data: Data) {
        var sum: UInt64 = 14_695_981_039_346_656_037
        for byte in data { sum = (sum ^ UInt64(byte)) &* 1_099_511_628_211 }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("encore-\(String(sum, radix: 16)).metallib")
        if !FileManager.default.fileExists(atPath: file.path) { try? data.write(to: file, options: .atomic) }
        self.init(url: file)
    }
}

// MARK: - Shapes put together

// Apps have the functions compiled in; these are the shapes they make. Path's own operations are in Paths.swift.
private func combined<A: Shape, B: Shape>(_ a: A, _ b: B, _ rect: CGRect, _ eoFill: Bool, _ operation: (CGPath) -> (CGPath, CGPathFillRule) -> CGPath) -> Path {
    Path(operation(a.path(in: rect).cgPath)(b.path(in: rect).cgPath, eoFill ? .evenOdd : .winding))
}
@available(iOS 17.0, *)
@frozen public struct _ShapeUnion<T: Shape, U: Shape>: Shape {
    var lhs: T, rhs: U, eoFill: Bool
    nonisolated public func path(in rect: CGRect) -> Path { combined(lhs, rhs, rect, eoFill, CGPath.union(_:using:)) }
    nonisolated public func sizeThatFits(_ proposal: ProposedViewSize) -> CGSize { lhs.sizeThatFits(proposal) }
    nonisolated public var animatableData: AnimatablePair<T.AnimatableData, U.AnimatableData> {
        get { AnimatablePair(lhs.animatableData, rhs.animatableData) }
        set { (lhs.animatableData, rhs.animatableData) = (newValue.first, newValue.second) }
    }
}
@available(iOS 17.0, *)
@frozen public struct _ShapeIntersection<T: Shape, U: Shape>: Shape {
    var lhs: T, rhs: U, eoFill: Bool
    nonisolated public func path(in rect: CGRect) -> Path { combined(lhs, rhs, rect, eoFill, CGPath.intersection(_:using:)) }
    nonisolated public func sizeThatFits(_ proposal: ProposedViewSize) -> CGSize { lhs.sizeThatFits(proposal) }
    nonisolated public var animatableData: AnimatablePair<T.AnimatableData, U.AnimatableData> {
        get { AnimatablePair(lhs.animatableData, rhs.animatableData) }
        set { (lhs.animatableData, rhs.animatableData) = (newValue.first, newValue.second) }
    }
}
@available(iOS 17.0, *)
@frozen public struct _ShapeSymmetricDifference<T: Shape, U: Shape>: Shape {
    var lhs: T, rhs: U, eoFill: Bool
    nonisolated public func path(in rect: CGRect) -> Path { combined(lhs, rhs, rect, eoFill, CGPath.symmetricDifference(_:using:)) }
    nonisolated public func sizeThatFits(_ proposal: ProposedViewSize) -> CGSize { lhs.sizeThatFits(proposal) }
    nonisolated public var animatableData: AnimatablePair<T.AnimatableData, U.AnimatableData> {
        get { AnimatablePair(lhs.animatableData, rhs.animatableData) }
        set { (lhs.animatableData, rhs.animatableData) = (newValue.first, newValue.second) }
    }
}
@available(iOS 17.0, *)
@frozen public struct _ShapeLineIntersection<T: Shape, U: Shape>: Shape {
    var lhs: T, rhs: U, eoFill: Bool
    nonisolated public func path(in rect: CGRect) -> Path { combined(lhs, rhs, rect, eoFill, CGPath.lineIntersection(_:using:)) }
    nonisolated public func sizeThatFits(_ proposal: ProposedViewSize) -> CGSize { lhs.sizeThatFits(proposal) }
    nonisolated public var animatableData: AnimatablePair<T.AnimatableData, U.AnimatableData> {
        get { AnimatablePair(lhs.animatableData, rhs.animatableData) }
        set { (lhs.animatableData, rhs.animatableData) = (newValue.first, newValue.second) }
    }
}
@available(iOS 17.0, *)
@frozen public struct _ShapeLineSubtraction<T: Shape, U: Shape>: Shape {
    var lhs: T, rhs: U, eoFill: Bool
    nonisolated public func path(in rect: CGRect) -> Path { combined(lhs, rhs, rect, eoFill, CGPath.lineSubtracting(_:using:)) }
    nonisolated public func sizeThatFits(_ proposal: ProposedViewSize) -> CGSize { lhs.sizeThatFits(proposal) }
    nonisolated public var animatableData: AnimatablePair<T.AnimatableData, U.AnimatableData> {
        get { AnimatablePair(lhs.animatableData, rhs.animatableData) }
        set { (lhs.animatableData, rhs.animatableData) = (newValue.first, newValue.second) }
    }
}

// MARK: - Text

@available(iOS 17.0, *)
extension LocalizedStringKey.StringInterpolation {
    /// What the color is called: "dark blue". UIKit has the names.
    public mutating func appendInterpolation(accessibilityName color: Color) { appendInterpolation(UIColor(color).accessibilityName) }
}
@available(iOS 17.0, *)
extension Text {
    public init<F: FormatStyle>(_ input: F.FormatInput, format: F) where F.FormatInput: Equatable, F.FormatOutput == AttributedString { self.init(format.format(input)) }
}
@available(iOS 17.0, *)
@frozen public struct _ConditionalTraitWritingModifier<Trait: _ViewTraitKey>: ViewModifier {
    public var value: Trait.Value
    public var isEnabled: Bool
    @ViewBuilder public func body(content: Content) -> some View { if isEnabled { content._trait(Trait.self, value) } else { content } }
}
