import CloudKit
import Foundation
import GRDB
import OSLog

actor CloudLibrarySync: CKSyncEngineDelegate {
    private let library: Library
    private let container: CKContainer
    private let account: CKRecord.ID
    private let zoneID = CKRecordZone.ID(zoneName: "OvertoneLibrary", ownerName: CKCurrentUserDefaultName)
    private let onLibraryChange: @Sendable () async -> Void
    private let onAccountChange: @Sendable (CloudLibrarySync) async -> Void
    private let logger = Logger(subsystem: "tech.hyperseek.overtone", category: "cloud")
    private var engine: CKSyncEngine?
    private var outbox: Task<Void, Never>?
    private var stopped = false

    init(library: Library, container: CKContainer, account: CKRecord.ID,
         onLibraryChange: @escaping @Sendable () async -> Void,
         onAccountChange: @escaping @Sendable (CloudLibrarySync) async -> Void) {
        self.library = library
        self.container = container
        self.account = account
        self.onLibraryChange = onLibraryChange
        self.onAccountChange = onAccountChange
    }

    func start() async throws -> Bool {
        guard !stopped, try await container.userRecordID() == account else { return false }
        let serialization = try await library.cloudSerialization().map {
            try JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0)
        }
        guard !stopped else { return false }
        let configuration = CKSyncEngine.Configuration(database: container.privateCloudDatabase,
                                                       stateSerialization: serialization, delegate: self)
        let engine = CKSyncEngine(configuration)
        self.engine = engine
        if serialization == nil {
            engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
        }
        let pending = try await library.cloudPendingKeys()
        guard self.engine === engine else { return false }
        register(pending)
        let changes = library.observeCloudPendingKeys()
        outbox = Task { [weak self] in
            do {
                for try await keys in changes { await self?.register(keys) }
            } catch is CancellationError {
            } catch {
                await self?.stopForStorageFailure(error)
            }
        }
        return true
    }

    var isRunning: Bool { engine != nil }

    func stop() async {
        stopped = true
        guard let engine else { return }
        self.engine = nil
        outbox?.cancel()
        outbox = nil
        await engine.cancelOperations()
    }

    private func register(_ keys: [CloudKey]) {
        guard let engine else { return }
        let existing = Set(engine.state.pendingRecordZoneChanges)
        let changes = keys.map { CKSyncEngine.PendingRecordZoneChange.saveRecord(recordID(for: $0)) }
            .filter { !existing.contains($0) }
        if !changes.isEmpty { engine.state.add(pendingRecordZoneChanges: changes) }
    }

    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext,
                                   syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard engine === syncEngine,
              (try? await container.userRecordID()) == account, engine === syncEngine else { return nil }
        let changes = syncEngine.state.pendingRecordZoneChanges
            .filter { context.options.scope.contains($0) }
        let keys: [CloudKey] = changes.compactMap {
            guard case let .saveRecord(id) = $0, id.zoneID == zoneID else { return nil }
            return CloudKey(name: id.recordName)
        }
        do {
            for start in stride(from: 0, to: keys.count, by: 150) {
                let batch = Array(keys[start..<min(start + 150, keys.count)])
                var uploads = try await library.cloudPrepare(batch)
                guard engine === syncEngine else { return nil }
                let present = Set(uploads.map(\.record.key))
                let clean = batch.filter { !present.contains($0) }
                if !clean.isEmpty {
                    syncEngine.state.remove(pendingRecordZoneChanges: clean.map { .saveRecord(recordID(for: $0)) })
                    // An edit may have arrived while the old registration was still present.
                    let edited = try await library.cloudPrepare(clean)
                    guard engine === syncEngine else { return nil }
                    register(edited.map(\.record.key))
                    uploads += edited
                }
                guard !uploads.isEmpty else { continue }
                return CKSyncEngine.RecordZoneChangeBatch(recordsToSave: try uploads.map {
                    try CloudRecordCodec.make($0, zoneID: zoneID)
                })
            }
            return nil
        } catch {
            stopForStorageFailure(error)
            return nil
        }
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard engine === syncEngine else { return }
        do {
            switch event {
            case let .stateUpdate(state):
                try await library.saveCloudSerialization(JSONEncoder().encode(state.stateSerialization))
            case let .accountChange(change):
                switch change.changeType {
                case let .signIn(currentUser) where currentUser == account: break
                default:
                    suspend(syncEngine)
                    Task { await onAccountChange(self) }
                }
            case let .fetchedRecordZoneChanges(changes):
                guard (try? await container.userRecordID()) == account else {
                    if engine === syncEngine {
                        suspend(syncEngine)
                        Task { await onAccountChange(self) }
                    }
                    return
                }
                guard engine === syncEngine else { return }
                var changed = false
                for modification in changes.modifications {
                    guard engine === syncEngine else { return }
                    changed = try await receive(modification.record) || changed
                }
                if changed, engine === syncEngine { await onLibraryChange() }
            case let .sentRecordZoneChanges(changes):
                guard (try? await container.userRecordID()) == account, engine === syncEngine else { return }
                let savedKeys = try await acknowledge(changes.savedRecords)
                var retryKeys = savedKeys
                var changed = false
                for failure in changes.failedRecordSaves where failure.error.code == .serverRecordChanged {
                    guard engine === syncEngine else { return }
                    if let server = failure.error.userInfo[CKRecordChangedErrorServerRecordKey] as? CKRecord,
                       server.recordID == failure.record.recordID,
                       let serverTag = server.recordChangeTag, serverTag != failure.record.recordChangeTag,
                       try await receive(server), let key = CloudKey(name: server.recordID.recordName) {
                        retryKeys.insert(key)
                        changed = true
                    }
                }
                if changed, engine === syncEngine { await onLibraryChange() }
                let pending = try await library.cloudPendingKeys()
                guard engine === syncEngine else { return }
                register(pending.filter { retryKeys.contains($0) })
            default:
                break
            }
        } catch {
            stopForStorageFailure(error)
        }
    }

    func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext,
                                 syncEngine: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions {
        var options = context.options
        options.scope = .zoneIDs(engine === syncEngine ? [zoneID] : [])
        return options
    }

    private func receive(_ record: CKRecord) async throws -> Bool {
        let payload: CloudRecord
        do {
            guard let decoded = try CloudRecordCodec.payload(record, zoneID: zoneID) else { return false }
            payload = decoded
        } catch {
            logger.warning("Ignoring an unsupported iCloud record format.")
            return false
        }
        try await library.cloudReceive(payload, systemFields: CloudRecordCodec.systemFields(record),
                                       modifiedAt: record.modificationDate?.timeIntervalSince1970)
        return true
    }

    private func acknowledge(_ records: [CKRecord]) async throws -> Set<CloudKey> {
        var keys: Set<CloudKey> = []
        for record in records where record.recordID.zoneID == zoneID && record.recordType == CloudRecordCodec.type {
            guard let key = CloudKey(name: record.recordID.recordName),
                  let revision = (record["revision"] as? NSNumber)?.int64Value else { continue }
            try await library.cloudAcknowledge(key, revision: revision, systemFields: CloudRecordCodec.systemFields(record),
                                               modifiedAt: record.modificationDate?.timeIntervalSince1970)
            keys.insert(key)
        }
        return keys
    }

    private func recordID(for key: CloudKey) -> CKRecord.ID {
        CKRecord.ID(recordName: key.name, zoneID: zoneID)
    }

    private func stopForStorageFailure(_ error: any Error) {
        logger.error("iCloud synchronization stopped after a local write failure (\((error as NSError).code)).")
        if let engine { suspend(engine) }
    }

    private func suspend(_ engine: CKSyncEngine) {
        stopped = true
        self.engine = nil
        outbox?.cancel()
        outbox = nil
        Task { await engine.cancelOperations() }
    }
}
