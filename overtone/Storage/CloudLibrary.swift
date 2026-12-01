import Foundation
import OvertoneCore
import GRDB

extension Library {
    func cloudPendingKeys() async throws -> [CloudKey] {
        try await pool.read(Self.pendingCloudKeys)
    }

    func observeCloudPendingKeys() -> AsyncValueObservation<[CloudKey]> {
        ValueObservation.tracking(Self.pendingCloudKeys)
            .removeDuplicates()
            .values(in: pool, bufferingPolicy: .bufferingNewest(1))
    }

    private static func pendingCloudKeys(_ db: Database) throws -> [CloudKey] {
        try Row.fetchAll(db, sql: """
            SELECT record_type,public_uuid FROM cloud_record_state
            WHERE local_revision > acknowledged_revision ORDER BY record_type,public_uuid
            """).map { CloudKey(CloudKey.Kind(rawValue: $0["record_type"])!, $0["public_uuid"]) }
    }

    func cloudPrepare(_ keys: [CloudKey]) async throws -> [CloudUpload] {
        try await pool.write { db in
            try keys.compactMap { key in
                let arguments: StatementArguments = [key.kind.rawValue, key.id.uuidString]
                guard let row = try Row.fetchOne(db, sql: """
                    SELECT local_revision,system_fields FROM cloud_record_state
                    WHERE record_type = ? AND public_uuid = ? AND local_revision > acknowledged_revision
                    """, arguments: arguments),
                    let record = try Self.cloudRecord(db, key: key) else { return nil }
                try db.execute(sql: """
                    UPDATE cloud_record_state SET inflight_revision = local_revision
                    WHERE record_type = ? AND public_uuid = ?
                    """, arguments: arguments)
                return CloudUpload(record: record, revision: row["local_revision"], systemFields: row["system_fields"])
            }
        }
    }

    func cloudAcknowledge(_ key: CloudKey, revision: Int64, systemFields: Data, modifiedAt: TimeInterval? = nil) async throws {
        try await pool.write { db in
            try db.execute(sql: """
                UPDATE cloud_record_state SET acknowledged_revision = ?,
                    system_fields = CASE WHEN server_modified_at IS NULL OR ? >= server_modified_at THEN ? ELSE system_fields END,
                    server_modified_at = CASE WHEN server_modified_at IS NULL OR ? >= server_modified_at THEN ? ELSE server_modified_at END,
                    inflight_revision = CASE WHEN inflight_revision = ? THEN NULL ELSE inflight_revision END
                WHERE record_type = ? AND public_uuid = ? AND acknowledged_revision < ?
                  AND ? <= local_revision AND ? <= inflight_revision
                """, arguments: [revision, modifiedAt, systemFields, modifiedAt, modifiedAt, revision,
                                 key.kind.rawValue, key.id.uuidString, revision, revision, revision])
        }
    }

    func cloudReceive(_ payload: CloudRecord, systemFields: Data?, modifiedAt: TimeInterval? = nil) async throws {
        try await pool.write { db in
            let key = payload.key
            let stamps = payload.stamps
            guard stamps.allSatisfy({ $0.counter >= 0 && $0.counter < Int64.max / 2 }) else { throw CloudStoreError.invalidRecord }
            let current = try Self.cloudRecord(db, key: key)
            let merged = try current?.merging(payload) ?? payload
            try Self.writeCloudRecord(db, merged, replacing: current)
            if let latest = stamps.map(\.counter).max() {
                try db.execute(sql: """
                    INSERT INTO local_state(scope,state_key,value) VALUES ('cloud','counter',CAST(? AS BLOB))
                    ON CONFLICT(scope,state_key) DO UPDATE SET value = CAST(max(CAST(value AS INTEGER), ?) AS BLOB)
                    """, arguments: [latest, latest])
            }
            if let systemFields {
                try db.execute(sql: """
                    INSERT INTO cloud_record_state(record_type,public_uuid,system_fields,server_modified_at) VALUES (?,?,?,?)
                    ON CONFLICT(record_type,public_uuid) DO UPDATE SET system_fields = excluded.system_fields,
                        server_modified_at = excluded.server_modified_at
                    WHERE cloud_record_state.server_modified_at IS NULL
                       OR excluded.server_modified_at >= cloud_record_state.server_modified_at
                    """, arguments: [key.kind.rawValue, key.id.uuidString, systemFields, modifiedAt])
                let acceptedServerFields = db.changesCount > 0
                if merged != payload {
                    // A changed merge needs a revision of its own, even while an older save is in flight.
                    try db.execute(sql: """
                        UPDATE cloud_record_state SET local_revision = local_revision + 1
                        WHERE record_type = ? AND public_uuid = ?
                          AND (? OR (? AND local_revision = acknowledged_revision))
                        """, arguments: [key.kind.rawValue, key.id.uuidString, merged != current, acceptedServerFields])
                }
            }
        }
    }

    func cloudSerialization() async throws -> Data? {
        try await pool.read { db in
            try Data.fetchOne(db, sql: "SELECT value FROM local_state WHERE scope = 'cloud' AND state_key = 'serialization'")
        }
    }

    func saveCloudSerialization(_ data: Data) async throws {
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO local_state(scope,state_key,value) VALUES ('cloud','serialization',?)
                ON CONFLICT(scope,state_key) DO UPDATE SET value = excluded.value
                """, arguments: [data])
        }
    }

    private static func cloudRecord(_ db: Database, key: CloudKey) throws -> CloudRecord? {
        let arguments: StatementArguments = [key.id.uuidString]
        switch key.kind {
        case .source:
            guard let row = try Row.fetchOne(db, sql: """
                SELECT provider_kind,display_name,field_versions_json,deleted_version_json
                FROM source_instance WHERE public_uuid = ?
                """, arguments: arguments)
            else { return nil }
            let versions = try cloudDecode([String: CloudStamp].self, row["field_versions_json"])
            return .source(.init(id: key.id, kind: SourceKind(rawValue: row["provider_kind"])!,
                name: .init(value: row["display_name"], version: versions["name"] ?? .legacy),
                deletion: try cloudDeletion(row)))
        case .asset:
            guard let row = try Row.fetchOne(db, sql: """
                SELECT source_public_uuid,remote_namespace,remote_id,display_snapshot_json,favorite,rating,
                       field_versions_json,user_overrides_json,deleted_version_json
                FROM user_asset WHERE public_uuid = ?
                """, arguments: arguments)
            else { return nil }
            let versions = try cloudDecode([String: CloudStamp].self, row["field_versions_json"])
            let snapshotJSON: String = row["display_snapshot_json"]
            let snapshot = try versions["snapshot"].map {
                let decoded = try cloudDecode(TrackSnapshot.self, snapshotJSON)
                return CloudField(value: decoded, version: $0)
            }
            let favorite: CloudField<Bool>? = versions["favorite"].map { .init(value: row["favorite"], version: $0) }
            let rating: CloudField<Int?>? = versions["rating"].map { .init(value: row["rating"], version: $0) }
            let overrides = try cloudDecode([String: CloudTextOverride].self, row["user_overrides_json"])
            return .asset(.init(id: key.id, reference: cloudReference(row), snapshot: snapshot,
                                favorite: favorite, rating: rating, overrides: overrides, deletion: try cloudDeletion(row)))
        case .playlist:
            guard let row = try Row.fetchOne(db, sql: """
                SELECT title,description,is_placeholder,field_versions_json,deleted_version_json
                FROM playlist WHERE public_uuid = ?
                """, arguments: arguments)
            else { return nil }
            let versions = try cloudDecode([String: CloudStamp].self, row["field_versions_json"])
            let titleVersion = (row["is_placeholder"] as Bool) ? nil : versions["title"] ?? .legacy
            let title: CloudField<String>? = titleVersion.map { .init(value: row["title"], version: $0) }
            let description: CloudField<String>? = versions["description"].map { .init(value: row["description"], version: $0) }
            return .playlist(.init(id: key.id, title: title, description: description, deletion: try cloudDeletion(row)))
        case .item:
            guard let row = try Row.fetchOne(db, sql: """
                SELECT p.public_uuid AS playlist_uuid,ua.public_uuid AS asset_uuid,ua.source_public_uuid,
                       ua.remote_namespace,ua.remote_id,pi.display_snapshot_json,pi.order_key,
                       pi.move_version_json,pi.deleted_version_json
                FROM playlist_item pi JOIN playlist p ON p.id = pi.playlist_id
                JOIN user_asset ua ON ua.id = pi.user_asset_id WHERE pi.public_uuid = ?
                """, arguments: arguments)
            else { return nil }
            return .item(.init(id: key.id, playlistID: row["playlist_uuid"], assetID: row["asset_uuid"],
                reference: cloudReference(row), snapshot: try cloudDecode(TrackSnapshot.self, row["display_snapshot_json"]),
                position: .init(value: row["order_key"], version: try cloudDecode(CloudStamp.self, row["move_version_json"])),
                deletion: try cloudDeletion(row)))
        }
    }

    private static func writeCloudRecord(_ db: Database, _ record: CloudRecord, replacing current: CloudRecord?) throws {
        guard record != current else { return }
        switch record {
        case let .source(source):
            try db.execute(sql: """
                INSERT INTO source_instance (public_uuid,provider_kind,display_name,field_versions_json,is_deleted,deleted_version_json)
                VALUES (?,?,?,?,?,?)
                ON CONFLICT(public_uuid) DO UPDATE SET display_name = excluded.display_name,
                    field_versions_json = excluded.field_versions_json, is_deleted = excluded.is_deleted,
                    deleted_version_json = excluded.deleted_version_json
                """, arguments: [source.id.uuidString, source.kind.rawValue, source.name.value,
                                 try cloudJSON(["name": source.name.version]), source.deletion != nil,
                                 try source.deletion.map(cloudJSON)])
        case let .asset(asset):
            guard asset.rating?.value.map({ (1...5).contains($0) }) ?? true,
                  asset.overrides.keys.allSatisfy({ TrackTextField(rawValue: $0) != nil })
            else { throw CloudStoreError.invalidRecord }
            let rowID = try ensureCloudAsset(db, id: asset.id, reference: asset.reference, snapshot: asset.snapshot?.value)
            let versions: [String: CloudStamp] = [
                "snapshot": asset.snapshot?.version, "favorite": asset.favorite?.version, "rating": asset.rating?.version
            ].compactMapValues { $0 }
            try db.execute(sql: """
                UPDATE user_asset SET display_snapshot_json = coalesce(?, display_snapshot_json),
                    favorite = ?, rating = ?, field_versions_json = ?, user_overrides_json = ?,
                    is_deleted = ?, deleted_version_json = ? WHERE id = ?
                """, arguments: [try asset.snapshot.map { try cloudJSON($0.value) },
                                 asset.favorite?.value ?? false, asset.rating?.value,
                                 try cloudJSON(versions), try cloudJSON(asset.overrides),
                                 asset.deletion != nil, try asset.deletion.map(cloudJSON), rowID])
            let previous: CloudRecord.Asset?
            if case let .asset(old)? = current { previous = old } else { previous = nil }
            if (previous?.overrides ?? [:]) != asset.overrides || previous?.deletion != asset.deletion,
               let row = try Row.fetchOne(db, sql: """
                SELECT st.id, st.public_uuid, st.metadata_version, st.source_metadata_json, st.enrichment_json,
                       st.remote_namespace, CASE WHEN ua.is_deleted = 0 THEN ua.user_overrides_json END AS user_overrides_json
                FROM user_asset ua JOIN source_track st ON st.id = ua.resolved_source_track_id WHERE ua.id = ?
                """, arguments: [rowID]) {
                try refreshOverrideProjection(db, row: row)
            }
        case let .playlist(playlist):
            let versions = ["title": playlist.title?.version, "description": playlist.description?.version].compactMapValues { $0 }
            try db.execute(sql: """
                INSERT INTO playlist(public_uuid,title,description,is_placeholder,field_versions_json,is_deleted,deleted_version_json)
                VALUES (?,?,?,?,?,?,?)
                ON CONFLICT(public_uuid) DO UPDATE SET title = excluded.title, description = excluded.description,
                    is_placeholder = excluded.is_placeholder, field_versions_json = excluded.field_versions_json,
                    is_deleted = excluded.is_deleted, deleted_version_json = excluded.deleted_version_json
                """, arguments: [playlist.id.uuidString, playlist.title?.value ?? "Playlist",
                                 playlist.description?.value ?? "", playlist.title == nil, try cloudJSON(versions),
                                 playlist.deletion != nil, try playlist.deletion.map(cloudJSON)])
        case let .item(item):
            try db.execute(sql: """
                INSERT INTO playlist(public_uuid,title,is_placeholder) VALUES (?,'Playlist',1)
                ON CONFLICT(public_uuid) DO NOTHING
                """, arguments: [item.playlistID.uuidString])
            let asset = try ensureCloudAsset(db, id: item.assetID, reference: item.reference, snapshot: item.snapshot)
            try db.execute(sql: """
                INSERT INTO playlist_item(public_uuid,playlist_id,user_asset_id,display_snapshot_json,
                    order_key,move_version_json,is_deleted,deleted_version_json)
                SELECT ?,id,?,?,?,?,?,? FROM playlist WHERE public_uuid = ?
                ON CONFLICT(public_uuid) DO UPDATE SET order_key = excluded.order_key,
                    move_version_json = excluded.move_version_json, is_deleted = excluded.is_deleted,
                    deleted_version_json = excluded.deleted_version_json
                """, arguments: [item.id.uuidString, asset, try cloudJSON(item.snapshot), item.position.value,
                                 try cloudJSON(item.position.version), item.deletion != nil,
                                 try item.deletion.map(cloudJSON), item.playlistID.uuidString])
        }
    }

    private static func ensureCloudAsset(_ db: Database, id: UUID, reference: SourceItemRef, snapshot: TrackSnapshot?) throws -> Int64 {
        let source = reference.sourceID.uuidString
        let query: StatementArguments = [id.uuidString, source, reference.namespace, reference.remoteID]
        try db.execute(sql: """
            INSERT INTO user_asset(public_uuid,source_public_uuid,remote_namespace,remote_id,
                resolved_source_track_id,display_snapshot_json)
            VALUES (?,?,?,?,(SELECT st.id FROM source_track st JOIN source_instance si ON si.id = st.source_instance_id
                WHERE si.public_uuid = ? AND remote_namespace = ? AND remote_id = ?),?)
            ON CONFLICT DO NOTHING
            """, arguments: query + [source, reference.namespace, reference.remoteID, try snapshot.map(cloudJSON) ?? "{}"])
        guard let rowID = try Int64.fetchOne(db, sql: """
            SELECT id FROM user_asset WHERE public_uuid = ? AND source_public_uuid = ? AND remote_namespace = ? AND remote_id = ?
            """, arguments: query) else { throw CloudStoreError.invalidRecord }
        return rowID
    }

    private static func cloudReference(_ row: Row) -> SourceItemRef {
        SourceItemRef(sourceID: row["source_public_uuid"], namespace: row["remote_namespace"], remoteID: row["remote_id"])
    }

    private static func cloudDeletion(_ row: Row) throws -> CloudStamp? {
        try (row["deleted_version_json"] as String?).map { try cloudDecode(CloudStamp.self, $0) }
    }

    private static func cloudDecode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    private static func cloudJSON<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }
}
