import SwiftUI
import WidgetKit

@_silgen_name("encore_widget_state") private func encoreWidgetState() -> Int32

// iOS 16 has no placement preferences, supplemental families, or
// configuration prompts. Keep the existing widget and family choices.
public struct WidgetLocation: Sendable, Hashable {
    private let id: Int
    public static var iPhoneWidgetsOnMac: WidgetLocation { Self(id: 1) }
    public static var carPlay: WidgetLocation { Self(id: 2) }
    public static var homeScreen: WidgetLocation { Self(id: 0) }
    public static var lockScreen: WidgetLocation { Self(id: 3) }
    public static var standBy: WidgetLocation { Self(id: 4) }
    public static var watchFace: WidgetLocation { Self(id: 5) }
    public static var smartStack: WidgetLocation { Self(id: 6) }
}

public enum ActivityFamily: Equatable { case small, medium }

extension WidgetConfiguration {
    public func promptsForUserConfiguration() -> some WidgetConfiguration { self }
    public func disfavoredLocations(_ locations: [WidgetLocation], for families: [WidgetFamily]) -> some WidgetConfiguration { self }
    public func supplementalActivityFamilies(_ families: [ActivityFamily]) -> some WidgetConfiguration { self }
}

extension EnvironmentValues {
    // SDK clients inline the property getter and look up this key directly.
    // iOS 16 always renders the widget's background in the widget view.
    public struct ShowsWidgetBackgroundKey: EnvironmentKey {
        public static var defaultValue: Bool { true }
    }

    // The margins iOS 17 adds in a home screen widget, which clients that opted out read to pad themselves.
    public var widgetContentMargins: EdgeInsets {
        // Raw values 0-3 are the four system (home screen) families; the Lock Screen ones follow.
        guard encoreWidgetState() != 0, widgetFamily.rawValue <= 3 else { return EdgeInsets() }
        return EdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 16)
    }
    // The small supplemental Live Activity layout is watch-only.
    public var activityFamily: ActivityFamily { .medium }
}
