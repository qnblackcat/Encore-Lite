# Runtime notes

How the shared libraries make newer apps run on iOS 16, and what was learned doing it. Two of them exist:
`EncoreApps16.dylib` for apps kept on iOS 16's SwiftUI, and `EncoreModern16.dylib` for apps moved to the ported
iOS 27 SwiftUI. See [REWRITE-IOS16.md](REWRITE-IOS16.md) for how an app is pointed at them.

App versions and results are those of one iPhone X on iOS 16.7.16 in December 2026.

## Missing types, selectors and libraries

All of these are global; none refers to an app.

- Missing type inside a mangled name. A weak-NULL indirect type reference now becomes `()` where it is a
  generic argument or tuple element, and the whole name becomes `()` only where it is the generic type
  itself (`shims/runtime/compat.c`).
- Newer SwiftUI types that apps need only to build metadata: `_TagTraitWritingModifier`, `_TaskModifier2`,
  `_TaskValueModifier2` (`shims/subviews/MobileModifiers.swift`), `ContainerBackgroundPlacement.widget` and
  `containerBackground(for:alignment:content:)`, `Image.widgetAccentedRenderingMode`
  (`MobileWidgetBackground.swift`), `DismissWindowAction`, `Scene.environment(_:)`/`Scene.onChange`.
- `Storefront.localeStorage` (`StoreKitTransactions.swift`) and a minimal TipKit configuration surface
  (`shims/mobile/TipKit.swift`).
- Instance methods that newer UIKit adds to existing classes: `shims/mobile/UIKitSelectors.m` installs a
  neutral stand-in for each one iOS 16 lacks. The table `UIKitSelectorTable.inc` is generated from the SDK
  headers by `scripts/gen_uikit_selectors.py`.
- The rewriter loads any system framework missing from the iOS 16 shared cache (for example TipKit) weakly
  instead of aborting dyld (`scripts/rewrite_app.py`; the cache image list is
  `build/sdk131/ios16_tbds/_cache_images.txt`).
- Diagnostics: `diagnostics/nulltrace.c` (NULL generic arguments, conformance lookups on `()`, NULL opaque
  results). `touch /private/var/tmp/encore-missing-types` makes the runtime log the image and offset of each
  NULL type slot.

## Apps whose minimum iOS is 26

The App Store tweak on the phone reports iOS 18.7. Setting it to 26 does let an iOS 26-only build download
(NYTimes was tried), but that package ships only the new FairPlay `.v4.supp`/`.v5.supf` files. iOS 16 needs
the legacy `.supp`/`.supf`, so the kernel kills the process at exec (`fairplayOpen() failed`) and the
decrypt helper cannot read the binary. The legacy files carry a signature that cannot be derived from the new
ones, so such apps cannot run on this phone.

## Observation, hosting and missing functions

- A change to an `@Observable` property invalidates the SwiftUI graph (`shims/mobile/Graph.c`), but nothing
  scheduled the update, so an app that finished loading stayed on its splash screen. `HostingNudge.m` now
  asks every hosting view for a layout pass after an invalidation, and `ObservationRegistrar.swift` re-refreshes a
  view with successive delays of 100, 300 and 900 ms until it reads the changed property again. A read of a title
  during sheet presentation cannot acknowledge a pending change to the rows, even on the same model. With
  `/private/var/tmp/encore-log-observation` present, every observed read/write/refresh is appended to
  `/private/var/tmp/encore-observation.txt`.
- `Group(sections:)` and `ForEach(sections:)` keep explicit sections separate, including headers, footers and
  intervening ungrouped rows. The bridge reads Encore's own Section directly and uses Swift reflection for native
  sections. Opaque views with unrecognized fields stay intact. Section IDs are positional.
  A nested `ForEach(subviews: section.content)` reuses the resolved rows and their IDs. For a nested
  `Group(subviews:)`, each row publishes its container values again as a SwiftUI trait. Otherwise a filter
  on those values sees the default for every row and can hide the entire section.
  A form style can pass `configuration.content` to `ForEach(sections:)` and rebuild each section with
  `Group(subviews: section.content)`. On iOS 16 that proxy represents the whole form. If the nested group
  returns a Section, Encore passes the original proxy through to SwiftUI so nested sections remain visible.
  This skips the group's custom styling and any filtering inside its transform for that specific pattern.
  `python3 scripts/test_settings.py` compares a settings fixture with native SwiftUI on an Apple silicon Mac running
  macOS 15 or later and tests the mobile registrar with simulated graph callbacks. It does not run a third-party app.
- An invalidated view with a property wrapper (`@Environment`, `@Bindable`, ...) is a `DynamicBody`. iOS 16 runs its body only
  if a wrapper changed or it has no value yet, so a changed model did nothing: lists stayed on their loading rows. `Graph.c`
  hooks `AGGraphGetOutputValue` (ElleKit) and answers "no value" once, for that attribute and that kind of rule only. The
  observation log names the view of each refresh (`is DynamicBody<ViewBodyAccessor<...>>`); a refresh that no read follows is
  a view that did not run.
- `updateUIView` and `updateUIViewController` run under Observation too (`shims/subviews/RepresentableTracking.swift`).
  `_makeView` of both protocols is in `forced.txt`; the replacement puts tracked versions into the type's witness table.
- `UIGestureRecognizerRepresentable` is real (`shims/missing/swiftui/GestureRepresentable.swift`). The baseline's stand-in
  returned the view unchanged. The recognizer sits on the hosting view and gets the touches within the view's place.
- `highPriorityGesture` with a long press over a button (`GesturePriority.swift`, in `forced.txt`): iOS 16 never gives the
  button its tap. A replacement for a function iOS 16 has must reach Apple's own through `compat_symbols.SYSTEM_NAMES` and
  `SystemGesture.c`, or it finds itself. Result types must not contain an app's generic type if a conformance of it would have
  to be looked up: Claude's binary has those records stripped, and the lookup gives NULL.
- Touches: `HostHitTest.m` (a represented view that declines a touch lets it through) and `ControlTaps.m` (a SwiftUI tap
  gesture around a UIKit control no longer cancels the control's touch).
- `ImageAsset.m`: a picture with a scale below 1 has no image asset; asking for one raised an exception.
- `SensoryFeedback` is complete (all iOS 17 members and nested types), `UITraitCollection` custom-trait readers
  return their absence, and the generated UIKit selector table covers ~300 iOS 17+ methods.
- `scripts/crash_risk.py` needs the App Store original. A "decrypted original" that was dumped from an app already rewritten lists
  nothing as missing (Claude's was).
- Calls to functions iOS 16 lacks. The rewriter binds a weak, call-only import (called through `__stubs`, slot
  never loaded elsewhere, not a member of a type the app tests for, module in the core set SwiftUI/UIKit/
  Foundation/CoreGraphics/Combine/Swift/Observation/StoreKit) to the compat library's ordinal without changing
  the weak flag. `MissingFunctions.c` gives those slots a thunk that returns zero. With
  `/private/var/tmp/encore-log-missing` present the first call of each is written to
  `/private/var/tmp/encore-missing-calls.txt`. Feature frameworks (GroupActivities, WidgetKit, AppIntents, ...)
  are never filled: apps guard them with a test on a different symbol, and answering the call broke YouTube.
- A weak import against a split Darwin overlay library (`libswift_errno`, `_stdio`, `_signal`) did not resolve
  through its re-export and left a NULL slot (Duolingo crashed reading its database). Imports of the names those
  libraries re-export stay strong.
- `rewrite_installed.py --reuse-decrypted` skips the on-device decrypt and reuses the bundle from the last run
  (seconds instead of minutes; use it when only the runtime or rewriter changed).

## Constants, classes and trait observers

- Missing `NSString *` constants (names ending in `Key`, `Name`, `Notification`, `URLString`, `Attribute`, `Domain`,
  `Identifier`, and the `UIAccessibilityPriority*` / `UIAccessibilitySpeechAttribute*` families) read as a string
  holding their own name instead of nil (`MissingData.c`). Apps put these into array and dictionary literals, which
  throw on nil; other missing constants still read as zero.
- A weak class reference the OS lacks (`_OBJC_CLASS_$_X`, in the GOT or `__objc_classrefs`) is bound to a placeholder
  class (`MissingClasses.m`) whose unimplemented messages answer zero. Before this, `@[ [X class], ... ]` threw on nil.
  (`__objc_classrefs` section names are exactly 16 characters: compare with `strncmp(..., 16)`.)
- `-registerForTraitChanges:withHandler:`, `-registerForTraitChanges:withTarget:action:` and
  `-unregisterForTraitChanges:` exist on views, view controllers, presentation controllers and window scenes
  (`TraitObserver.m`), next to the Swift spellings.
- The stand-in rule for weak imports is looser for Swift names: a Swift function's slot that is loaded directly
  (passed along or called through a pointer) is as safe to answer with zero as a stub-only one, because Swift code
  never tests an import for existence. C functions keep the stub-only rule. (Brave crashed calling `UIShape.inset(by:)`.)
- `JailbreakHiding.m`: the `NSFileManager` swizzles use `UTF8String` (an empty path made
  `fileSystemRepresentation` throw, which killed Duolingo's ad SDK); `opendir` is not hooked (it crashed Sentry in
  Todoist); `open` is not hooked (variadic); the image-list hooks use a cached visible-index table instead of
  rescanning all images per call.

## What keeps a rewritten app from loading

Apps on the ported SwiftUI go through `scripts/rewrite_installed.py --modern`.
These four causes stopped them in dyld or at startup:

1. **Swift 6 `0x0c` references** (any `any SomeObjCProtocol`). The previous
   textual translation `So<name>P` added an identifier substitution plus a
   protocol substitution, shifting every later back-reference. The reference now
   becomes a kind `0x01` reference to a synthetic `__C` protocol descriptor, and
   `swift_getExistentialTypeMetadata` is hooked to swap that descriptor for the
   Objective-C protocol (otherwise the existential gets a witness table slot the
   compiler never allocated).
2. **Two SwiftUIs.** The Swift runtime finds types by name in image load order,
   and SafariServices or a SwiftUI overlay loads iOS 16's SwiftUI. Every
   executable now links the ported SwiftUICore directly
   (`rewrite_app --executable-dylib`), which puts it first.
3. **`LC_DYLD_INFO` binaries** (Lottie, others) were skipped by the rewriter and
   kept iOS 16 SwiftUI. Their library paths are now remapped too.
4. **Ported exports.** `rewrite_app.ios16_exports` answered
   `/usr/lib/encore27/...` paths from the iOS 16 stubs of the same file name, so
   every newer SwiftUI symbol looked missing. It now reads the manifest (SwiftUI
   including SwiftUICore's re-exports).

Also: the iOS 16 export stubs default to `build/sdk131/ios16_tbds`; the compat provides the
zippered `isOSVersionAtLeastOrVariantVersion` that `observation.o` imports, and
`PHPickerViewController.init(configuration:)`/`delegate` (results reach only an
Objective-C `picker:didFinishPicking:` implementation).

Diagnosing a rewritten app: `scripts/launch_log.sh <bundle> <exe>`,
`scripts/crash.py <exe> --regs`, failed type lookups appear in syslog as
`encore: type name failed`, `launchctl setenv ENCORE_TRACE_CONFORMS 1` logs
every failed SwiftUI conformance (unset afterwards), and
`diagnostics/typeprobe.c` + `scripts/typeprobe_spec.py` reproduce a type lookup
outside its app.

## SwiftUI `App` lifecycle (black screen) on the ported SwiftUI

Three shared causes, found with Lumo:

- UIKit finds a SwiftUI App's `AppDelegate`/`AppSceneDelegate` by class name,
  and iOS 16's SwiftUI (loaded by SafariServices and overlays) registers the same
  names first. `shims/modern/runtime/ClassNames.c` makes `objc_lookUpClass` and
  `objc_getClass` return the ported class for names both define.
- The relinker copied uniqued protocols as name and flags only, so the ported
  delegate did not conform to `UISceneDelegate`. It now copies inherited
  protocols, method lists, properties and extended method types.
- `launchctl setenv ENCORE_VIEWDUMP <seconds>` logs scenes, windows and views
  (`shims/modern/runtime/ViewDump.m`); unset it afterwards.

## Stand-ins for libraries without export lists

Re-rewriting an app must keep its stand-ins: libraries with no iOS 16 export
list (overlays such as `_AppIntents_SwiftUI`, `ImagePlayground`) are now
judged by the on-device symbol probe (`missing.json`), where `rewrite_app`
previously skipped the stand-in pass for them.

Buffer can sit on its splash screen for over a minute while StoreKit product
lookups fail ("No account", ASD error 500). The binary from before the
re-rewrite behaves the same way, and either build sometimes reaches the sign-in
page, so it is not treated as a rewrite regression.

## SwiftData, symbols and method types

These supersede the SwiftData statements above.

- `SwiftData`, `_SwiftData_SwiftUI`, a CoreData 27 image and the two Swift
  internal libraries are now ported. Only apps that link SwiftData are pointed
  at CoreData 27. Proton Authenticator 1.5.0 reaches onboarding. `@Query`,
  migrations, CloudKit and persistence across relaunches are untested.
- The back-deployed Swift runtime assumed `swift_retain`/`swift_release`
  preserve extra registers, which iOS 16 does not; `build_proto.py` patches it.
- Relative method lists flagged `0x20000000` store type strings as offsets from
  the shared cache's selector base. The relinker read them as entry-relative,
  so every ported method had a garbage type encoding.
- iOS 16 CoreUI lists no `knownAvailableVectorSizes` for the derived small and
  large sizes of a custom symbol, and SwiftUI 27 then draws nothing (blank
  `List` icons). `CoreUIModern.m` answers with the reference point size.
- RenderBox 27 builds symbol layers from `-[CUIVectorGlyphLayer referenceShape]`
  (a `CGPath`). The stand-in layer returned nil, so every resizable SF Symbol
  drew nothing. It now returns the outline.
- The relinker paired an `ADRP` with loads only within 24 instructions and up to
  the first branch. A shared-GOT page kept in a callee-saved register lost its
  later loads, leaving zero slots (a nil `CAShapeLayer` class for mask layers).
- A `0x0c` translation needs memory within 2 GB of the name. Relinked
  frameworks can reserve that whole window, so `compat.c` falls back to the
  unused holes between the owning image's segments.

## Animation, text, shader and launch fixes

- iOS 16 compiles Metal Shading Language up to 3.0. A newer function reaches a
  GPU driver error path that copies a block with a garbage capture and crashes
  at random. `shims/mobile/MetalVersions.m` answers such pipeline requests with
  the usual compile error first. Newer shader libraries are now rewritten to
  MSL 3.0 (below), so the guard only answers for functions left unconverted.
- `TimelineView` hung the main thread: an update requested during layout became
  `setNeedsLayout`. Later or mid-layout updates now use the update timer.
- `TextRenderer` text was blank because iOS 16 leaves
  `-[NSTextLineFragment lineRef]` NULL for simple lines.
- SwiftUI 27 expects TextKit line x positions relative to their fragment; iOS 16
  includes the alignment offset, which clipped centred text
  (`shims/modern/runtime/TextFragments.m`).
- Feedback generators are view interactions (Lumo), and
  `adaptiveImageGlyph` exists in the attribute scope (Lumo, ProtonVPN).
- `encore-swiftui-harness` also installs as an app (`build.py --app`) to check
  animations on screen.

## Newer Metal shaders, and renderer text

- `scripts/modern/retarget_metallib.py` rewrites AIR 2.6-2.9 (MSL 3.1-4.1)
  libraries so the iOS 16 compiler accepts them. `rewrite_app.py` applies it to
  an app's libraries before sealing bundles; `build_modern.py --deploy` to the
  ported frameworks. On the A11, 354 of 358 tested functions compiled. Functions
  that call RealityKit API stay as they were.
- **SwiftUI shader effects draw** (`colorEffect`, `layerEffect`, canvas shader
  filters; Airbnb's and SoundCloud's effects on the A11). RenderBox 27 says
  such a GPU is unsupported, so SwiftUI drew with Core Graphics, which drops
  custom shaders. `shims/modern/graphics/RenderBoxSupport.m` overrides
  `+[RBDevice isSupported]`, supplies the default device, links stand-ins for
  the optional `custom_fn`/`custom_blend` functions iOS 16's compiler wants
  resolved, and sets `RB_USE_BINARY_ARCHIVE=0` (the archive's file lock got
  suspended apps killed, `0xdead10cc`). Apps on iOS 16's SwiftUI
  get the modifiers from `shims/missing/swiftui/ShaderEffects.swift`.
- In a `TextRenderer` layout iOS 16 can report a line ending in a newline 15 pt
  wider than its glyphs and centre it by that width; `TextFragments.m` measures
  it with Core Text instead.

- Proton Mail crashed when sent to the background: it creates a discarding
  task group, and `swift_taskGroup_initializeWithFlags` and
  `DiscardingTaskGroup.awaitAllRemainingTasks` bound to nothing on iOS 16. The
  compat libraries provide both (`shims/mobile/TaskGroupFlags.c`). Launch checks
  never saw it: `app_survey.py --launch --background 25` also sends each app to
  the Home Screen.
- Still left unbound and reachable only past sign-in: Core Location's
  `CLServiceSession`, `CLBackgroundActivitySession` and `CLLocationUpdate`
  (Uber and one other app), and the metadata pack functions Uber imports.

## Custom symbols from newer asset tools

Their SVG keeps the paths under `<g id="s" transform="matrix(...)">`. iOS 16's
CoreSVG draws that correctly, but CoreUI takes the paths without the transform,
so vector sizes (above about 20 pt, and widgets) came out blank; small sizes use
the stored bitmaps. `shims/mobile/SymbolTransforms.m` hooks
`CGSVGDocumentCreateFromData` and applies the transform to the coordinates, plus
0.09 of the canvas height, which puts them level with a system symbol (measured
on three ChatGPT symbols at 30 pt, regular and bold). Both compat libraries
include it.

## Widget extensions of apps on the ported SwiftUI

WidgetKit is not ported and drives widgets with iOS 16's SwiftUI, so a widget
bound to the ported one aborts resolving its `WidgetBundle`. `rewrite_app.py`
rewrites WidgetKit extensions in modern rewrites against iOS 16's SwiftUI and
EncoreApps16.

- Shared app frameworks that a widget reaches and that are bound to the ported
  family are copied into `<appex>/Frameworks/` and rewritten the same way
  (Brave, SoundCloud). `rewrite_installed.py` records the added files for
  rollback.
- `Color.init(ShapeStyle)` (iOS 17) was a NULL import that Brave's widget called
  (`shims/subviews/MobileColor.swift`).
- iOS 16 allows a widget 30 MB; ChatGPT's needs about 76 MB, SoundCloud's 42 MB
  and Brave's 33 MB. RunningBoard reapplies its own limit, so raising it from
  inside the process does not hold. The root daemon
  `dev.encore.widget-memory` (`scripts/build_widget_memory.py --deploy`,
  `--remove`) raises it to 100 MB. `diagnostics/footprint.c` measures the needs.
  Kills still happen (seen at 35, 41 and 52 MB, on first and long-running
  processes): the system puts 30 MB back while the widget runs (recorded with
  `diagnostics/memlimit-watch.c`: the limit flips between 30 and 100 MB), and
  lowering a limit below the footprint kills at once, which no daemon can
  prevent. The system starts the widget again. Preventing it needs a hook in
  runningboardd or a changed jetsam property list
  (`/System/Library/LaunchDaemons/com.apple.jetsamproperties.D22.plist`,
  `Extension/Override/com.apple.widgetkit-extension`, 30 MB); neither is done.
  The daemon looks every 3 ms for a widget's first 15 s, which stopped the kills
  at exactly 30 MB.
- iOS 17 adds 16 pt margins inside a widget and fills the whole widget with its
  container background. The compat library does both (`containerBackground`),
  except where the configuration calls `.contentMarginsDisabled()`. The
  configuration initializers are wrapped to know which widget is being drawn
  (`rewrite_app.py` `RENAMED_IMPORTS`, `shims/mobile/WidgetMargins.*`). Buffer's
  widgets treat the result as the old `ModifiedContent` type and get neither.
- Renamed symbols (`microphone`, `document`, `arrow.trianglehead.*`) resolve to
  iOS 16's names: at `Image(systemName:)` (`SymbolImages.swift`) and in the
  catalog lookup (`SymbolNames.m`). Symbols new in iOS 17+ with no older name
  are drawn as the nearest older one (`scripts/build_symbol_fallbacks.py`); iOS 16 cannot decode iOS 27's symbol catalog. Lumo's "Spot
  scams" button (`shield.checkered`) stays blank all the same, cause unknown.
- Custom symbols from newer asset tools drew blank or as a clipped corner
  (ChatGPT's menu, settings and widget icons): see "Custom symbols" above.
- The gallery shows cached `placeholders` from each widget's data container
  (`SystemData/com.apple.chrono`); delete them to see a change.
- `Date.AnchoredRelativeFormatStyle` (iOS 18) was a NULL type that trapped two
  of Claude's widgets. The compat library now builds the Foundation date style
  port (`shims/mobile/foundation-dates.txt`). Before iOS 17,
  `DateComponents.value(for:)` returns `Int.max` for an unset field.

Widgets that are absent from the gallery because of the app itself: Airbnb's extension and LinkedIn's PostAnalytics one hold only Live
Activities. Uber's two home screen widgets report no supported sizes until the
app stores `isHomeScreenWidgetEnabled` and `isFavoritePlacesWidgetEnabled`.
Claude's MadeWidgetExtension answers with an empty list (it ships an empty
bundle beside a one-widget one).

To diagnose a missing widget, watch `idevicesyslog` while the app launches:
`Descriptor from <id> has no supportedFamilies` and `Found: <CHS...Descriptor>`
show what the extension returned.

## Appearance, size class and scale in the ported SwiftUI

UIKit 27 writes each trait into SwiftUI's environment; the stand-in in `shims/modern/uikit/TraitsPlus.swift` has to
do the same for colorScheme, contrast, layout direction, size classes, legibility weight, text size and display
scale. Without it SwiftUI reads its defaults (light, no size class, scale 1) whatever the view says, and an app that
forces dark mode on a light phone draws its uncoloured text black.

The declarations in `shims/modern/uikit/stub/` decide calling conventions. `ViewGraphRootValues` is `@frozen` in the
real library; declared resilient, each `invalidateProperties` call passed a stack address, so later trait, size and
safe-area changes were dropped. Compare a new stand-in with the SDK `.swiftinterface`, or disassemble a getter.

## `#available` up to the app's minimum

`shims/modern/runtime/Availability.c`: apps on the ported SwiftUI get true for versions up to their own
`MinimumOSVersion`, matching what their own code was compiled to assume. Higher versions are answered truthfully.
`diagnostics/swiftui-harness` draws a forced-dark page when `/private/var/tmp/encore-harness-dark` exists.

## Observation tracking and relinked selectors

The ported SwiftUI reads and writes Swift's reserved thread slot 106 (observation tracking) inline. The modern
compat's Observation module must use the same slot (`shims/runtime/compat.c` under `ENCORE_MODERN`); with its own
thread local, no `@Observable` change redrew anything. `diagnostics/swiftui-harness` checks this when
`/private/var/tmp/encore-harness-observe` exists.

A shared-cache image loads a selector page with one ADRP and adds to it in blocks reached by any branch. The
relinker turns each such ADD into a load from a selector slot, so it has to follow the function's control flow
(`codescan.page_uses`): a missed ADD passes a non-selector to the runtime and the app dies with an unnamed
unrecognized selector (Proton Mail, "Sign in").

## Sizing between UIKit and the ported SwiftUI

`UICorePlatformViewHost.coreLayoutTraits` derives a platform view's traits from its intrinsic size and hugging /
compression priorities; empty traits size it to zero (every `Toggle` switch spilled off the screen).
`UIHostingViewBase` lets both axes derive an intrinsic size from the layout size; without it auto layout saw no
height and self-sizing cells kept the estimate. `encore-swiftui-harness sizing` prints what UIKit gets.

### swift-perception in apps on iOS 16's SwiftUI

These apps are told the truth, with one exception: swift-perception when it is a framework of its own (`Perception`,
`PerceptionCore`). GameChanger, built for iOS 17, carries it built for iOS 15 and stopped at its first screen with "Could not cast
value of type `PerceptionCore._PerceptionRegistrar` to `Observation.ObservationRegistrar`". The rewriters bind that framework's
check to `encore_observation_check`, which says yes to iOS 17 only: for it, the framework uses Observation, which `EncoreApps16`
provides; for iOS 18 it would call Swift runtime functions that iOS 16 lacks. An app that links swift-perception into its own
program is not covered.

## Widget extensions and `#available`

`rewrite_app.py` also renames `__availability_version_check` in widget extensions (never in apps on iOS 16's
SwiftUI, which would then reach newer SwiftUI that is not there). Buffer's widget library checks for iOS 17 although
the extension requires 18; told no, it took its old path with no margins and no filled background.

## Symbols this system lacks

`Image(systemName:)` on the iOS 16 path tries the older name, then drops trailing parts until a symbol exists
(`questionmark.shield` draws `questionmark`), rather than drawing nothing.

## Status bar over dark content

Airbnb's controllers all ask for the default style. From iOS 17 that follows the content behind the bar; iOS 16
picks it from the appearance only, so the text stays dark over Airbnb's dark banner. Not changed.

## Newly registered apps and the widget gallery

`uicache` (and so `scripts/widget_check.py`) re-registers an app; chronod then keeps its widgets out of the gallery
until the app has been launched once.

## Functions apps call without checking

`scripts/crash_risk.py` lists imports that resolve to nothing, split by how the app's original binary imported them:
a strong import is assumed to exist, so calling it crashes. `scripts/selector_risk.py` does the same for newer
Objective-C methods. `shims/missing/` implements the imports (built by `scripts/build_missing.py`);
`shims/mobile/AppSelectorGaps.m` answers the methods, returning zero for those whose absence only loses an effect.
Some answers are placeholders: room scanning, translation, control widgets, shaders in custom styles, hover
effects, and `https` callbacks for web sign-in (iOS 16 only supports custom schemes).

Answering a call with zero is wrong for a function that is given work to run: the work is lost without a trace.
`Task.startOnMainActor` was such a call, and Claude never submitted the sign-in code that was typed
(`shims/missing/runtime/StartOnMainActor.swift`). When a button or field does nothing, look for the call with
`/private/var/tmp/encore-log-missing`.

## The environment, child controllers and linked-on behavior

Found with SoundCloud, which crashed seconds after launch and could not open a screen:

1. `-[NSLocale regionCode]` (iOS 17) was missing and the ad SDK sends it (`shims/mobile/AppSelectorGaps.m`).
   `selector_risk.py` had not listed it: it asks whether any class has the selector, and an unrelated one does.
2. **The SwiftUI environment stopped at platform views.** A hosting view inside a representable got traits but no
   environment objects, custom keys or colour scheme ("No ObservableObject of type ..."; `.secondary` text drawn for
   light mode on a dark page). UIKit carries the environment in `UITraitCollection._environmentWrapper`, which iOS 16
   has too: `Host_PlatformHost.swift` supplies it, `Host_Base.swift` starts from it.
3. **Represented view controllers were not child controllers.** Apps that walk `children` or use
   `navigationController` found nothing, so every push did nothing. The host now adopts them. A child takes its
   traits from its parent controller, so the wrapper goes there with `setOverrideTraitCollection(_:forChild:)`.
4. **SwiftUI 27 ran in iOS 16 compatibility mode.** iOS 16's `dyld_program_sdk_at_least` answers no for every version
   set after its own. A `LazyHGrid` of three flexible rows was one row high; native SwiftUI linked with the macOS 13
   SDK gives the same wrong height. `shims/modern/runtime/LinkedOn.c` answers the iOS 17 and 18 sets for the apps in
   `shims/modern/linked-on.txt` (SoundCloud); iOS 26 and later
   stay no, because they switch on the new design.
5. The host now applies `environmentOverride`, and re-measures a platform view when its
   intrinsic size changes (Proton Authenticator's toolbar menu stayed 0 x 0 and the title ran over it).

Open: with 4 on, a `Menu` with an app's own button style is laid out but not drawn (Lumo's "+"), so 4 is per app.
A `.plain` menu is not drawn in either mode. `ENCORE_LINKED_ON=0x07e90000 encore-swiftui-harness menu` shows it: the
second menu is missing.

Checks: `encore-swiftui-harness nested` and `ENCORE_LINKED_ON=0x07e90000 encore-swiftui-harness grid` (expect heights
160 and 176).
`diagnostics/sample.c` prints the main thread's stack of a running app (build as in its header, sign with
`diagnostics/sample.ents`).

## TipKit

TipKit is absent from iOS 16. Besides `TipView` and rules, `shims/tipkit` has `TipUIView`, `Tips.Status`, `statusUpdates`,
`shouldDisplayUpdates`, the array and single-rule builders, `DatastoreLocation.applicationDefault` and `cloudKitContainer`
(accepted, not synced). `scripts/test_tipkit.sh` covers them with a client compiled against Apple's declarations.

Crunchyroll's widget extension still calls three missing functions without a check: `SlideTransition`,
`CoordinateSpaceProtocol.coordinateSpace` and `Toggle(isOn:intent:label:)`.

## Type names, field names, tabs and security checks

Shared fixes, all on the ported SwiftUI (EncoreModern16):

- **Type names the system runtime rejects** are offered to the Swift 6 resolver after it fails (`lookup.cpp`, `compat.c`). iOS 16
  finds no `Synchronization.Mutex<State>`: the type has a `~Copyable` requirement (Perplexity).
- **Apps built without reflection names**: `swift_reflectionMirror_recursiveChildMetadata` returned a null name, which
  `ObservableObject.objectWillChange` unwraps. It is now "" (Bitchat).
- **`UITab`**: `UITabBarController.tabs`, `selectedTab`, `tabForIdentifier:` and the tab delegate methods work on iOS 16's view
  controllers (`Scene_Classes.m`). The generic storage in `UIKitSelectorTable.inc` had taken the names first (Perplexity).
- `UIZoomTransitionOptions.alignmentRectProvider`, `UIWindowSceneStandardPlacement`, `UITraitSceneCaptureState`,
  `UITextLoupeSession`, `translationPresentation` (dismisses itself) and `displayStoreKitMessage`.

`shims/modern/show-jailbreak.txt` lists apps that `JailbreakHiding.m` leaves alone: a bank, authenticators and protected video
should see the phone as it is. **Wise** then stops at launch inside `PureLiveSDK`, which checks for jailbreaks. That is left as is.

`PerplexityWidgetExtension` aborts at launch: one of the app's shared frameworks brings the ported SwiftUI into a process that
uses iOS 16's.

## What 0.3.0 does for apps on iOS 16's SwiftUI

How names get to apps:

- `build_missing.py` exports a definition of ours under Apple's name when both demangle to the same thing. The names come from
  `shims/missing/wanted.txt`. The SDK's stub files leave out many static members and some functions, so the list also has names from
  the compiler's symbol graphs and from compiling clients.
- A function that returns `some View` also needs the descriptor of its result type exported (`...QOMQ`), or apps get NULL for the type.
  `build_mobile.py` stops when one is missing.
- `shims/mobile/forced.txt` lists names iOS 16 has as well, but where apps have to get ours: `Binding`'s dynamic member (paths in an
  Observable object held by `@State`), `Tab` (iOS 16.7 has a private one with another meaning), `Label(_:systemImage:)`, and
  `ShapeStyle._apply(to:)`. Inside the library, jumps in `shims/mobile/*.c` lead to Apple's.
- The compiler drops a conformance that the SDK already declares for Apple's type. `shims/missing/borrowed` declares it for a type of
  our own with the same layout, and the build writes Apple's type into the record.
- `#available(iOS 17, *)` is false inside the library. Never use it there.

What iOS 16 leaves out silently: a requirement it does not know, in a protocol it does (`scripts/compat_check.py skipped`). The witness
is still in the app's conformance record (`shims/mobile/SkippedWitnesses.h`). Used for `ShapeStyle.resolve(in:)`, without which an app's
own styles drew black or nothing (nine of 30 apps define some), and for `SerialExecutor.checkIsolated()`. A plain `Text` can only follow
light and dark in such a style, because it is made before its environment is known. Not covered: an `AsyncIteratorProtocol` type that has
only `next(isolation:)`, when it is passed to another sequence's operators.

swift-perception inside a program: the check for iOS 17 is shared with everything else there, so only swift-perception's own functions are
told yes. They are the ones that point at `_PerceptionRegistrar` or call `withObservationTracking`
(`encore_perception_check` in `shims/modern/runtime/Availability.c`). DeepL, Proton VPN, Todoist, Wise and Claude have it.

Launch time: iOS 16 answers "does this type conform?" by walking every record of every image. `swiftrt/proto/conformances.cpp` hashes them
once. It has to know every record: Claude hands the runtime most of its own through `swift_registerProtocolConformances`, and stopped at
launch until the index followed that call. `ENCORE_CHECK_CONFORMANCES=1` builds a library that compares each answer with the runtime's.

Other causes found with real apps:

- An imported C type that iOS 16 lacks sent our resolver and the system's to each other forever (Airbnb).
- The import table can lie in two regions of memory; the `Section` swap gave up there (Lumo).
- Intune's hooks need the block-based accessibility properties of iOS 17 on `NSObject` (Microsoft Authenticator).
- Wise stops itself in its obfuscated security component. It is left alone.
- Microsoft Authenticator hangs in about one launch of ten: its own jailbreak check calls `fork()` while other threads load libraries,
  and each side waits for a lock of the other. It is on the list of apps that are left alone. Opening it again helps.
- Proton Authenticator does not open a store that the ported SwiftData made; a store of its own works.
- An app with more than 8 MB of import names, or with addends, has its imports in one of two wider formats (`DYLD_CHAINED_IMPORT_ADDEND`,
  `..._ADDEND64`), not the usual one. The four run-time passes (`WeakAvailability`, `MissingFunctions`, `MissingData`, the Section swap) read
  the entry through `shims/mobile/ChainedImports.h` instead of assuming the usual format, so they run on these apps too. Before 0.4.4 they
  stopped at the format check and did nothing, and Glovo's `Section(isExpanded:)` kept iOS 16's three-field layout while its code built the
  four-field one, which stopped it when the store wall first drew (0.4.4, issue 6). `MissingClasses` already read all three formats.

Found for 0.4.5:

- A list update without changes still ended Grok and Muse on iOS 16.0: 0.4.3 recognized diffable lists by the Objective-C class of the data
  source, and Swift's is not a subclass of it. `DiffableUpdates.m` asks `_isConnectedToDiffableDataSource` now, the flag UIKit checks itself.
- `traitCollectionWithTraits:` and `traitCollectionByModifyingTraits:` changed nothing: a placeholder was installed before the real one
  (`TraitMutations.m`). Shazam got a light color where it had asked for a dark one.
- A generic struct with a parameter pack and a fixed layout had all fields at offset 0. iOS 16 takes the pack flag for an extra argument and
  copies over the offsets, which only a completion function writes again (`restoreAfterArguments` in `packs.cpp`; Kiwi.com).
- An opaque type that is itself generic over a pack was not found: iOS 16 reads its name from the wrong place (`encore_opaque_argument`).
- `__swiftImmortalRefCount` has its three highest bits equal now. dyld can only save such absolute values for the next launch, and ended
  Airbnb with "unencodeable absolute symbol value" while saving the old one. The runtime looks at the lower bits only.
- `URL.path(percentEncoded:)` and, before iOS 16.7, `host(percentEncoded:)` end the app for a URL without that part (`URL.swift`, `forced.txt`).
- `CNContact: Identifiable` (Beeper), `SHManagedSession` and `BNNSGraph` (Shazam) are stand-ins. The last always fails, as documented for a
  model that cannot be compiled; Shazam recognizes songs without it.
- `next(isolation:)` of `AsyncThrowingStream` and throwing task groups threw its error the ordinary way, but its type is generic: the caller
  reads the error from a place of its own, and ended when a sequence failed (Kiwi.com; `tests/mobile/AsyncErrors.swift`).
- Rendering attributes of a TextKit 2 text view that changed were not drawn (`RenderingAttributes.m`; Gemini's answers fade in that way, issue 12).
- An app whose `Section` has the newer layout got iOS 16's initializers for six other ways to make one, which write a field less (issue 14).
- An app that freezes where it asks for Apple Pay (`canMakePaymentsUsingNetworks:`) waits for iOS's `passd`. In issue 6 that process was
  stuck itself, the same one for 90 minutes. Restarting the phone helps; nothing here is involved.

Found for 0.4.6:

- A function iOS 16 lacks that returns an array, a set or a dictionary answered with NULL, and the caller read the count from there. It
  answers with an empty one now (`MissingFunctions.c`, by yxm9264; Claude 1.261223, issue 9).
- `LAContext` ends the app when asked about a policy it does not know (iOS 18's companion policies). It says "not available" now
  (`LocalAuthPolicy.m`, by yxm9264; Claude).
- `os_unfair_lock_lock_with_flags` and the `os_sync_...` functions (`NewerSystem.c`). Unreal Engine takes every lock with the first (Tesla).
  Other functions the system library lacks stay NULL, which is what code compares with; they were taken for data before (`MissingData.c`).
- iOS 16 compares the code of a shader with the SHA-256 next to it and ends the app with "Corrupted library". Tesla's shaders were changed
  after they were compiled. A library that an app has in memory gets the right one, and is converted for iOS 16's compiler like the
  files are (`MetalVersions.m`, `RetargetMetallib.cpp`).
- GitHub's programs have `LC_DYLD_INFO` opcodes. The adapter turns them into chained fixups (`tweak/patcher/fixups.cpp`), and three
  run-time passes look at the second table of functions such programs have (`__la_symbol_ptr`).

Found for 0.4.7:

- Without tweak injection an app cannot load the jailbreak's hook library, and the repairs of the Swift runtime that need it are missing:
  Muse, VirPulse and Claude end at random places (issue 16, on RootHide with injection off for the app; the same crashes on the test phone with
  `/private/var/tmp/encore-no-hooks`, which makes `ElleKit.h` find nothing). An app may not change system code itself then. `HookNotice.c` tells
  `EncoreLaunch`, which explains it if the app is gone within ten seconds.
- 17 initializers and class methods that iOS 17 and 18 added to UIKit classes of iOS 16 (`NewerInitializers.m`; Stitch Fiddle, issue 20).

Found for 0.4.9:

- HealthKit ends an app that makes a type with a name it does not know: the 19 kinds of data that iOS 17 and 18 added (VirPulse: Time in
  Daylight and Physical Effort, issue 17). `HealthTypes.m` has stand-ins for them. There is no such data on iOS 16, and an app must not see or
  change other data in its place: queries for a stand-in match nothing, it is left out of the question for access, and samples of it are not
  saved. `scripts/test_health_types.sh` checks that on the phone.

Found for 0.4.10:

- A framework of an app can pass on single symbols of system libraries through its table of exports, and the app's other programs then name
  the framework as their source. LINUX DO has 1100 of them, 32 of which iOS 16 lacks (issue 23). The adapter reads such entries like imports and
  points them at the library that has the symbol (`encore_parse_reexports` in `rewrite.cpp`, `parse_reexports` in `scripts/macho.py`).
- `SortDescriptor(_:comparator:order:)` for a `String` key path is new in iOS 17. Its stand-in returned zeros, and SwiftData's fetch then crashed on
  the empty descriptor (VirPulse, issue 17).
- A `ModelContext` an app makes itself is used on whatever thread the app likes. Its autosave ran on Core Data's queue, beside changes on the main
  thread. It now saves on the main thread for changes made there, on the queue for a model actor, and else when the app saves or lets go of it.
- An install the system refuses never reaches `encore-patch`. Export Logs has the installer's errors now (`logs/failed-installs.log`).

Found for 0.4.11:

- `dlsym` on a library also looks in what the library links, dyld does not when it binds. libc++ of iOS 16 links libc++abi but passes on less of
  it than newer ones: T3 Code asks libc++ for `__cxa_decrement_exception_refcount` and did not start (issue 24). `probe` goes by the export
  table now, and the three such functions are in `frameworks/CxxExceptions.c`.
- `AppShortcutParameterPresentation` and what belongs to it (iOS 17) are values an app builds at launch for its shortcuts. RevenueCat ended there
  (issue 24). iOS 16 shows the shortcut without the presentation.
- `LinePlot` and `AreaPlot` over a collection (iOS 18) become one mark per element (`frameworks/ChartsPlots.swift`).
- TikTok has a program of 1 GB, and rewriting it took 2 GB of memory where iOS allows 1.2 (issue 24). Large blocks are mapped files without a
  name now (`tweak/patcher/bytes.h`): 18 MB on the phone. TikTok's build for iOS 15 needs no patch; Apple sends the one for iOS 18 to phones
  that could run it when App Store compatibility is on.
- installd takes a data folder with the identifier of an extension for an app of that name, and refuses the app the extension belongs to:
  `MIInstallerErrorDomain` 81, "is already installed" (ChatGPT, issue 5). A program of the extension that was started by itself leaves such a
  folder behind. `EncoreInstaller` lets the install go on when no app has the identifier.

Found for 0.4.12:

- On iOS 16.0 (no longer on 16.7) `user`, `password`, `query` and `fragment(percentEncoded:)` of a URL end the app like `host` does when the URL has no such part
  (ChatGPT's Google sign-in, issue 5). All five jump into one piece of code, so a crash report says `URL.host(percentEncoded:)` for each of
  them; the register with the CoreFoundation function (`x21`) says which it was. `forced.txt` has all six now, and
  `scripts/test_swift_clients.py --client url-parts --client system-url-parts` compares them with the answers of iOS 16.7. Kiwi.com asked for
  the user of a link too (issue 6).
- `Section` keeps the three fields of iOS 16 in a program built for an iOS before 17. SwiftUI's inlined initializers ask for the version there
  and write three fields; with the layout of iOS 17 under them the sizes they compare differ by 17 bytes, the optional binding, and the app stops
  at a `brk` in its own code or hangs (Instagram's settings, issue 6). `WeakAvailability.c` goes by the `minos` of each program. The test phone
  cannot show it with an app: one built for 16.3 is only adapted on 16.0 to 16.2 (`tests/mobile/OlderSection.swift`).
- Kiwi.com without tweak injection ends in `swift_getAssociatedTypeWitness`, called by SwiftUI: the `Value` of its key `switchToTab` is a type
  with a parameter pack (issue 6, with Choicy). `/private/var/tmp/encore-no-hooks` gives the same 84 frames.

Found for 0.4.13:

- `StaticArrays.c` typed nothing from 0.4.5 to 0.4.12: since then `__swiftImmortalRefCount` has two more bits set, and it compared with the old
  value. An array that the compiler laid out in the program has no element type, and Foundation then took its strings for objects (Teams, Goodnotes,
  issues 28 and 38; most likely Airbnb on 16.2, issue 6, which ended in `_NSJSONReader validForJSON:`). Lists of `Float` are typed too.
  `tests/runtime/StaticArrayKinds.m` runs on a Mac.
- On iOS 16.0 to 16.3 the signal went when an app went online (issues 29, 43, 46, 54). CommCenter reads the names of the kinds of the app's
  extensions, and one that iOS 16 does not know has none: `strlen(NULL)`, below `-[NEPathEventObserver handleEvent:forPID:UUID:]`.
  `EncoreCellular` leaves those out. Found by qnblackcat.
- The App Store stayed black (issue 47): `EncoreStore` sent messages from its constructor. That thread holds dyld's lock, another one was in the
  `+initialize` of the same class and wanted the lock. Constructors in iOS's own apps only queue their work now. A report of type 509 has no
  crashed thread, but every thread's frames in `stackshot`.
- ElleKit ended `encore-patch probe` on some phones when `EncoreApps16` hooked functions there ("the check did not finish", issues 26 and 37).
  It only looks names up, so it hooks nothing now.
- `popoverCore` has to return iOS 16's own popover (`missing/swiftui/Popover.c` says why), and shaders of newer compilers have attributes with a
  type. Both and the functions in `shims/newer` come from joshrad-dev's work on Goodnotes (issue 28).
- `healthDataAccessRequest` (HealthKitUI, iOS 17) was missing, its result type with it, and SwiftUI ended as it made the view (Bloomnote, issue 44).
  Apple's is `@preconcurrency`, which leaves the `Yb` of `@Sendable` out of the name: compare new names with the SDK's `.tbd`.
- 3x3 hangs in its Preferences (issue 45, not fixed): the list is laid out again without end. Neither the app nor `EncoreApps16` writes to the
  graph meanwhile; all of it is in iOS 16's SwiftUI.
- `CKSyncEngine` (iOS 17) never syncs here (`shims/newer/SyncEngine.swift`); Rex called it at address 0 (issue 40).
- A weak reference to an object that is being deallocated gives nil instead of ending the app (`mobile/WeakReferences.c`, LINUX DO, issue 41).
- A layout that asks for the data source while that is being set made ChatGPT run out of stack (`mobile/DataSourceInvalidation.m`).
- Accelerate's functions with `$NEWLAPACK` (iOS 16.4) are the old ones under another name, except those that return a `float`: the old ones
  return a `double` there.

What is missing or different: `Section(isExpanded:)` is always open, SwiftData has no iCloud sync or history,
`SubscriptionStoreView(groupID:)` shows only plans the app has asked for or the person has bought, zoom transitions and the glass of iOS 26 do nothing, text renderers draw plain text, the
photo picker is always a sheet, map features cannot be selected, and plots of a function do not exist.
