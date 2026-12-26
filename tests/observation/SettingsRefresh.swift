// Run the mobile registrar on the host. Stand in for the graph so a layout
// can read only part of a settings model during a presentation transition.
import Foundation

private var reader: UInt64 = 0
private var refresh: (UInt64) -> Void = { _ in }
@_silgen_name("encoreViewReader") func testReader() -> UInt64 { reader }
@_silgen_name("encoreWindowChange") func testWindowChange() {}
@_silgen_name("encoreRefreshReader") func testRefresh(_ id: UInt64) {
    reader = id
    refresh(id)
    reader = 0
}

// No withObservationTracking scope is active in this fixture.
@_silgen_name("_swift_observation_tls_get") func testTLSGet() -> UnsafeMutableRawPointer? { nil }
@_silgen_name("_swift_observation_tls_set") func testTLSSet(_ value: UnsafeMutableRawPointer?) {}

private final class Settings: Observable {
    let registrar = ObservationRegistrar()
    var ready = false
    var title = ""
    func read<T>(_ key: KeyPath<Settings, T>) {
        registrar.access(self, keyPath: key)
    }
    func rename() { registrar.withMutation(of: self, keyPath: \.title) { title = "Settings" } }
    func load() { registrar.withMutation(of: self, keyPath: \.ready) { ready = true } }
}

@main struct SettingsRefresh {
    static func main() {
        let model = Settings(), other = Settings(), reentrant = Settings()
        for id in 1...5 {
            reader = UInt64(id)
            (id == 5 ? reentrant : model).read(\.ready)
        }
        reader = 6
        model.read(\.ready)
        model.read(\.title)
        reader = 0
        var attempts = [UInt64: Int]()
        refresh = { id in
            attempts[id, default: 0] += 1
            switch (id, attempts[id]) {
            case (1, 1): model.read(\.title) // same registrar, unrelated key
            case (2, 1): other.read(\.ready) // same key, unrelated registrar
            case (3, _): break // unresponsive reader, retries must stop
            case (6, 1): model.read(\.title) // only one of two simultaneous changes
            case (5, 1):
                reentrant.read(\.ready)
                reentrant.load() // new write while delivering the previous one
            default: (id == 5 ? reentrant : model).read(\.ready)
            }
        }
        model.load()
        model.rename()
        reentrant.load()
        reader = 4
        model.read(\.ready) // already up to date before the queue drains
        reader = 0
        RunLoop.main.run(until: Date().addingTimeInterval(1.65))
        guard attempts == [1: 2, 2: 2, 3: 4, 5: 2, 6: 2] else {
            print("Incorrect refresh counts", attempts)
            exit(1)
        }
        print("Settings refresh passed")
    }
}
