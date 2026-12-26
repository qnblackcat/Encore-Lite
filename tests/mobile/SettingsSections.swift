// Build once with the system SDK and once with EncoreViews. ImageRenderer
// resolves the native section collection in a real SwiftUI update.
import SwiftUI

private struct RowKey: ContainerValueKey { static let defaultValue = 0 }
private extension ContainerValues {
    var rowNumber: Int {
        get { self[RowKey.self] }
        set { self[RowKey.self] = newValue }
    }
}

// Each source section fits the style's two-row limit. A flattened form
// exceeds it and loses all of its rows.
private struct SettingsFormStyle: FormStyle {
    @ViewBuilder private func visibleRows(_ rows: SubviewsCollection) -> some View {
        if rows.count <= 2 { ForEach(rows) { $0 } }
    }

    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: 0) {
            ForEach(sections: configuration.content) { section in
                #if ENCORE_MOBILE
                Group(encoreSubviews: section.content) { rows in
                    Section { visibleRows(rows) }
                }
                #else
                Group(subviews: section.content) { rows in
                    SwiftUI.Section { visibleRows(rows) }
                }
                #endif
            }
        }
    }
}

@main struct SettingsSections {
    @MainActor static func checkFormStyle() {
        let form = Form {
            SwiftUI.Section {
                Color.red.frame(height: 13)
                Color.blue.frame(height: 17)
            }
            SwiftUI.Section { Color.green.frame(height: 19) }
        }.formStyle(SettingsFormStyle()).frame(width: 40)
        let image = ImageRenderer(content: form).cgImage
        guard image?.height == 49 else { print("Missing form rows", image?.height ?? 0); exit(1) }
        print("Settings form passed")
    }

    // A settings container may filter rows using their container values.
    // A second traversal must see the original rows, not one unmarked view.
    @MainActor static func checkNestedRows(grouped: Bool) {
        #if ENCORE_MOBILE
        let base = SwiftUI.Section {
            Color.red.frame(height: 13).modifier(_ContainerValueWritingModifier(keyPath: \.rowNumber, value: 1))
            Color.blue.frame(height: 17).modifier(_ContainerValueWritingModifier(keyPath: \.rowNumber, value: 2))
        }.modifier(_ContainerValueWritingModifier(keyPath: \.rowNumber, value: 7))
        #else
        let base = SwiftUI.Section {
            Color.red.frame(height: 13).containerValue(\.rowNumber, 1)
            Color.blue.frame(height: 17).containerValue(\.rowNumber, 2)
        }.containerValue(\.rowNumber, 7)
        #endif
        var seen = Set<Int>()
        func visible(_ row: Subview) -> AnyView {
            let number = row.containerValues.rowNumber
            seen.insert(number)
            return number > 0 ? AnyView(row) : AnyView(EmptyView())
        }
        func stack(_ sections: SectionCollection) -> some View {
            VStack(spacing: 0) {
                ForEach(sections) { section in
                    if section.containerValues.rowNumber == 7 {
                        if grouped {
                            #if ENCORE_MOBILE
                            Group(encoreSubviews: section.content) { rows in ForEach(rows, content: visible) }
                            #else
                            Group(subviews: section.content) { rows in ForEach(rows, content: visible) }
                            #endif
                        } else {
                            ForEach(subviews: section.content, content: visible)
                        }
                    }
                }
            }.frame(width: 40)
        }
        #if ENCORE_MOBILE
        let settings = GroupSectionsOfContent(base: base, transform: stack)
        #else
        let settings = Group(sections: base, transform: stack)
        #endif
        let image = ImageRenderer(content: settings).cgImage
        guard image?.height == 30, seen == [1, 2] else {
            print("Missing nested rows", grouped ? "Group" : "ForEach", seen, image?.height ?? 0)
            exit(1)
        }
        print("Nested rows passed", grouped ? "Group" : "ForEach")
    }

    @MainActor static func check<V: View>(_ view: V, _ expected: [[Int]]) {
        var observed = [[Int]]()
        func record(_ sections: SectionCollection) {
            observed = sections.map { [$0.header.count, $0.content.count, $0.footer.count] }
            precondition(Set(sections.map(\.id)).count == sections.count)
        }
        #if ENCORE_MOBILE
        let list = GroupSectionsOfContent(base: view) { sections in
            record(sections)
            return Text("Settings")
        }
        let rows = ForEach<ForEachSectionCollection<Text>, SectionConfiguration.ID, Text>(sections: view) { _ in Text("Settings") }
        let counts = rows.data.map { [$0.header.count, $0.content.count, $0.footer.count] }
        guard counts == expected else { print("ForEach", counts, "expected", expected); exit(1) }
        #else
        let list = Group(sections: view) { sections in
            let _ = record(sections)
            Text("Settings")
        }
        #endif
        _ = ImageRenderer(content: list).cgImage
        guard observed == expected else { print("Group", observed, "expected", expected); exit(1) }
    }

    @MainActor static func main() {
        let account = SwiftUI.Section { Text("Name"); Text("Email") } header: { Text("Account") } footer: { Text("Help") }
        let general = SwiftUI.Section("General") { Text("Language") }
        check(Group { account; general }, [[1, 2, 1], [1, 1, 0]])
        check(Group { Text("Start"); account; Text("A"); Text("B"); general; Text("End") },
              [[0, 1, 0], [1, 2, 1], [0, 2, 0], [1, 1, 0], [0, 1, 0]])
        check(Group { account; SwiftUI.Section { EmptyView() } }, [[1, 2, 1]])
        check(ForEach(0..<3) { _ in general }, Array(repeating: [1, 1, 0], count: 3))
        check(Group { Text("A"); Text("B") }, [[0, 2, 0]])
        check(EmptyView(), [])
        for expanded in [false, true] {
            check(Group {
                if expanded { account } else { general }
                if expanded { general }
            }, expanded ? [[1, 2, 1], [1, 1, 0]] : [[1, 1, 0]])
            let section = Section(isExpanded: .constant(expanded), content: { Text("Row") }, header: { Text("Header") })
            check(section, [[1, expanded ? 1 : 0, 0]])
        }
        // Verify visible content, including the two rows, not only the metadata.
        let colors = SwiftUI.Section {
            Color.red.frame(height: 13)
            Color.blue.frame(height: 17)
        } header: { Color.green.frame(height: 7) } footer: { Color.yellow.frame(height: 9) }
        func stack(_ sections: SectionCollection) -> some View {
            VStack(spacing: 0) {
                ForEach(sections) { section in
                    section.header
                    section.content
                    section.footer
                }
            }.frame(width: 40)
        }
        #if ENCORE_MOBILE
        let settings = GroupSectionsOfContent(base: colors, transform: stack)
        #else
        let settings = Group(sections: colors, transform: stack)
        #endif
        let image = ImageRenderer(content: settings).cgImage
        guard image?.height == 46, image?.width == 40 else { print("Missing settings rows"); exit(1) }
        checkFormStyle()
        checkNestedRows(grouped: false)
        checkNestedRows(grouped: true)
        print("Settings sections passed")
    }
}
