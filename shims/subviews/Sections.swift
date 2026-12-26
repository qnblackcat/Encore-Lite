import SwiftUI

// iOS 18's iteration over the subviews and sections of a view. iOS 16 hands out resolved subviews only inside a variadic view
// (GroupElementsOfContent in SubviewCollections.swift). ForEach(subviews:) needs them earlier, so there the view's structure is taken
// apart. Keep the view until after section grouping, as AnyView hides its header and footer.

private typealias Part = (view: any View, values: ContainerValues)

private protocol EncoreExpandable { @MainActor func encoreParts(_ values: ContainerValues) -> [Part] }
private protocol EncoreValueWriter { func encoreWrite(_ values: inout ContainerValues) }

@MainActor private func parts(_ view: Any, _ values: ContainerValues) -> [Part] {
    if let group = view as? any EncoreExpandable { return group.encoreParts(values) }
    if view is EmptyView { return [] }
    guard let view = view as? any View else { return [] }
    return [(view, values)]
}
extension TupleView: EncoreExpandable {
    @MainActor fileprivate func encoreParts(_ values: ContainerValues) -> [Part] {
        let children = Mirror(reflecting: value)
        if children.displayStyle == .tuple { return children.children.flatMap { parts($0.value, values) } }
        return parts(value, values)
    }
}
extension ForEach: EncoreExpandable where Content: View {
    @MainActor fileprivate func encoreParts(_ values: ContainerValues) -> [Part] {
        data.flatMap { element in parts(content(element), values) }
    }
}
extension Group: EncoreExpandable where Content: View {
    @MainActor fileprivate func encoreParts(_ values: ContainerValues) -> [Part] {
        guard let content = Mirror(reflecting: self).children.first?.value else { return [] }
        return parts(content, values)
    }
}
extension Optional: EncoreExpandable where Wrapped: View {
    @MainActor fileprivate func encoreParts(_ values: ContainerValues) -> [Part] {
        guard let self else { return [] }
        return parts(self, values)
    }
}
extension _ConditionalContent: EncoreExpandable where TrueContent: View, FalseContent: View {
    @MainActor fileprivate func encoreParts(_ values: ContainerValues) -> [Part] {
        for storage in Mirror(reflecting: self).children {
            for branch in Mirror(reflecting: storage.value).children { return parts(branch.value, values) }
        }
        return []
    }
}
extension _ContainerValueWritingModifier: EncoreValueWriter {
    fileprivate func encoreWrite(_ values: inout ContainerValues) { values[keyPath: keyPath] = value }
}
extension ModifiedContent: EncoreExpandable where Content: View, Modifier: ViewModifier {
    @MainActor fileprivate func encoreParts(_ values: ContainerValues) -> [Part] {
        guard let writer = modifier as? any EncoreValueWriter else { return [(self, values)] }
        var values = values
        writer.encoreWrite(&values)
        return parts(content, values)
    }
}

@MainActor private func subviews(of view: some View) -> [Subview] {
    // A section's content has already been resolved. Wrapping it in a
    // single AnyView loses both the individual row IDs and their values.
    if let rows = view as? SubviewsCollection { return Array(rows) }
    if let rows = view as? SubviewsCollectionSlice { return Array(rows) }
    if let row = view as? Subview { return [row] }
    return subviews(parts(view, ContainerValues()))
}

@MainActor private func subviews(_ parts: [Part]) -> [Subview] {
    parts.enumerated().map { index, part in
        let view = part.view
        return Subview(index: index, content: AnyView(view), values: part.values)
    }
}

public struct ForEachSubviewCollection<Content: View>: RandomAccessCollection {
    let elements: [Subview]
    public var startIndex: Int { 0 }
    public var endIndex: Int { elements.count }
    public subscript(index: Int) -> Subview { elements[index] }
}

public struct SectionConfiguration: Identifiable {
    public struct ID: Hashable { let index: Int }
    public let id: ID
    public let header: SubviewsCollection
    public let content: SubviewsCollection
    public let footer: SubviewsCollection
    public let containerValues: ContainerValues
}

// Read the compatibility type directly. For the opaque system type, only
// split known fields. Preserve the whole view if the layout is unfamiliar.
private typealias Fields = (header: any View, rows: any View, footer: any View)
private protocol SectionSource {
    @MainActor var sectionFields: Fields? { get }
}

func isSectionResult(_ type: Any.Type) -> Bool { type is any SectionSource.Type }

extension Section: SectionSource where Parent: View, Content: View, Footer: View {
    fileprivate var sectionFields: Fields? {
        (header, isExpanded?.wrappedValue == false ? EmptyView() as any View : content, footer)
    }
}
extension SwiftUI.Section: SectionSource where Parent: View, Content: View, Footer: View {
    fileprivate var sectionFields: Fields? {
        let mirror = Mirror(reflecting: self)
        guard let header = mirror.descendant("header") as? Parent,
              let content = mirror.descendant("content") as? Content,
              let footer = mirror.descendant("footer") as? Footer else { return nil }
        return (header, content, footer)
    }
}

@MainActor private func sections(_ elements: [Part]) -> [SectionConfiguration] {
    var result: [SectionConfiguration] = []
    var loose: [Part] = []
    func append(_ rows: [Part], header: [Part] = [], footer: [Part] = [], values: ContainerValues = ContainerValues()) {
        guard !rows.isEmpty || !header.isEmpty || !footer.isEmpty else { return }
        result.append(SectionConfiguration(id: .init(index: result.count), header: SubviewsCollection(subviews(header)),
                                           content: SubviewsCollection(subviews(rows)), footer: SubviewsCollection(subviews(footer)),
                                           containerValues: values))
    }
    for part in elements {
        guard let fields = (part.view as? any SectionSource)?.sectionFields else {
            loose.append(part)
            continue
        }
        append(loose)
        loose.removeAll(keepingCapacity: true)
        append(parts(fields.rows, ContainerValues()), header: parts(fields.header, ContainerValues()),
               footer: parts(fields.footer, ContainerValues()), values: part.values)
    }
    append(loose)
    return result
}

public struct SectionCollection: RandomAccessCollection {
    let elements: [SectionConfiguration]
    public var startIndex: Int { 0 }
    public var endIndex: Int { elements.count }
    public subscript(index: Int) -> SectionConfiguration { elements[index] }
}

public struct ForEachSectionCollection<Content: View>: RandomAccessCollection {
    let elements: [SectionConfiguration]
    public var startIndex: Int { 0 }
    public var endIndex: Int { elements.count }
    public subscript(index: Int) -> SectionConfiguration { elements[index] }
}

public struct GroupSectionsOfContent<Sections: View, Content: View>: View {
    let base: Sections
    let transform: (SectionCollection) -> Content
    public var body: some View {
        let elements = parts(base, ContainerValues())
        if elements.contains(where: { $0.view is any SectionSource }) {
            transform(SectionCollection(elements: sections(elements)))
        } else {
            // Keep SwiftUI's resolved children for custom containers.
            GroupElementsOfContent(base: base) { children in
                let group = SectionConfiguration(id: .init(index: 0), header: SubviewsCollection([]), content: children,
                                                 footer: SubviewsCollection([]), containerValues: ContainerValues())
                return transform(SectionCollection(elements: children.isEmpty ? [] : [group]))
            }
        }
    }
}

extension Group {
    public init<Base: View, Result: View>(sections view: Base, transform: @escaping (SectionCollection) -> Result)
        where Content == GroupSectionsOfContent<Base, Result> {
        self.init { GroupSectionsOfContent(base: view, transform: transform) }
    }
}
extension ForEach {
    public init<V: View>(subviews view: V, content: @escaping (Subview) -> Content)
        where Data == ForEachSubviewCollection<Content>, ID == Subview.ID, Content: View {
        self.init(ForEachSubviewCollection<Content>(elements: MainActor.assumeIsolated { subviews(of: view) }), id: \.id, content: content)
    }
    public init<V: View>(sections view: V, content: @escaping (SectionConfiguration) -> Content)
        where Data == ForEachSectionCollection<Content>, ID == SectionConfiguration.ID, Content: View {
        self = MainActor.assumeIsolated {
            let all: [SectionConfiguration]
            if let form = view as? FormStyleConfiguration.Content {
                // Form style content is opaque until SwiftUI resolves its list.
                // Keep the proxy alongside the single provisional section.
                let rows = SubviewsCollection(form: form)
                all = [SectionConfiguration(id: .init(index: 0), header: SubviewsCollection([]), content: rows,
                                            footer: SubviewsCollection([]), containerValues: ContainerValues())]
            } else {
                all = sections(parts(view, ContainerValues()))
            }
            return Self(ForEachSectionCollection<Content>(elements: all), id: \.id, content: content)
        }
    }
}
