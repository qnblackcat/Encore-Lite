import SwiftUI

// The old Section metadata is three fields wide. Calling the new constructor
// against that metadata would write the binding beyond the result buffer.
private typealias Expanded = Section<EmptyView, Text, EmptyView>

@inline(never)
private func storedSize<T>(_ type: T.Type) -> Int { MemoryLayout<T>.size }

@main struct SectionClient {
    @MainActor static func main() {
        let fields = (EmptyView(), Text(verbatim: "Sample"), EmptyView(), Optional(Binding.constant(true)))
        let width = MemoryLayout.size(ofValue: fields)
        let size = storedSize(Expanded.self)
        guard size == width else {
            print("Mismatched Section storage", size, "expected", width)
            exit(2)
        }
        for index in 0..<128 {
            let value = Section(isExpanded: .constant(index.isMultiple(of: 2))) {
                Text(verbatim: String(index))
            } header: {
                EmptyView()
            }
            withExtendedLifetime(AnyView(value)) {}
        }
        // The other initializers have to write the same four fields, with nothing for the binding.
        func check<P, C, F>(_ name: String, _ make: () -> Section<P, C, F>) {
            for _ in 0..<32 {
                let value = make()
                guard storedSize(Section<P, C, F>.self) == MemoryLayout<(P, C, F, Binding<Bool>?)>.size,
                      unsafeBitCast(value, to: (P, C, F, Binding<Bool>?).self).3 == nil else { print("Wrong fields from", name); exit(3) }
                withExtendedLifetime(value) {}
            }
        }
        let text = Text(verbatim: "Sample")
        check("header, footer") { Section(header: text, footer: text) { text } }
        check("footer") { Section(footer: text) { text } }
        check("header") { Section(header: text) { text } }
        check("content") { Section { text } }
        check("key") { Section("Sample") { text } }
        check("title") { Section(String(describing: size)) { text } }
        print("Section passed 128 alternating expansion and View erasure cycles with", size, "bytes")
    }
}
