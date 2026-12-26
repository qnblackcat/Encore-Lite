// Compiled with the SDK's CKSyncEngine, as Rex is, and run with shims/newer/SyncEngine.swift.
import CloudKit

private final class Delegate: CKSyncEngineDelegate {
    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        switch event {
        case .stateUpdate(let update): _ = update.stateSerialization
        case .accountChange(let change): if case .signIn(let user) = change.changeType { print(user) }
        case .fetchedRecordZoneChanges(let changes): print(changes.modifications.count, changes.deletions.count)
        case .sentRecordZoneChanges(let changes): print(changes.savedRecords.count, changes.failedRecordSaves.first?.error as Any)
        default: preconditionFailure("no event is ever sent")
        }
    }
    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pending) { CKRecord(recordType: "Note", recordID: $0) }
    }
}

@main struct SyncEngine {
    static func main() async throws {
        let zone = CKRecordZone(zoneName: "Notes"), first = CKRecord.ID(recordName: "1", zoneID: zone.zoneID), second = CKRecord.ID(recordName: "2", zoneID: zone.zoneID)
        // A real database needs an iCloud entitlement. The engine only keeps it.
        let database = unsafeBitCast(NSObject(), to: CKDatabase.self), delegate = Delegate()
        let saved = try JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: Data("{\"from\":\"iOS 17\"}".utf8))
        var configuration = CKSyncEngine.Configuration(database: database, stateSerialization: saved, delegate: delegate)
        precondition(configuration.automaticallySync && configuration.subscriptionID == nil && configuration.stateSerialization != nil)
        configuration.automaticallySync = false
        precondition(!configuration.automaticallySync && configuration.delegate === delegate)

        let engine = CKSyncEngine(configuration)
        precondition(engine.database === database && engine.state.pendingDatabaseChanges.isEmpty)
        engine.state.add(pendingDatabaseChanges: [.saveZone(zone), .deleteZone(zone.zoneID)])
        engine.state.add(pendingRecordZoneChanges: [.saveRecord(first), .deleteRecord(second), .saveRecord(first)].reversed())
        engine.state.add(pendingRecordZoneChanges: [.saveRecord(first)])
        precondition(engine.state.pendingDatabaseChanges.count == 2)
        precondition(engine.state.pendingRecordZoneChanges.last == .saveRecord(first) && engine.state.pendingRecordZoneChanges.contains(.deleteRecord(second)))
        engine.state.remove(pendingRecordZoneChanges: [.deleteRecord(second)])
        precondition(Set(engine.state.pendingRecordZoneChanges) == [.saveRecord(first)])
        engine.state.hasPendingUntrackedChanges = true
        precondition(engine.state.hasPendingUntrackedChanges && engine.state.zoneIDsWithUnfetchedServerChanges.isEmpty)
        _ = try JSONEncoder().encode(saved)

        let batch = await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: engine.state.pendingRecordZoneChanges) { CKRecord(recordType: "Note", recordID: $0) }
        precondition(batch?.recordsToSave.first?.recordID == first && batch?.recordIDsToDelete.isEmpty == true && batch?.atomicByZone == false)
        let nothing = await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: []) { _ in nil }
        precondition(nothing == nil)
        let options = CKSyncEngine.SendChangesOptions(scope: .recordIDs([first]))
        precondition(options.scope.contains(first) && !options.scope.contains(second) && options.scope.contains(.saveRecord(first)))
        precondition(CKSyncEngine.FetchChangesOptions().scope == .all && CKSyncEngine.FetchChangesOptions(scope: .allExcluding([zone.zoneID])).scope.contains(zone.zoneID) == false)

        for attempt in 0..<2 {
            do { if attempt == 0 { try await engine.fetchChanges() } else { try await engine.sendChanges(options) }; preconditionFailure("nothing can be synced here") }
            catch let error as CKError { precondition(error.code == .networkUnavailable) }
        }
        await engine.cancelOperations()
        print("Sync engine passed")
    }
}
