import Foundation

// LockedCameraCapture's manager, for camera apps: the framework is new in iOS 18, and those apps ask it at launch what was taken from
// the Lock Screen, without checking that it is there (Blackmagic Camera). Here nothing ever was. Compiled as a module of the
// framework's name, so that the names are those apps look for. The extension on the Lock Screen itself has no place on this iOS.
public final class LockedCameraCaptureManager: Sendable {
    public enum SessionContentUpdate: Sendable {
        case initial(urls: [URL])
        case added(url: URL)
        case removed(url: URL)
    }

    public static let shared = LockedCameraCaptureManager()
    init() {}

    public var sessionContentURLs: [URL] { [] }
    // Like Apple's: first what there is, then it waits for changes.
    public var sessionContentUpdates: some AsyncSequence { AsyncStream<SessionContentUpdate> { $0.yield(.initial(urls: [])) } }
    public func invalidateSessionContent(at url: URL) async throws {}
    public func beginDelayingAppearance() {}
    public func endDelayingAppearance() {}
}
