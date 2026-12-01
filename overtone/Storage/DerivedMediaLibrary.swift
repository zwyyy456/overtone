import Foundation
import OvertoneCore
import GRDB

struct DerivedMediaIdentity: Hashable, Sendable {
    enum Kind: String, Sendable { case waveform, lyrics, artwork }
    let owner: String
    let revision: String

    init(reference: SourceItemRef, revision: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        owner = try SourceItemRef.stableUUID(encoder.encode(reference)).uuidString
        self.revision = revision
    }
}

extension Library {
    func derived<Value: Decodable & Sendable>(_ type: Value.Type, identity: DerivedMediaIdentity,
                                              kind: DerivedMediaIdentity.Kind, variant: String = "") async throws -> Value? {
        try await pool.read { db in
            guard let json = try String.fetchOne(db, sql: """
                SELECT payload_json FROM derived_asset
                WHERE owner_key = ? AND owner_revision = ? AND kind = ? AND variant_key = ?
                  AND algorithm_version = 1 AND state IN ('ready','unavailable')
                  AND (retry_after_ms IS NULL OR retry_after_ms > ?)
                """, arguments: [identity.owner, identity.revision, kind.rawValue, variant, Self.mediaNow])
            else { return nil }
            return try JSONDecoder().decode(type, from: Data(json.utf8))
        }
    }

    func saveDerived<Value: Encodable & Sendable>(_ value: Value, identity: DerivedMediaIdentity,
                    kind: DerivedMediaIdentity.Kind, variant: String = "", negativeFor: TimeInterval? = nil,
                    file: String? = nil, hash: String? = nil) async throws {
        let json = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        let state = negativeFor == nil ? "ready" : "unavailable"
        let retry = negativeFor.map { Self.mediaNow + Int64($0 * 1_000) }
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO derived_asset(owner_key, owner_revision, kind, variant_key, state, content_hash,
                                          relative_path, payload_json, retry_after_ms, last_access_at_ms)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(owner_key, owner_revision, kind, variant_key, algorithm_version) DO UPDATE SET
                    state = excluded.state, content_hash = excluded.content_hash, relative_path = excluded.relative_path,
                    payload_json = excluded.payload_json, retry_after_ms = excluded.retry_after_ms,
                    last_access_at_ms = excluded.last_access_at_ms
                """, arguments: [identity.owner, identity.revision, kind.rawValue, variant, state, hash, file,
                                 json, retry, Self.mediaNow])
        }
    }

    func displayVersion(for reference: SourceItemRef) async throws -> (display: TrackSnapshot, revision: String)? {
        try await pool.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT st.public_uuid, st.metadata_version, st.effective_title, st.effective_artist, st.effective_album,
                       st.duration_ms, json_extract(st.provider_payload_json, '$.etag') AS etag,
                       json_extract(st.provider_payload_json, '$.updatedAt') AS provider_update,
                       json_extract(st.provider_payload_json, '$.plexRevision') AS plex_revision
                FROM source_track st JOIN source_instance si ON si.id = st.source_instance_id
                WHERE si.public_uuid = ? AND st.remote_namespace = ? AND st.remote_id = ?
                """, arguments: [reference.sourceID.uuidString, reference.namespace, reference.remoteID])
            else { return nil }
            let artist: String = row["effective_artist"]
            let title: String = row["effective_title"]
            let album: String = row["effective_album"]
            let duration = (row["duration_ms"] as Int64?).map { Double($0) / 1_000 }
            let version: Int = row["metadata_version"]
            let etag: String? = row["etag"]
            let providerUpdate: Int64? = row["provider_update"]
            let plexRevision: String? = row["plex_revision"]
            let trackID: String = row["public_uuid"]
            let display = TrackSnapshot(title: title, artists: artist.isEmpty ? [] : [artist],
                                        album: album.isEmpty ? nil : album, duration: duration)
            let revision = "\(trackID):\(version):\(etag ?? ""):\(providerUpdate ?? 0)"
            return (display, plexRevision.map { revision + ":" + $0 } ?? revision)
        }
    }

    private static var mediaNow: Int64 { Int64(Date().timeIntervalSince1970 * 1_000) }
}
