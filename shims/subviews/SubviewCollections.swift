import SwiftUI

// SwiftUI on iOS 16 has no public subview collection. Represent the elements
// with type-erased views so both rendering and generic metadata are available.
public struct Subview: View, Identifiable {
    public struct ID: Hashable {
        let index: Int
        public static func == (lhs: ID, rhs: ID) -> Bool { lhs.index == rhs.index }
    }
    public let id: ID
    public let containerValues: ContainerValues
    private let content: AnyView

    init(index: Int, content: AnyView, values: ContainerValues) {
        containerValues = values
        id = ID(index: index)
        self.content = content
    }

    // A second Group(subviews:) reads the trait from the rendered row.
    public var body: some View { content._trait(ElementTraits.self, containerValues) }
}

public struct SubviewsCollection: View, RandomAccessCollection {
    public typealias SubSequence = SubviewsCollectionSlice
    private let elements: [Subview]
    fileprivate let form: FormStyleConfiguration.Content?

    init(_ elements: [Subview]) {
        self.elements = elements
        form = nil
    }
    init(form: FormStyleConfiguration.Content) {
        elements = [Subview(index: 0, content: AnyView(form), values: ContainerValues())]
        self.form = form
    }
    init(_ children: _VariadicView.Children) {
        form = nil
        elements = children.enumerated().map { Subview(index: $0.offset, content: AnyView($0.element), values: $0.element[ElementTraits.self]) }
    }

    nonisolated public var startIndex: Int { elements.startIndex }
    nonisolated public var endIndex: Int { elements.endIndex }
    nonisolated public subscript(index: Int) -> Subview { elements[index] }
    nonisolated public subscript(bounds: Range<Int>) -> SubviewsCollectionSlice {
        SubviewsCollectionSlice(elements: elements[bounds])
    }
    public var body: some View { ForEach(elements) { $0 } }
}

// Collection.dropFirst() and prefix() must yield this concrete view type;
// SwiftUI uses its metadata in generic settings rows.
public struct SubviewsCollectionSlice: View, RandomAccessCollection {
    public typealias SubSequence = SubviewsCollectionSlice
    fileprivate let elements: ArraySlice<Subview>
    nonisolated fileprivate init(elements: ArraySlice<Subview>) { self.elements = elements }
    nonisolated public var startIndex: Int { elements.startIndex }
    nonisolated public var endIndex: Int { elements.endIndex }
    nonisolated public subscript(index: Int) -> Subview { elements[index] }
    nonisolated public subscript(bounds: Range<Int>) -> Self { Self(elements: elements[bounds]) }
    public var body: some View { ForEach(elements) { $0 } }
}

private struct ElementsRoot<Result: View>: _VariadicView_MultiViewRoot {
    let transform: (SubviewsCollection) -> Result
    func body(children: _VariadicView.Children) -> some View {
        transform(SubviewsCollection(children))
    }
}

public struct GroupElementsOfContent<Base: View, Result: View>: View {
    let base: Base
    let transform: (SubviewsCollection) -> Result

    public var body: some View {
        // FormStyleConfiguration.Content is a proxy for the entire form.
        // On iOS 16, wrapping its resolved sections in a single Section
        // gives the list an empty data source. Keep the native sections.
        if let form = (base as? SubviewsCollection)?.form, isSectionResult(Result.self) {
            form
        } else {
            _VariadicView.Tree(ElementsRoot(transform: transform)) { base }
        }
    }
}

extension Group {
    @_silgen_name("$s7SwiftUI5GroupV8subviews9transformACyAA0C17ElementsOfContentVyqd__qd_0_GGqd___qd_0_AA18SubviewsCollectionVctcAHRszAA4ViewRd__AaLRd_0_r0_lufC")
    public init<Base: View, Result: View>(
        encoreSubviews base: Base, transform: @escaping (SubviewsCollection) -> Result
    ) where Content == GroupElementsOfContent<Base, Result> {
        self.init { GroupElementsOfContent(base: base, transform: transform) }
    }
}

public protocol ContainerValueKey {
    associatedtype Value
    static var defaultValue: Value { get }
}

public struct ContainerValues {
    private var storage = [ObjectIdentifier: Any]()
    public subscript<Key: ContainerValueKey>(key: Key.Type) -> Key.Value {
        get { storage[ObjectIdentifier(key)] as? Key.Value ?? Key.defaultValue }
        set { storage[ObjectIdentifier(key)] = newValue as Any }
    }
}

private struct ElementTraits: _ViewTraitKey {
    static var defaultValue: ContainerValues { ContainerValues() }
}

@frozen public struct _ContainerValueWritingModifier<Value>: ViewModifier {
    public var keyPath: WritableKeyPath<ContainerValues, Value>
    public var value: Value
    public func body(content: Content) -> some View {
        var traits = ContainerValues()
        traits[keyPath: keyPath] = value
        return content._trait(ElementTraits.self, traits)
    }
}
