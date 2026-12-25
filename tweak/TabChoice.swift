import SwiftUI

// `if … else …` between the tabs of a TabView: iOS 18's _ConditionalContent.init(storage:) for TabContent. EncoreApps16 has the rest of
// it, but not this. Without it an app gets a stand-in that leaves the result unwritten, and takes what is in memory there for its tabs.
// The app also passes that both sides are TabContent, which is not needed here. The content is its storage and nothing else.
@_silgen_name("$s7SwiftUI19_ConditionalContentVA2A03TabD0RzAaDR_0E5ValueQy_AERtzrlE7storageACyxq_GAC7StorageOyxq__G_tcfC")
public func encoreTabChoice<First, Second>(storage: __owned _ConditionalContent<First, Second>.Storage) -> _ConditionalContent<First, Second> {
    unsafeBitCast(storage, to: _ConditionalContent<First, Second>.self)
}
