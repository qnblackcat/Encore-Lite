import CoreGraphics
import Foundation

// DockKit, for camera apps: motorized stands that follow a person. The framework is new in iOS 17, and an app for iOS 18 waits for such
// a stand at launch without checking that the framework is there (Blackmagic Camera). Here none is ever connected. Compiled as a module
// of the framework's name, so that the names are those apps look for; only what a waiting app needs is here.
public enum DockKitError: Error {
    case notSupported, notConnected, notSupportedByDevice, invalidParameter, noSubjectFound, frameRateTooLow, cameraTCCMissing, frameRateTooHigh
}

public class DockAccessoryManager: @unchecked Sendable {
    public static let shared = DockAccessoryManager()
    init() {}

    public var isSystemTrackingEnabled: Bool { false }
    public var accessoryStateChanges: DockAccessory.StateChanges { get throws { DockAccessory.StateChanges() } }
    public func setSystemTrackingEnabled(_ isEnabled: Bool) async throws { throw DockKitError.notSupportedByDevice }
}

/// What never comes: next() waits until its task is cancelled.
struct Waiting<Element: Sendable> {
    var stream = AsyncStream<Element> { _ in }.makeAsyncIterator()
}

public final class DockAccessory: @unchecked Sendable, Hashable {
    init() {}
    public static func == (lhs: DockAccessory, rhs: DockAccessory) -> Bool { lhs === rhs }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    public enum State: Sendable, Hashable { case undocked, docked }

    public struct StateChange: Sendable {
        public let accessory: DockAccessory?
        public let state: State
        public let trackingButtonEnabled: Bool
    }

    public struct StateChanges: AsyncSequence {
        public typealias Element = StateChange
        public struct Iterator: AsyncIteratorProtocol {
            var never = Waiting<StateChange>()
            public mutating func next() async -> StateChange? { await never.stream.next() }
        }
        public func makeAsyncIterator() -> Iterator { Iterator() }
    }

    public struct TrackedPerson: Equatable, Sendable {
        public var identifier: UUID
        public var rect: CGRect
        public var saliencyRank: Int?
        public var speakingConfidence: Double?
        public var lookingAtCameraConfidence: Double?
    }

    public struct TrackedObject: Equatable, Sendable {
        public var identifier: UUID
        public var rect: CGRect
        public var saliencyRank: Int?
    }

    public enum TrackedSubjectType: Sendable, Equatable {
        case person(TrackedPerson)
        case object(TrackedObject)
    }

    public struct TrackingState: Sendable {
        public var time: Date
        public var trackedSubjects: [TrackedSubjectType]
    }

    public struct TrackingStates: AsyncSequence {
        public typealias Element = TrackingState
        public struct Iterator: AsyncIteratorProtocol {
            var never = Waiting<TrackingState>()
            public mutating func next() async -> TrackingState? { await never.stream.next() }
        }
        public func makeAsyncIterator() -> Iterator { Iterator() }
    }

    public enum AccessoryEvent: Sendable, Hashable {
        case button(id: Int, pressed: Bool)
        case cameraShutter
        case cameraFlip
        case cameraZoom(factor: Double)
    }

    public struct AccessoryEvents: AsyncSequence {
        public typealias Element = AccessoryEvent
        public struct Iterator: AsyncIteratorProtocol {
            var never = Waiting<AccessoryEvent>()
            public mutating func next() async -> AccessoryEvent? { await never.stream.next() }
        }
        public func makeAsyncIterator() -> Iterator { Iterator() }
    }

    public var trackingStates: TrackingStates { get throws { throw DockKitError.notConnected } }
    public var accessoryEvents: AccessoryEvents { get throws { throw DockKitError.notConnected } }
    public func selectSubject(at unitPoint: CGPoint) async throws { throw DockKitError.notConnected }
    public func setRegionOfInterest(_ region: CGRect) async throws { throw DockKitError.notConnected }
}
