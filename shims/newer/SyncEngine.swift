import CloudKit

// CKSyncEngine (iOS 17), which keeps an app's records the same on all devices. iOS 16 has nothing like it, and an app that needs iOS 17 makes one
// without asking (Rex, issue 40). This one takes changes and never sends or fetches any, as if there were no network, so the app keeps
// working with what is on the phone. What waits to be sent is not saved: the app is given no state to keep, and hands its changes in again.
// Module CloudKit.

public final class CKSyncEngine: @unchecked Sendable {
    public let database: CKDatabase
    public let state = State()
    public init(_ configuration: Configuration) { database = configuration.database }
    deinit {}

    public final func fetchChanges(_ options: FetchChangesOptions = .init()) async throws { throw CKError(.networkUnavailable) }
    public final func sendChanges(_ options: SendChangesOptions = .init()) async throws { throw CKError(.networkUnavailable) }
    public final func cancelOperations() async {}
}
extension CKSyncEngine: CustomStringConvertible { public final var description: String { "CKSyncEngine" } }

extension CKSyncEngine {
    public struct Configuration: @unchecked Sendable {
        public var database: CKDatabase
        public var stateSerialization: State.Serialization?
        public var delegate: any CKSyncEngineDelegate
        public var automaticallySync = true
        public var subscriptionID: CKSubscription.ID?
        public init(database: CKDatabase, stateSerialization: State.Serialization?, delegate: any CKSyncEngineDelegate) {
            self.database = database; self.stateSerialization = stateSerialization; self.delegate = delegate
        }
    }

    public final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var records: [PendingRecordZoneChange] = [], zones: [PendingDatabaseChange] = [], untracked = false
        init() {}
        deinit {}
        private func with<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
        public final var pendingRecordZoneChanges: [PendingRecordZoneChange] { with { records } }
        public final var pendingDatabaseChanges: [PendingDatabaseChange] { with { zones } }
        public final var hasPendingUntrackedChanges: Bool { get { with { untracked } } set { with { untracked = newValue } } }
        public final var zoneIDsWithUnfetchedServerChanges: [CKRecordZone.ID] { [] }
        // Once each, the newest last.
        public final func add(pendingRecordZoneChanges new: [PendingRecordZoneChange]) { with { let s = Set(new); records.removeAll { s.contains($0) }; records += new } }
        public final func remove(pendingRecordZoneChanges old: [PendingRecordZoneChange]) { with { let s = Set(old); records.removeAll { s.contains($0) } } }
        public final func add(pendingDatabaseChanges new: [PendingDatabaseChange]) { with { let s = Set(new); zones.removeAll { s.contains($0) }; zones += new } }
        public final func remove(pendingDatabaseChanges old: [PendingDatabaseChange]) { with { let s = Set(old); zones.removeAll { s.contains($0) } } }

        // Empty: there is nothing to remember, and what a newer iOS wrote there is of no use here.
        public struct Serialization: Codable, Sendable {
            public func encode(to encoder: any Encoder) throws { _ = encoder.container(keyedBy: NoKey.self) }
            public init(from decoder: any Decoder) throws {}
            private enum NoKey: CodingKey {}
        }
    }

    public enum PendingRecordZoneChange: @unchecked Sendable {
        case saveRecord(CKRecord.ID)
        case deleteRecord(CKRecord.ID)
    }
    public enum PendingDatabaseChange: @unchecked Sendable {
        case saveZone(CKRecordZone)
        case deleteZone(CKRecordZone.ID)
    }
    public enum SyncReason: Sendable { case scheduled, manual }
}

extension CKSyncEngine.PendingRecordZoneChange: Hashable, CustomStringConvertible {
    public var description: String { switch self { case .saveRecord(let id): "saveRecord(\(id))"; case .deleteRecord(let id): "deleteRecord(\(id))" } }
    public static func == (a: Self, b: Self) -> Bool {
        switch (a, b) { case (.saveRecord(let x), .saveRecord(let y)), (.deleteRecord(let x), .deleteRecord(let y)): x == y; default: false }
    }
    public func hash(into hasher: inout Hasher) {
        switch self { case .saveRecord(let id): hasher.combine(0); hasher.combine(id); case .deleteRecord(let id): hasher.combine(1); hasher.combine(id) }
    }
}
extension CKSyncEngine.PendingDatabaseChange: Hashable, CustomStringConvertible {
    public var description: String { switch self { case .saveZone(let zone): "saveZone(\(zone.zoneID))"; case .deleteZone(let id): "deleteZone(\(id))" } }
    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) { case (.saveZone(let x), .saveZone(let y)): x.zoneID == y.zoneID; case (.deleteZone(let x), .deleteZone(let y)): x == y; default: false }
    }
    public func hash(into hasher: inout Hasher) {
        switch self { case .saveZone(let zone): hasher.combine(0); hasher.combine(zone.zoneID); case .deleteZone(let id): hasher.combine(1); hasher.combine(id) }
    }
}

public protocol CKSyncEngineDelegate: AnyObject, Sendable {
    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async
    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch?
    func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions
}
extension CKSyncEngineDelegate {
    public func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions { context.options }
}

extension CKSyncEngine {
    public struct RecordZoneChangeBatch: @unchecked Sendable {
        public var recordsToSave: [CKRecord]
        public var recordIDsToDelete: [CKRecord.ID]
        public var atomicByZone: Bool
        public init?(pendingChanges: [PendingRecordZoneChange], recordProvider: @Sendable (CKRecord.ID) async -> CKRecord?) async {
            var save: [CKRecord] = [], delete: [CKRecord.ID] = []
            for change in pendingChanges {
                switch change {
                case .saveRecord(let id): if let record = await recordProvider(id) { save.append(record) }
                case .deleteRecord(let id): delete.append(id)
                }
            }
            if save.isEmpty && delete.isEmpty { return nil }
            recordsToSave = save; recordIDsToDelete = delete; atomicByZone = false
        }
        public init(recordsToSave: [CKRecord] = [], recordIDsToDelete: [CKRecord.ID] = [], atomicByZone: Bool = false) {
            self.recordsToSave = recordsToSave; self.recordIDsToDelete = recordIDsToDelete; self.atomicByZone = atomicByZone
        }
    }

    public struct FetchChangesOptions: @unchecked Sendable {
        public enum Scope: @unchecked Sendable {
            case all
            case allExcluding([CKRecordZone.ID])
            case zoneIDs([CKRecordZone.ID])
            public func contains(_ zoneID: CKRecordZone.ID) -> Bool {
                switch self { case .all: true; case .allExcluding(let ids): !ids.contains(zoneID); case .zoneIDs(let ids): ids.contains(zoneID) }
            }
        }
        public var scope: Scope
        public var operationGroup: CKOperationGroup
        public var prioritizedZoneIDs: [CKRecordZone.ID] = []
        public init(scope: Scope = .all, operationGroup: CKOperationGroup? = nil) { self.scope = scope; self.operationGroup = operationGroup ?? CKOperationGroup() }
    }
    public struct FetchChangesContext: @unchecked Sendable {
        public let reason: SyncReason
        public let options: FetchChangesOptions
    }

    public struct SendChangesOptions: @unchecked Sendable {
        public enum Scope: @unchecked Sendable {
            case all
            case allExcluding([CKRecordZone.ID])
            case zoneIDs([CKRecordZone.ID])
            case recordIDs([CKRecord.ID])
            public func contains(_ recordID: CKRecord.ID) -> Bool {
                switch self {
                case .all: true
                case .allExcluding(let ids): !ids.contains(recordID.zoneID)
                case .zoneIDs(let ids): ids.contains(recordID.zoneID)
                case .recordIDs(let ids): ids.contains(recordID)
                }
            }
            public func contains(_ pendingChange: PendingRecordZoneChange) -> Bool {
                switch pendingChange { case .saveRecord(let id), .deleteRecord(let id): contains(id) }
            }
        }
        public var scope: Scope
        public var operationGroup: CKOperationGroup
        public init(scope: Scope = .all, operationGroup: CKOperationGroup? = nil) { self.scope = scope; self.operationGroup = operationGroup ?? CKOperationGroup() }
    }
    public struct SendChangesContext: @unchecked Sendable {
        public let reason: SyncReason
        public let options: SendChangesOptions
    }
}
extension CKSyncEngine.FetchChangesOptions.Scope: Equatable {}
extension CKSyncEngine.SendChangesOptions.Scope: Equatable {}
extension CKSyncEngine.FetchChangesOptions: CustomStringConvertible { public var description: String { "FetchChangesOptions(\(scope))" } }
extension CKSyncEngine.SendChangesOptions: CustomStringConvertible { public var description: String { "SendChangesOptions(\(scope))" } }
extension CKSyncEngine.FetchChangesContext: CustomStringConvertible { public var description: String { "FetchChangesContext(\(reason))" } }
extension CKSyncEngine.SendChangesContext: CustomStringConvertible { public var description: String { "SendChangesContext(\(reason))" } }
extension CKSyncEngine.Configuration: CustomStringConvertible { public var description: String { "Configuration(\(database))" } }
extension CKSyncEngine.RecordZoneChangeBatch: CustomStringConvertible {
    public var description: String { "RecordZoneChangeBatch(\(recordsToSave.count) to save, \(recordIDsToDelete.count) to delete)" }
}

extension CKSyncEngine {
    // None is ever sent. The app's switch over them needs the types.
    public enum Event: @unchecked Sendable {
        case stateUpdate(StateUpdate)
        case accountChange(AccountChange)
        case fetchedDatabaseChanges(FetchedDatabaseChanges)
        case fetchedRecordZoneChanges(FetchedRecordZoneChanges)
        case sentDatabaseChanges(SentDatabaseChanges)
        case sentRecordZoneChanges(SentRecordZoneChanges)
        case willFetchChanges(WillFetchChanges)
        case willFetchRecordZoneChanges(WillFetchRecordZoneChanges)
        case didFetchRecordZoneChanges(DidFetchRecordZoneChanges)
        case didFetchChanges(DidFetchChanges)
        case willSendChanges(WillSendChanges)
        case didSendChanges(DidSendChanges)

        public struct StateUpdate: Sendable { public let stateSerialization: State.Serialization }
        public struct AccountChange: @unchecked Sendable {
            public let changeType: ChangeType
            public enum ChangeType: @unchecked Sendable {
                case signIn(currentUser: CKRecord.ID)
                case signOut(previousUser: CKRecord.ID)
                case switchAccounts(previousUser: CKRecord.ID, currentUser: CKRecord.ID)
            }
        }
        public struct FetchedDatabaseChanges: @unchecked Sendable {
            public let modifications: [CKDatabase.DatabaseChange.Modification]
            public let deletions: [CKDatabase.DatabaseChange.Deletion]
        }
        public struct FetchedRecordZoneChanges: @unchecked Sendable {
            public let modifications: [CKDatabase.RecordZoneChange.Modification]
            public let deletions: [CKDatabase.RecordZoneChange.Deletion]
        }
        public struct SentDatabaseChanges: @unchecked Sendable {
            public let savedZones: [CKRecordZone]
            public let failedZoneSaves: [FailedZoneSave]
            public let deletedZoneIDs: [CKRecordZone.ID]
            public let failedZoneDeletes: [CKRecordZone.ID: CKError]
            public struct FailedZoneSave: @unchecked Sendable { public let zone: CKRecordZone; public let error: CKError }
        }
        public struct SentRecordZoneChanges: @unchecked Sendable {
            public let savedRecords: [CKRecord]
            public let failedRecordSaves: [FailedRecordSave]
            public let deletedRecordIDs: [CKRecord.ID]
            public let failedRecordDeletes: [CKRecord.ID: CKError]
            public struct FailedRecordSave: @unchecked Sendable { public let record: CKRecord; public let error: CKError }
        }
        public struct WillFetchChanges: Sendable { public let context: FetchChangesContext }
        public struct WillFetchRecordZoneChanges: @unchecked Sendable { public let zoneID: CKRecordZone.ID }
        public struct DidFetchRecordZoneChanges: @unchecked Sendable { public let zoneID: CKRecordZone.ID; public let error: CKError? }
        public struct DidFetchChanges: Sendable { public let context: FetchChangesContext }
        public struct WillSendChanges: Sendable { public let context: SendChangesContext }
        public struct DidSendChanges: Sendable { public let context: SendChangesContext }
    }
}
extension CKSyncEngine.Event.AccountChange.ChangeType: Equatable {}
extension CKSyncEngine.Event: CustomStringConvertible { public var description: String { "Event" } }
extension CKSyncEngine.Event.StateUpdate: CustomStringConvertible { public var description: String { "StateUpdate" } }
extension CKSyncEngine.Event.AccountChange: CustomStringConvertible { public var description: String { "AccountChange" } }
extension CKSyncEngine.Event.FetchedDatabaseChanges: CustomStringConvertible { public var description: String { "FetchedDatabaseChanges" } }
extension CKSyncEngine.Event.FetchedRecordZoneChanges: CustomStringConvertible { public var description: String { "FetchedRecordZoneChanges" } }
extension CKSyncEngine.Event.SentDatabaseChanges: CustomStringConvertible { public var description: String { "SentDatabaseChanges" } }
extension CKSyncEngine.Event.SentDatabaseChanges.FailedZoneSave: CustomStringConvertible { public var description: String { "FailedZoneSave" } }
extension CKSyncEngine.Event.SentRecordZoneChanges: CustomStringConvertible { public var description: String { "SentRecordZoneChanges" } }
extension CKSyncEngine.Event.SentRecordZoneChanges.FailedRecordSave: CustomStringConvertible { public var description: String { "FailedRecordSave" } }
extension CKSyncEngine.Event.WillFetchChanges: CustomStringConvertible { public var description: String { "WillFetchChanges" } }
extension CKSyncEngine.Event.WillFetchRecordZoneChanges: CustomStringConvertible { public var description: String { "WillFetchRecordZoneChanges" } }
extension CKSyncEngine.Event.DidFetchRecordZoneChanges: CustomStringConvertible { public var description: String { "DidFetchRecordZoneChanges" } }
extension CKSyncEngine.Event.DidFetchChanges: CustomStringConvertible { public var description: String { "DidFetchChanges" } }
extension CKSyncEngine.Event.WillSendChanges: CustomStringConvertible { public var description: String { "WillSendChanges" } }
extension CKSyncEngine.Event.DidSendChanges: CustomStringConvertible { public var description: String { "DidSendChanges" } }
