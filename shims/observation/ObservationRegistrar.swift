import Darwin
#if ENCORE_MOBILE
import Dispatch
@_silgen_name("encoreWindowChange") private func windowChange()
@_silgen_name("encoreViewReader") private func viewReader() -> UInt64
@_silgen_name("encoreRefreshReader") private func refreshReader(_ reader: UInt64)

// Diagnostic: with /private/var/tmp/encore-log-observation present, every observed
// read and write is appended to /private/var/tmp/encore-observation.txt.
private let observationLogging = access("/private/var/tmp/encore-log-observation", F_OK) == 0
private func observationLog(_ text: @autoclosure () -> String) {
  guard observationLogging, let file = fopen("/private/var/tmp/encore-observation.txt", "a") else { return }
  fputs(text() + "\n", file)
  fclose(file)
}

// didSet removes the observers for exactly one property. If another
// layout reads it before the main queue drains, that reader has already
// seen the write. Check the same registrar and key path for each change
// before merging readers. A read of one property cannot clear another.
private typealias ReaderTable = _ManagedCriticalState<[AnyKeyPath: Set<UInt64>]>
// Keep a stable identity even if the registrar dies and the allocator
// reuses its address before the main queue runs. Queued writes must not
// retain the registrar or its other key paths.
private final class ReaderSource: Hashable {
  weak var table: ReaderTable?
  init(_ table: ReaderTable) { self.table = table }
  static func == (lhs: ReaderSource, rhs: ReaderSource) -> Bool { lhs === rhs }
  func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

private struct ReaderChange: Hashable {
  let source: ReaderSource
  let key: AnyKeyPath
}

private struct ReaderDependency: Hashable {
  let view: UInt64
  let change: ReaderChange
}

private let pendingViews = _ManagedCriticalState([ReaderChange: Set<UInt64>]())
private func scheduleReaders(_ change: ReaderChange, _ readers: Set<UInt64>) {
  let enqueue = pendingViews.withCriticalRegion { pending in
    let empty = pending.isEmpty
    pending[change, default: []].formUnion(readers)
    return empty
  }
  if enqueue {
    DispatchQueue.main.async {
      let changes = pendingViews.withCriticalRegion { pending in
        let changes = pending
        pending = [:]
        return changes
      }
      var batch = Set<ReaderDependency>()
      for (change, readers) in changes {
        let current = change.source.table?.withCriticalRegion { $0[change.key] }
        for view in readers where current?.contains(view) != true {
          batch.insert(ReaderDependency(view: view, change: change))
        }
      }
      guard !batch.isEmpty else { return }
      let ticket = RefreshTicket()
      awaitingViews.withCriticalRegion { waiting in
        for dependency in batch { waiting[dependency] = ticket }
      }
      refreshBatch(batch, ticket: ticket, delays: [100, 300, 900])
    }
  }
}

// An invalidation can be swallowed when it arrives in the same update cycle that
// just evaluated the view (the body re-reads its model, then an `onAppear`-style
// action changes it again). A view that has not read its model again after its
// refresh is refreshed once more, a few times with growing delays.
// Register before invalidation so a synchronous read can acknowledge it.
// An older timeout must never consume a newer invalidation of the same view.
private final class RefreshTicket: Sendable {}
private let awaitingViews = _ManagedCriticalState([ReaderDependency: RefreshTicket]())
private func refreshBatch(_ batch: Set<ReaderDependency>, ticket: RefreshTicket, delays: [Int]) {
  // One layout can serve multiple pending properties. A partial layout
  // acknowledges only the properties it actually read.
  for view in Set(batch.map(\.view)) { refreshReader(view) }
  guard let delay = delays.first else { return }
  DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) {
    let stale = awaitingViews.withCriticalRegion { waiting -> Set<ReaderDependency> in
      let stale = batch.filter { waiting[$0] === ticket }
      if delays.count == 1 {
        for dependency in stale { waiting.removeValue(forKey: dependency) }
      }
      return stale
    }
    if !stale.isEmpty {
      refreshBatch(stale, ticket: ticket, delays: Array(delays.dropFirst()))
    }
  }
}
#else
@_silgen_name("encore_quote_changed") func encore_quote_changed()
@_silgen_name("encore_observation_changed") func encore_observation_changed()
@_silgen_name("encore_row_actions_changed") func encore_row_actions_changed(_ show: Bool)
#endif

//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2023 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
//
//===----------------------------------------------------------------------===//

/// Provides storage for tracking and access to data changes.
///
/// You don't need to create an instance of `ObservationRegistrar` when using
/// the ``Observation/Observable()`` macro to indicate observability of a type.
public struct ObservationRegistrar: Sendable {
  internal class ValueObservationStorage {
    func emit<Element>(_ element: Element) -> Bool { return false }
    func cancel() { }
  }

  private struct ValuesObserver {
    private let storage: ValueObservationStorage

    internal init(storage: ValueObservationStorage) {
      self.storage = storage
    }

    internal func emit<Element>(_ element: Element) -> Bool {
      storage.emit(element)
    }

    internal func cancel() {
      storage.cancel()
    }
  }

  private struct State: @unchecked Sendable {
    private enum ObservationKind {
      case willSetTracking(@Sendable () -> Void)
      case didSetTracking(@Sendable () -> Void)
      case computed(@Sendable (Any) -> Void)
      case values(ValuesObserver)
    }

    private struct Observation {
      private var kind: ObservationKind
      internal var properties: Set<AnyKeyPath>

      internal init(kind: ObservationKind, properties: Set<AnyKeyPath>) {
        self.kind = kind
        self.properties = properties
      }

      var willSetTracker: (@Sendable () -> Void)? {
        switch kind {
        case .willSetTracking(let tracker):
          return tracker
        default:
          return nil
        }
      }

      var didSetTracker: (@Sendable () -> Void)? {
        switch kind {
        case .didSetTracking(let tracker):
          return tracker
        default:
          return nil
        }
      }

      var observer: (@Sendable (Any) -> Void)? {
        switch kind {
        case .computed(let observer):
          return observer
        default:
          return nil
        }
      }

      var isValueObserver: Bool {
        switch kind {
        case .values:
          return true
        default:
          return false
        }
      }

      func emit<Element>(_ value: Element) -> Bool {
        switch kind {
        case .values(let observer):
          return observer.emit(value)
        default:
          return false
        }
      }

      func cancel() {
        switch kind {
        case .values(let observer):
          observer.cancel()
        default:
          break
        }
      }
    }

    private var id = 0
    private var observations = [Int : Observation]()
    private var lookups = [AnyKeyPath : Set<Int>]()

    internal mutating func generateId() -> Int {
      defer { id &+= 1 }
      return id
    }

    internal mutating func registerTracking(for properties: Set<AnyKeyPath>, willSet observer: @Sendable @escaping () -> Void) -> Int {
      let id = generateId()
      observations[id] = Observation(kind: .willSetTracking(observer), properties: properties)
      for keyPath in properties {
        lookups[keyPath, default: []].insert(id)
      }
      return id
    }

    internal mutating func registerTracking(for properties: Set<AnyKeyPath>, didSet observer: @Sendable @escaping () -> Void) -> Int {
      let id = generateId()
      observations[id] = Observation(kind: .didSetTracking(observer), properties: properties)
      for keyPath in properties {
        lookups[keyPath, default: []].insert(id)
      }
      return id
    }

    internal mutating func registerComputedValues(for properties: Set<AnyKeyPath>, observer: @Sendable @escaping (Any) -> Void) -> Int {
      let id = generateId()
      observations[id] = Observation(kind: .computed(observer), properties: properties)
      for keyPath in properties {
        lookups[keyPath, default: []].insert(id)
      }
      return id
    }

    internal mutating func registerValues(for properties: Set<AnyKeyPath>, storage: ValueObservationStorage) -> Int {
      let id = generateId()
      observations[id] = Observation(kind: .values(ValuesObserver(storage: storage)), properties: properties)
      for keyPath in properties {
        lookups[keyPath, default: []].insert(id)
      }
      return id
    }

    internal func valueObservers(for keyPath: AnyKeyPath) -> Set<Int> {
      guard let ids = lookups[keyPath] else {
        return []
      }
      return ids.filter { observations[$0]?.isValueObserver == true }
    }

    internal mutating func cancel(_ id: Int) {
      if let observation = observations.removeValue(forKey: id) {
        for keyPath in observation.properties {
          if var ids = lookups[keyPath] {
            ids.remove(id)
            if ids.count == 0 {
              lookups.removeValue(forKey: keyPath)
            } else {
              lookups[keyPath] = ids
            }
          }
        }
        observation.cancel()
      }
    }

    internal mutating func cancelAll() {
      for observation in observations.values {
        observation.cancel()
      }
      observations.removeAll()
      lookups.removeAll()
    }

    internal mutating func willSet(keyPath: AnyKeyPath) -> [@Sendable () -> Void] {
      var trackers = [@Sendable () -> Void]()
      if let ids = lookups[keyPath] {
        for id in ids {
          if let tracker = observations[id]?.willSetTracker {
            trackers.append(tracker)
          }
        }
      }
      return trackers
    }

    internal mutating func didSet<Subject: Observable, Member>(keyPath: KeyPath<Subject, Member>) -> ([@Sendable (Any) -> Void], [@Sendable () -> Void]) {
      var observers = [@Sendable (Any) -> Void]()
      var trackers = [@Sendable () -> Void]()
      if let ids = lookups[keyPath] {
        for id in ids {
          if let observer = observations[id]?.observer {
            observers.append(observer)
            cancel(id)
          }
          if let tracker = observations[id]?.didSetTracker {
            trackers.append(tracker)
          }
        }
      }
      return (observers, trackers)
    }

    internal mutating func emit<Element>(_ value: Element, ids: Set<Int>) {
      for id in ids {
        if observations[id]?.emit(value) == true {
          cancel(id)
        }
      }
    }
  }

  internal struct Context: Sendable {
    private let state = _ManagedCriticalState(State())

    internal var id: ObjectIdentifier { state.id }

    internal func registerTracking(for properties: Set<AnyKeyPath>, willSet observer: @Sendable @escaping () -> Void) -> Int {
      state.withCriticalRegion { $0.registerTracking(for: properties, willSet: observer) }
    }

    internal func registerTracking(for properties: Set<AnyKeyPath>, didSet observer: @Sendable @escaping () -> Void) -> Int {
      state.withCriticalRegion { $0.registerTracking(for: properties, didSet: observer) }
    }

    internal func registerComputedValues(for properties: Set<AnyKeyPath>, observer: @Sendable @escaping (Any) -> Void) -> Int {
      state.withCriticalRegion { $0.registerComputedValues(for: properties, observer: observer) }
    }

    internal func registerValues(for properties: Set<AnyKeyPath>, storage: ValueObservationStorage) -> Int {
      state.withCriticalRegion { $0.registerValues(for: properties, storage: storage) }
    }

    internal func cancel(_ id: Int) {
      state.withCriticalRegion { $0.cancel(id) }
    }

    internal func cancelAll() {
      state.withCriticalRegion { $0.cancelAll() }
    }

    internal func willSet<Subject: Observable, Member>(
       _ subject: Subject,
       keyPath: KeyPath<Subject, Member>
    ) {
      let tracking = state.withCriticalRegion { $0.willSet(keyPath: keyPath) }
      for action in tracking {
        action()
      }
    }

    internal func didSet<Subject: Observable, Member>(
      _ subject: Subject,
      keyPath: KeyPath<Subject, Member>
    ) {
      let (ids, (actions, tracking)) = state.withCriticalRegion { ($0.valueObservers(for: keyPath), $0.didSet(keyPath: keyPath)) }
      if !ids.isEmpty {
        let value = subject[keyPath: keyPath]
        state.withCriticalRegion { $0.emit(value, ids: ids) }
      }
      for action in tracking {
        action()
      }
      for action in actions {
        action(subject)
      }
    }
  }

  private final class Extent: @unchecked Sendable {
    let context = Context()
    #if ENCORE_MOBILE
    let readers = ReaderTable([:])
    let source: ReaderSource
    #endif

    init() {
      #if ENCORE_MOBILE
      source = ReaderSource(readers)
      #endif
    }

    deinit {
      context.cancelAll()
    }
  }

  internal var context: Context {
    return extent.context
  }

  private var extent = Extent()

  /// Creates an instance of the observation registrar.
  ///
  /// You don't need to create an instance of
  /// ``Observation/ObservationRegistrar`` when using the
  /// ``Observation/Observable()`` macro to indicate observably
  /// of a type.
  public init() {
  }

  /// Registers access to a specific property for observation.
  ///
  /// - Parameters:
  ///   - subject: An instance of an observable type.
  ///   - keyPath: The key path of an observed property.
  public func access<Subject: Observable, Member>(
      _ subject: Subject,
      keyPath: KeyPath<Subject, Member>
  ) {
    #if ENCORE_MOBILE
    let reader = viewReader()
    if reader != 0 {
      _ = extent.readers.withCriticalRegion { $0[keyPath, default: []].insert(reader) }
      awaitingViews.withCriticalRegion { waiting in
        guard !waiting.isEmpty else { return }
        let change = ReaderChange(source: extent.source, key: keyPath)
        waiting.removeValue(forKey: ReaderDependency(view: reader, change: change))
      }
    }
    observationLog("read \(Subject.self).\(Member.self) \(keyPath) reader=\(reader) main=\(pthread_main_np())")
    #endif
    if let trackingPtr = _ThreadLocal.value?
      .assumingMemoryBound(to: ObservationTracking._AccessList?.self) {
      if trackingPtr.pointee == nil {
        trackingPtr.pointee = ObservationTracking._AccessList()
      }
      trackingPtr.pointee?.addAccess(keyPath: keyPath, context: context)

    }
  }

  /// A property observation called before setting the value of the subject.
  ///
  /// - Parameters:
  ///     - subject: An instance of an observable type.
  ///     - keyPath: The key path of an observed property.
  public func willSet<Subject: Observable, Member>(
      _ subject: Subject,
      keyPath: KeyPath<Subject, Member>
  ) {
    context.willSet(subject, keyPath: keyPath)
  }

  /// A property observation called after setting the value of the subject.
  ///
  /// - Parameters:
  ///   - subject: An instance of an observable type.
  ///   - keyPath: The key path of an observed property.
  public func didSet<Subject: Observable, Member>(
      _ subject: Subject,
      keyPath: KeyPath<Subject, Member>
  ) {
    #if TRACE_MUTATIONS
    let subjectName = String(describing: Subject.self)
    if subjectName.contains("Conversation") || subjectName.contains("Message") || subjectName.contains("Chat") {
        if subjectName != "MessagesHostingContext", subjectName != "OrbitSidebarConversation" {
            let tag = String(describing: Member.self)
            fputs("MUT \(subjectName) \(tag.prefix(100))\n", stderr)
        }
    }
    #endif
    #if ENCORE_MOBILE
    let views = extent.readers.withCriticalRegion { $0.removeValue(forKey: keyPath) }
    context.didSet(subject, keyPath: keyPath)
    observationLog("write \(Subject.self).\(Member.self) \(keyPath) views=\(views?.count ?? 0) main=\(pthread_main_np())")
    if let views {
      scheduleReaders(ReaderChange(source: extent.source, key: keyPath), views)
      if viewReader() == 0 { windowChange() }
    }
    #else
    context.didSet(subject, keyPath: keyPath)
    if String(describing: Member.self) == "Optional<TargetedReply>",
       String(describing: Subject.self) == "MessageInputViewModel" {
        // Only invalidate the composer. The quote stays in the app's model.
        encore_quote_changed()
    }
    if String(describing: Member.self) == "InlineActionsState",
       String(describing: Subject.self) == "MessageRowViewModel" {
        // UIHostingConfiguration does not subscribe to this model on iOS 16.
        // Only forward the native visibility decision, never the message.
        let state = Mirror(reflecting: subject[keyPath: keyPath])
        if let tag = state.children.first, tag.label == "enabled",
           let flags = tag.value as? (canShow: Bool, alwaysVisible: Bool) {
            encore_row_actions_changed(flags.canShow && flags.alwaysVisible)
        } else {
            encore_row_actions_changed(false)
        }
    }
    encore_observation_changed()
    #endif
  }

  /// Identifies mutations to the transactions registered for observers.
  ///
  /// This method calls ``willset(_:keypath:)`` before the mutation. Then it
  /// calls ``didset(_:keypath:)`` after the mutation.
  /// - Parameters:
  ///   - of: An instance of an observable type.
  ///   - keyPath: The key path of an observed property.
  public func withMutation<Subject: Observable, Member, T>(
    of subject: Subject,
    keyPath: KeyPath<Subject, Member>,
    _ mutation: () throws -> T
  ) rethrows -> T {
    willSet(subject, keyPath: keyPath)
    defer { didSet(subject, keyPath: keyPath) }
    return try mutation()
  }
}

extension ObservationRegistrar: Codable {
  public init(from decoder: any Decoder) throws {
    self.init()
  }

  public func encode(to encoder: any Encoder) {
    // Don't encode a registrar's transient state.
  }
}

extension ObservationRegistrar: Hashable {
  public static func == (lhs: Self, rhs: Self) -> Bool {
    // A registrar should be ignored for the purposes of determining its
    // parent type's equality.
    return true
  }

  public func hash(into hasher: inout Hasher) {
    // Don't include a registrar's transient state in its parent type's
    // hash value.
  }
}
