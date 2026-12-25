// ShazamKit's SHManagedSession (iOS 17). It records and recognizes by itself, which iOS 16 has no counterpart for. Shazam makes
// one to share what was heard before the button was pressed, asks whether it is busy, and recognizes the song on its own: a
// session that is always idle serves it. It ended there as soon as a song was to be recognized, and when that was cancelled.
public final class SHManagedSession: @unchecked Sendable {
    @frozen public enum State: Sendable, Hashable {
        case idle, prerecording, matching
    }
    @MainActor public var state: State { .idle }
    public init() {}
    public func prepare() async {}
    public func cancel() {}
}
