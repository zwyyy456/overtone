import Foundation
import GRDB

struct Source: Identifiable, Sendable {
    let id: UUID
    let kind: SourceKind
    let name: String
    var endpoint: URL? = nil
    var bookmark: Data? = nil
    var tagMode: WebDAVTagMode = .paths
    var isBound = true
    var credentialSpace: UUID? = nil
}

struct LibraryTrack: Identifiable, Sendable {
    let id: UUID
    let reference: SourceItemRef
    let display: TrackSnapshot
    let source: String
    let kind: SourceKind?
    let available: Bool
    let favorite: Bool
    var rating: Int? = nil
    var hasVersions = false

    var queueEntry: QueueEntry { QueueEntry(reference: reference, display: display) }
}

enum TrackTextField: String, CaseIterable, Identifiable {
    case title, artist, album
    var id: Self { self }
}

enum TrackTextChange {
    case set(String)
    case inherit
    case clear

    var storage: (String, String?) {
        switch self {
        case let .set(value): ("set", value)
        case .inherit: ("inherit", nil)
        case .clear: ("clear", nil)
        }
    }
}

struct Library: Sendable {
    static let pageSize = 500
    let pool: DatabasePool

    init(directory: URL, schema: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ddl = try String(contentsOf: schema, encoding: .utf8)
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.busyMode = .timeout(5)
        config.prepareDatabase { try $0.execute(sql: "PRAGMA synchronous = NORMAL") }
        pool = try DatabasePool(path: directory.appending(path: "library.sqlite").path, configuration: config)
        var migrator = DatabaseMigrator()
        migrator.registerMigration("library-v1") { try $0.execute(sql: ddl) }
        migrator.registerMigration("search-analysis-index") { db in
            try db.execute(sql: "CREATE INDEX search_document_analysis ON search_document(analyzer_version, source_track_id)")
        }
        try migrator.migrate(pool)
        try pool.write { db in
            try db.execute(sql: "UPDATE scan_run SET state = 'cancelled' WHERE state = 'running'")
        }
    }

    func sources() async throws -> [Source] {
        try await pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT public_uuid, provider_kind, display_name, endpoint_override, bookmark_data,
                    json_extract(local_config_json, '$.tagProbeBytes') AS tag_probe_bytes,
                    coalesce(binding_state IN ('ready','offline'), 0) AS is_bound
                FROM source_instance LEFT JOIN source_binding ON source_instance_id = source_instance.id
                WHERE is_deleted = 0 ORDER BY display_name, source_instance.id
                """).map { row in
                    Source(id: row["public_uuid"], kind: SourceKind(rawValue: row["provider_kind"])!,
                           name: row["display_name"], endpoint: (row["endpoint_override"] as String?).flatMap(URL.init(string:)),
                           bookmark: row["bookmark_data"],
                           tagMode: WebDAVTagMode(rawValue: (row["tag_probe_bytes"] as Int?) ?? 0) ?? .paths,
                           isBound: row["is_bound"])
                }
        }
    }

    func save(_ source: Source) async throws {
        try await pool.write { db in
            let existing = try Row.fetchOne(db, sql: "SELECT provider_kind,display_name,is_deleted FROM source_instance WHERE public_uuid = ?",
                                            arguments: [source.id.uuidString])
            if let existing, (existing["is_deleted"] as Bool) || (existing["provider_kind"] as String) != source.kind.rawValue {
                throw CloudStoreError.invalidRecord
            }
            if (existing?["display_name"] as String?) != source.name {
                let version = try Self.version(db)
                try db.execute(sql: """
                    INSERT INTO source_instance(public_uuid,provider_kind,display_name,field_versions_json)
                    VALUES (?,?,?,json_object('name',json(?)))
                    ON CONFLICT(public_uuid) DO UPDATE SET display_name = excluded.display_name,
                        field_versions_json = json_set(source_instance.field_versions_json,'$.name',json(?))
                    """, arguments: [source.id.uuidString, source.kind.rawValue, source.name, version, version])
                try Self.dirty(db, "source", source.id)
            }
            try db.execute(sql: """
                INSERT INTO source_binding(source_instance_id,endpoint_override,bookmark_data,binding_state,local_config_json)
                SELECT id, ?, ?, 'ready', json_object('tagProbeBytes',?) FROM source_instance WHERE public_uuid = ?
                ON CONFLICT(source_instance_id) DO UPDATE SET endpoint_override = excluded.endpoint_override,
                    bookmark_data = excluded.bookmark_data, binding_state = 'ready',
                    local_config_json = json_set(source_binding.local_config_json, '$.tagProbeBytes', ?)
                """, arguments: [source.endpoint?.absoluteString, source.bookmark, source.tagMode.rawValue,
                                 source.id.uuidString, source.tagMode.rawValue])
        }
    }

    func disconnectSource(_ id: UUID) async throws {
        try await pool.write { db in
            try db.execute(sql: """
                UPDATE source_binding SET binding_state = 'needs_authorization'
                WHERE source_instance_id = (SELECT id FROM source_instance WHERE public_uuid = ?)
                """, arguments: [id.uuidString])
        }
    }

    func removeSource(_ id: UUID) async throws {
        try await pool.write { db in
            let stamp = try Self.version(db)
            try db.execute(sql: """
                UPDATE source_instance SET is_deleted = 1, deleted_version_json = ?
                WHERE public_uuid = ? AND is_deleted = 0
                """, arguments: [stamp, id.uuidString])
            if db.changesCount > 0 { try Self.dirty(db, "source", id) }
        }
    }

    func scan(_ source: Source, provider: any MusicSourceProvider) async throws {
        let scopes = try await provider.scanScopes()
        for scope in scopes {
            try await scan(source, provider: provider, scopeKey: scope)
        }
        try Task.checkCancellation()
        let liveScopes = String(decoding: try JSONEncoder().encode(scopes), as: UTF8.self)
        try await pool.write { db in
            try Task.checkCancellation()
            try db.execute(sql: """
                UPDATE source_track SET missing_full_scans = missing_full_scans + 1,
                    availability = CASE WHEN missing_full_scans >= 1 THEN 'missing' ELSE 'suspected_missing' END
                WHERE availability <> 'missing' AND scan_scope_id IN (
                    SELECT scope.id
                    FROM scan_scope scope JOIN source_instance si ON si.id = scope.source_instance_id
                    WHERE si.public_uuid = ? AND scope.scope_key NOT IN (SELECT value FROM json_each(?))
                )
                """, arguments: [source.id.uuidString, liveScopes])
        }
    }

    func scan(_ source: Source, provider: any MusicSourceProvider,
              scopeKey: String, mode: ScanRequest.Mode = .full) async throws {
        let isFull = mode == .full
        let run = try await pool.write { db -> (scope: Int64, generation: Int64, id: Int64, cursor: Data?) in
            try db.execute(sql: """
                INSERT OR IGNORE INTO scan_scope(source_instance_id,scope_key)
                SELECT id, ? FROM source_instance WHERE public_uuid = ? AND is_deleted = 0
                """, arguments: [scopeKey, source.id.uuidString])
            guard let scope = try Row.fetchOne(db, sql: """
                SELECT scan_scope.id, committed_cursor
                FROM scan_scope JOIN source_instance ON source_instance.id = source_instance_id
                WHERE public_uuid = ? AND scope_key = ? AND is_deleted = 0
                """, arguments: [source.id.uuidString, scopeKey]) else { throw LibraryError.invalidPage }
            let scopeID: Int64 = scope["id"]
            let generation = try Int64.fetchOne(db, sql: """
                SELECT coalesce(max(generation), 0) + 1 FROM scan_run WHERE scope_id = ?
                """, arguments: [scopeID])!
            try db.execute(sql: """
                INSERT INTO scan_run(public_uuid,scope_id,generation,scan_mode,state,started_at_ms)
                VALUES (?,?,?,?,'running',?)
                """, arguments: [UUID().uuidString, scopeID, generation, isFull ? "full" : "delta", Self.now])
            return (scopeID, generation, db.lastInsertedRowID, isFull ? nil : scope["committed_cursor"])
        }

        do {
            let capabilities = try await provider.capabilities(sourceID: source.id)
            var cursor = run.cursor
            while true {
                try Task.checkCancellation()
                let page = try await provider.scanPage(ScanRequest(
                    sourceID: source.id, scopeKey: scopeKey, mode: mode, cursor: cursor, limit: 128
                ))
                let terminal = page.completion == (isFull ? .completeFullScope : .completeDelta)
                guard terminal || (page.completion == .morePages && page.nextCursor != nil && page.nextCursor != cursor),
                      !isFull || page.explicitDeletions.isEmpty else { throw LibraryError.invalidPage }
                try Task.checkCancellation()
                try await pool.write { db in
                    for item in page.items {
                        guard item.reference.sourceID == source.id else { throw LibraryError.invalidPage }
                        try Self.index(db, item, scope: run.scope, generation: run.generation)
                    }
                    for deleted in page.explicitDeletions {
                        guard deleted.sourceID == source.id else { throw LibraryError.invalidPage }
                        try db.execute(sql: """
                            UPDATE source_track SET availability = 'missing'
                            WHERE scan_scope_id = ? AND remote_namespace = ? AND remote_id = ?
                            """, arguments: [run.scope, deleted.namespace, deleted.remoteID])
                    }
                    try db.execute(sql: """
                        UPDATE scan_run SET observed_count = observed_count + ?, resume_cursor = ? WHERE id = ?
                        """, arguments: [page.items.count, page.nextCursor, run.id])
                    guard terminal else { return }
                    try Task.checkCancellation()
                    if isFull {
                        try db.execute(sql: """
                            UPDATE source_track SET missing_full_scans = missing_full_scans + 1,
                                availability = CASE WHEN ? OR missing_full_scans >= 1
                                                    THEN 'missing' ELSE 'suspected_missing' END
                            WHERE scan_scope_id = ? AND last_seen_generation < ? AND availability <> 'missing'
                            """, arguments: [capabilities.contains(.authoritativeFullScan), run.scope, run.generation])
                    }
                    try db.execute(sql: """
                        UPDATE scan_scope SET committed_generation = ?, committed_cursor = ?,
                            last_full_success_at_ms = CASE WHEN ? THEN ? ELSE last_full_success_at_ms END
                        WHERE id = ?
                        """, arguments: [run.generation, page.nextCursor, isFull, Self.now, run.scope])
                    try db.execute(sql: """
                        UPDATE scan_run SET state = 'completed', finished_at_ms = ? WHERE id = ?
                        """, arguments: [Self.now, run.id])
                }
                if terminal { break }
                cursor = page.nextCursor
            }
        } catch {
            let state = (Task.isCancelled || error is CancellationError) ? "cancelled" : "failed"
            try finishScan(run.id, state: state)
            throw error
        }
    }

    private func finishScan(_ id: Int64, state: String) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE scan_run SET state = ?, finished_at_ms = ? WHERE id = ? AND state = 'running'",
                           arguments: [state, Self.now, id])
        }
    }

    func tracks(search: String = "", source: UUID? = nil, favorites: Bool = false, offset: Int = 0, foldVersions: Bool = false) async throws -> [LibraryTrack] {
        let pattern = SearchAnalysis.matchPattern(search)
        return try await pool.read { db in
            let fts = pattern.isEmpty ? "" : """
                JOIN search_document sd ON sd.source_track_id = st.id
                JOIN search_fts ON search_fts.rowid = sd.id
                """
            var conditions = ["si.is_deleted = 0"]
            var arguments: StatementArguments = []
            if !pattern.isEmpty {
                conditions.append("search_fts MATCH ?")
                arguments += [pattern]
            }
            if let source {
                conditions.append("si.public_uuid = ?")
                arguments += [source.uuidString]
            }
            if favorites { conditions.append("ua.favorite = 1 AND ua.is_deleted = 0") }
            if foldVersions {
                conditions.append("""
                    (lt.grouping_kind = 'independent' OR st.id = (
                        SELECT version.id
                        FROM source_track version JOIN source_instance vs ON vs.id = version.source_instance_id
                        LEFT JOIN source_binding vb ON vb.source_instance_id = vs.id
                        WHERE version.logical_track_id = lt.id AND vs.is_deleted = 0
                        ORDER BY (coalesce(vb.binding_state IN ('ready','offline')
                            AND version.availability IN ('available','suspected_missing'), 0)
                            OR EXISTS (SELECT 1 FROM asset_revision asset JOIN media_cache cache ON cache.asset_revision_id = asset.id
                                WHERE asset.source_track_id = version.id AND asset.representation_key = 'original'
                                    AND asset.is_current = 1 AND cache.state = 'ready')) DESC, version.id
                        LIMIT 1
                    ))
                    """)
            }
            let order = pattern.isEmpty ? "st.sort_title, st.id" : """
                (st.effective_title = ? COLLATE NOCASE) DESC,
                (? COLLATE NOCASE IN (st.effective_artist, st.effective_album)) DESC,
                bm25(search_fts, 10, 8, 6, 2, 4, 3, 1), st.sort_title, st.id
                """
            if !pattern.isEmpty {
                let exact = search.trimmingCharacters(in: .whitespacesAndNewlines)
                arguments += [exact, exact]
            }
            arguments += [Self.pageSize, offset]
            return try Row.fetchAll(db, sql: """
                SELECT st.public_uuid, si.public_uuid AS source_uuid, si.display_name, si.provider_kind,
                       st.remote_namespace, st.remote_id, st.effective_title, st.effective_artist,
                       st.effective_album, st.duration_ms, st.availability, coalesce(ua.favorite,0) AS favorite, ua.rating,
                       coalesce(sb.binding_state IN ('ready','offline'),0) AS is_bound,
                       EXISTS (
                           SELECT 1 FROM logical_track candidate
                           JOIN source_track version ON version.logical_track_id = candidate.id
                           JOIN source_instance vs ON vs.id = version.source_instance_id
                           WHERE (candidate.id = lt.id OR (candidate.match_key = lt.match_key
                               AND lt.match_key NOT LIKE ' %' AND candidate.grouping_kind = 'independent'))
                           AND vs.is_deleted = 0 AND version.id <> st.id
                           AND (candidate.id = lt.id OR version.source_instance_id <> st.source_instance_id)
                       ) AS has_versions
                FROM source_track st JOIN source_instance si ON si.id = st.source_instance_id
                JOIN logical_track lt ON lt.id = st.logical_track_id
                LEFT JOIN source_binding sb ON sb.source_instance_id = si.id
                LEFT JOIN user_asset ua ON ua.resolved_source_track_id = st.id AND ua.is_deleted = 0
                \(fts)
                WHERE \(conditions.joined(separator: " AND "))
                ORDER BY \(order) LIMIT ? OFFSET ?
                """, arguments: arguments).map { Self.track($0) }
        }
    }

    struct TrackVersion: Identifiable, Sendable {
        let track: LibraryTrack
        let grouped: Bool
        var id: UUID { track.id }
    }

    func versions(of track: LibraryTrack) async throws -> [TrackVersion] {
        try await pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT st.public_uuid, si.public_uuid AS source_uuid, si.display_name, si.provider_kind,
                       st.remote_namespace, st.remote_id, st.effective_title, st.effective_artist,
                       st.effective_album, st.duration_ms, st.availability, coalesce(ua.favorite, 0) AS favorite, ua.rating,
                       coalesce(sb.binding_state IN ('ready','offline'), 0) AS is_bound,
                       st.logical_track_id = anchor.logical_track_id AS grouped
                FROM source_track anchor JOIN logical_track origin ON origin.id = anchor.logical_track_id
                JOIN source_instance owner ON owner.id = anchor.source_instance_id AND owner.is_deleted = 0
                JOIN logical_track candidate ON candidate.id = origin.id OR (candidate.match_key = origin.match_key
                    AND origin.match_key NOT LIKE ' %' AND candidate.grouping_kind = 'independent')
                JOIN source_track st ON st.logical_track_id = candidate.id AND st.id <> anchor.id
                JOIN source_instance si ON si.id = st.source_instance_id
                LEFT JOIN source_binding sb ON sb.source_instance_id = si.id
                LEFT JOIN user_asset ua ON ua.resolved_source_track_id = st.id AND ua.is_deleted = 0
                WHERE anchor.public_uuid = ? AND si.is_deleted = 0
                    AND (candidate.id = origin.id OR st.source_instance_id <> anchor.source_instance_id)
                ORDER BY grouped DESC, si.display_name, st.id
                """, arguments: [track.id.uuidString]).map { TrackVersion(track: Self.track($0), grouped: $0["grouped"]) }
        }
    }

    func setVersionGrouping(_ version: LibraryTrack, with track: LibraryTrack, grouped: Bool) async throws {
        try await pool.write { db in
            let rows = try Row.fetchOne(db, sql: """
                SELECT anchor.logical_track_id AS origin, other.logical_track_id AS candidate,
                       origin.match_key AS origin_key, candidate.match_key AS candidate_key,
                       candidate.grouping_kind AS candidate_kind, other.source_metadata_json AS metadata,
                       other.enrichment_json, anchor.source_metadata_json AS anchor_metadata,
                       anchor.enrichment_json AS anchor_probe,
                       anchor.source_instance_id <> other.source_instance_id AS distinct_sources
                FROM source_track anchor JOIN logical_track origin ON origin.id = anchor.logical_track_id
                JOIN source_instance owner ON owner.id = anchor.source_instance_id AND owner.is_deleted = 0
                JOIN source_track other ON other.public_uuid = ? AND other.id <> anchor.id
                JOIN logical_track candidate ON candidate.id = other.logical_track_id
                JOIN source_instance source ON source.id = other.source_instance_id AND source.is_deleted = 0
                WHERE anchor.public_uuid = ?
                """, arguments: [version.id.uuidString, track.id.uuidString])
            guard let rows else { throw LibraryError.invalidPage }
            let origin: Int64 = rows["origin"]
            let candidate: Int64 = rows["candidate"]
            if grouped {
                guard origin != candidate, (rows["distinct_sources"] as Bool),
                      (rows["candidate_kind"] as String) == "independent",
                      let key: String = rows["origin_key"], !key.hasPrefix(" "),
                      key == (rows["candidate_key"] as String?) else { return }
                try db.execute(sql: "UPDATE source_track SET logical_track_id = ? WHERE public_uuid = ?",
                               arguments: [origin, version.id.uuidString])
                try db.execute(sql: "UPDATE logical_track SET grouping_kind = 'confirmed' WHERE id = ?", arguments: [origin])
                try db.execute(sql: "DELETE FROM logical_track WHERE id = ?", arguments: [candidate])
            } else {
                guard candidate == origin else { return }
                let metadata: String = rows["metadata"]
                let source = try JSONDecoder().decode(TrackSnapshot.self, from: Data(metadata.utf8))
                let display = try Self.taggedDisplay(source, probe: rows["enrichment_json"])
                try db.execute(sql: "INSERT INTO logical_track(public_uuid,match_key) VALUES (?,?)",
                               arguments: [UUID().uuidString, Self.matchKey(display)])
                try db.execute(sql: "UPDATE source_track SET logical_track_id = ? WHERE public_uuid = ?",
                               arguments: [db.lastInsertedRowID, version.id.uuidString])
                let anchorMetadata: String = rows["anchor_metadata"]
                let anchor = try JSONDecoder().decode(TrackSnapshot.self, from: Data(anchorMetadata.utf8))
                let remaining = try Self.taggedDisplay(anchor, probe: rows["anchor_probe"])
                try db.execute(sql: """
                    UPDATE logical_track SET grouping_kind = 'independent', match_key = ?
                    WHERE id = ? AND (SELECT count(*) FROM source_track WHERE logical_track_id = ?) = 1
                    """, arguments: [Self.matchKey(remaining), origin, origin])
            }
        }
    }

    func favorite(_ track: LibraryTrack, value: Bool) async throws {
        try await pool.write { db in
            let id = try Self.userAsset(db, track)
            let version = try Self.version(db)
            try db.execute(sql: """
                UPDATE user_asset SET favorite = ?, field_versions_json = json_set(field_versions_json,
                    '$.favorite', json(?)), updated_at_ms = ? WHERE public_uuid = ?
                """, arguments: [value, version, Self.now, id.uuidString])
            try Self.dirty(db, "user_asset", id)
        }
    }

    func rate(_ track: LibraryTrack, _ rating: Int?) async throws {
        try await pool.write { db in
            let id = try Self.userAsset(db, track)
            let version = try Self.version(db)
            try db.execute(sql: """
                UPDATE user_asset SET rating = ?, field_versions_json = json_set(field_versions_json,
                    '$.rating', json(?)), updated_at_ms = ? WHERE public_uuid = ?
                """, arguments: [rating, version, Self.now, id.uuidString])
            try Self.dirty(db, "user_asset", id)
        }
    }

    func setText(_ track: LibraryTrack, field: TrackTextField, change: TrackTextChange) async throws {
        try await pool.write { db in
            let id = try Self.userAsset(db, track)
            let version = try Self.version(db)
            let (mode, value) = change.storage
            try db.execute(sql: """
                UPDATE user_asset SET user_overrides_json = json_set(user_overrides_json, ?,
                    json_object('mode', ?, 'value', ?, 'version', json(?))), updated_at_ms = ?
                WHERE public_uuid = ?
                """, arguments: ["$." + field.rawValue, mode, value, version, Self.now, id.uuidString])
            try Self.dirty(db, "user_asset", id)
            guard let row = try Row.fetchOne(db, sql: """
                SELECT st.id, st.public_uuid, st.metadata_version, st.source_metadata_json, st.enrichment_json,
                       st.remote_namespace, ua.user_overrides_json
                FROM user_asset ua JOIN source_track st ON st.id = ua.resolved_source_track_id WHERE ua.public_uuid = ?
                """, arguments: [id.uuidString]) else { return }
            try Self.refreshOverrideProjection(db, row: row)

        }
    }

    func playlists() async throws -> [UnifiedPlaylist] {
        try await pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT p.public_uuid, p.title, count(pi.id) AS item_count FROM playlist p
                LEFT JOIN playlist_item pi ON pi.playlist_id = p.id AND pi.is_deleted = 0
                WHERE p.is_deleted = 0 GROUP BY p.id ORDER BY p.title, p.public_uuid
                """).map { UnifiedPlaylist(id: $0["public_uuid"], title: $0["title"], itemCount: $0["item_count"]) }
        }
    }

    func createPlaylist(_ title: String) async throws {
        try await pool.write { db in
            let id = UUID()
            let version = try Self.version(db)
            try db.execute(sql: """
                INSERT INTO playlist(public_uuid,title,field_versions_json,updated_at_ms)
                VALUES (?,?,json_object('title',json(?)),?)
                """, arguments: [id.uuidString, title, version, Self.now])
            try Self.dirty(db, "playlist", id)
        }
    }

    func add(_ track: LibraryTrack, to playlist: UUID) async throws {
        try await pool.write { db in
            let asset = try Self.userAsset(db, track)
            let id = UUID()
            let version = try Self.version(db)
            let snapshot = String(decoding: try JSONEncoder().encode(track.display), as: UTF8.self)
            let last = try String.fetchOne(db, sql: """
                SELECT max(pi.order_key) FROM playlist_item pi JOIN playlist p ON pi.playlist_id = p.id
                WHERE p.public_uuid = ? AND pi.is_deleted = 0
                """, arguments: [playlist.uuidString])
            let timestamp = String(format: "%020lld", Self.now)
            let position = last.flatMap { $0 >= timestamp ? Self.orderKey(between: $0, and: nil) : nil } ?? timestamp
            try db.execute(sql: """
                INSERT INTO playlist_item(public_uuid,playlist_id,user_asset_id,display_snapshot_json,
                    order_key,move_version_json,updated_at_ms)
                SELECT ?, p.id, ua.id, ?, ?, ?, ?
                FROM playlist p CROSS JOIN user_asset ua
                WHERE p.public_uuid = ? AND ua.public_uuid = ? AND p.is_deleted = 0
                """, arguments: [id.uuidString, snapshot, position, version, Self.now, playlist.uuidString, asset.uuidString])
            if db.changesCount > 0 { try Self.dirty(db, "playlist_item", id) }
        }
    }

    func playlistTracks(_ playlist: UUID) async throws -> [LibraryTrack] {
        try await pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT pi.public_uuid, ua.source_public_uuid AS source_uuid, ua.remote_namespace, ua.remote_id,
                    si.display_name, si.provider_kind, st.effective_title, st.effective_artist,
                    st.effective_album, st.duration_ms, st.availability, ua.favorite, ua.rating, pi.display_snapshot_json,
                    coalesce(sb.binding_state IN ('ready','offline'),0) AS is_bound,
                    CASE WHEN ua.is_deleted = 0 THEN ua.user_overrides_json END AS user_overrides_json
                FROM playlist_item pi JOIN playlist p ON p.id = pi.playlist_id
                JOIN user_asset ua ON ua.id = pi.user_asset_id
                LEFT JOIN source_track st ON st.id = ua.resolved_source_track_id
                LEFT JOIN source_instance si ON si.public_uuid = ua.source_public_uuid AND si.is_deleted = 0
                LEFT JOIN source_binding sb ON sb.source_instance_id = si.id
                WHERE p.public_uuid = ? AND p.is_deleted = 0 AND pi.is_deleted = 0
                ORDER BY pi.order_key, pi.public_uuid
                """, arguments: [playlist.uuidString]).map { row in
                    let json: String = row["display_snapshot_json"]
                    let snapshot = try JSONDecoder().decode(TrackSnapshot.self, from: Data(json.utf8))
                    let overlay = try Self.effective(snapshot, overrides: row["user_overrides_json"])
                    return Self.track(row, fallback: overlay)
                }
        }
    }

    func removePlaylist(_ id: UUID) async throws {
        try await pool.write { db in
            let version = try Self.version(db)
            try db.execute(sql: """
                UPDATE playlist SET is_deleted = 1, deleted_version_json = ?, updated_at_ms = ?
                WHERE public_uuid = ? AND is_deleted = 0
                """, arguments: [version, Self.now, id.uuidString])
            if db.changesCount > 0 { try Self.dirty(db, "playlist", id) }
        }
    }

    func removeItem(_ id: UUID) async throws {
        try await pool.write { db in
            let version = try Self.version(db)
            try db.execute(sql: """
                UPDATE playlist_item SET is_deleted = 1, deleted_version_json = ?, updated_at_ms = ?
                WHERE public_uuid = ? AND is_deleted = 0
                """, arguments: [version, Self.now, id.uuidString])
            if db.changesCount > 0 { try Self.dirty(db, "playlist_item", id) }
        }
    }

    private static var now: Int64 { Int64(Date.now.timeIntervalSince1970 * 1_000) }

    private static func track(_ row: Row, fallback: TrackSnapshot? = nil) -> LibraryTrack {
        let duration = (row["duration_ms"] as Int64?).map { Double($0) / 1_000 }
        let artist: String? = row["effective_artist"]
        let title: String? = row["effective_title"]
        let display = title.map {
            TrackSnapshot(title: $0, artists: artist.flatMap { $0.isEmpty ? nil : [$0] } ?? [],
                          album: row["effective_album"], duration: duration)
        } ?? fallback ?? TrackSnapshot(title: "Unknown track", artists: [])
        let kind = (row["provider_kind"] as String?).flatMap(SourceKind.init(rawValue:))
        return LibraryTrack(id: row["public_uuid"], reference: SourceItemRef(
            sourceID: row["source_uuid"], namespace: row["remote_namespace"], remoteID: row["remote_id"]
        ), display: display, source: (row["display_name"] as String?) ?? "Unavailable source", kind: kind,
           available: (row["is_bound"] as Bool) && kind != nil && (["available", "suspected_missing"].contains((row["availability"] as String?) ?? "")
               || (kind == .appleMusic && (row["remote_namespace"] as String) == "catalog")),
           favorite: row["favorite"], rating: row["rating"],
           hasVersions: row.hasColumn("has_versions") && (row["has_versions"] as Bool))
    }

    private static func matchKey(_ display: TrackSnapshot) -> String? {
        let artist = display.artists.joined(separator: ", ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !artist.isEmpty else { return nil }
        return "\(artist) \(display.title)".lowercased()
    }

    private static func updateMatchKey(_ db: Database, rowID: Int64, display: TrackSnapshot) throws {
        let key = matchKey(display)
        try db.execute(sql: """
            UPDATE logical_track SET match_key = ?
            WHERE grouping_kind = 'independent' AND match_key IS NOT ?
                AND id = (SELECT logical_track_id FROM source_track WHERE id = ?)
            """, arguments: [key, key, rowID])
    }

    private static func index(_ db: Database, _ item: SourceTrackSnapshot, scope: Int64, generation: Int64) throws {
        let ref = item.reference
        let display = item.display
        let artist = display.artists.joined(separator: ", ")
        let album = display.album ?? ""
        let duration = display.duration.flatMap { value in
            value >= 0 ? Int64(exactly: (value * 1_000).rounded(.towardZero)) : nil
        }
        let metadata = String(decoding: try JSONEncoder().encode(display), as: UTF8.self)
        let payload = String(decoding: item.metadataJSON, as: UTF8.self)
        let existing = try Row.fetchOne(db, sql: """
            SELECT st.id, st.public_uuid, st.metadata_version, st.source_metadata_json,
                   json_extract(st.provider_payload_json, '$.etag') AS etag, st.enrichment_json
            FROM source_track st JOIN source_instance si ON si.id = source_instance_id
            WHERE si.public_uuid = ? AND remote_namespace = ? AND remote_id = ?
            """, arguments: [ref.sourceID.uuidString, ref.namespace, ref.remoteID])

        let rowID: Int64
        let uuid: UUID
        let version: Int
        var tagged = display
        if let existing {
            rowID = existing["id"]
            uuid = existing["public_uuid"]
            let oldVersion: Int = existing["metadata_version"]
            let oldMetadata: String = existing["source_metadata_json"]
            let previous = try JSONDecoder().decode(TrackSnapshot.self, from: Data(oldMetadata.utf8))
            let changedRevision = ref.namespace == "path" && (existing["etag"] as String?) != item.providerRevision
            if ref.namespace == "path", !changedRevision {
                tagged = try Self.taggedDisplay(display, probe: existing["enrichment_json"])
            }
            version = oldVersion + (previous == display && !changedRevision ? 0 : 1)
            try db.execute(sql: """
                UPDATE source_track SET scan_scope_id = ?, last_seen_generation = ?, availability = 'available',
                    missing_full_scans = 0, source_metadata_json = ?, provider_payload_json = ?,
                    duration_ms = ?,
                    enrichment_json = CASE WHEN ? THEN '{}' ELSE enrichment_json END,
                    probe_after_ms = CASE WHEN ? THEN NULL ELSE probe_after_ms END WHERE id = ?
                """, arguments: [scope, generation, metadata, payload, duration, changedRevision, changedRevision, rowID])
            if let etag = HTTPPolicy.strongETag(item.providerRevision) {
                try db.execute(sql: """
                    UPDATE asset_revision SET is_current = 0 WHERE source_track_id = ?
                      AND representation_key = 'original' AND is_current = 1 AND etag <> ?
                    """, arguments: [rowID, etag])
            }
            try Self.updateMatchKey(db, rowID: rowID, display: tagged)
            if version == oldVersion { return }
        } else {
            try db.execute(sql: "INSERT INTO logical_track(public_uuid,match_key) VALUES (?,?)",
                           arguments: [UUID().uuidString, Self.matchKey(display)])
            let group = db.lastInsertedRowID
            uuid = UUID()
            version = 1
            rowID = try Int64.fetchOne(db, sql: """
                INSERT INTO source_track(public_uuid,source_instance_id,remote_namespace,remote_id,logical_track_id,
                    scan_scope_id,last_seen_generation,source_metadata_json,provider_payload_json,
                    effective_title,effective_artist,effective_album,sort_title,duration_ms)
                SELECT ?, id, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ? FROM source_instance WHERE public_uuid = ?
                RETURNING id
                """, arguments: [uuid.uuidString, ref.namespace, ref.remoteID, group, scope, generation, metadata, payload,
                                  display.title, artist, album, display.title.lowercased(), duration, ref.sourceID.uuidString])!
            try db.execute(sql: """
                UPDATE user_asset SET resolved_source_track_id = ?
                WHERE source_public_uuid = ? AND remote_namespace = ? AND remote_id = ?
                """, arguments: [rowID, ref.sourceID.uuidString, ref.namespace, ref.remoteID])
        }
        let overrides = try String.fetchOne(db, sql: """
            SELECT user_overrides_json FROM user_asset WHERE resolved_source_track_id = ? AND is_deleted = 0
            """, arguments: [rowID])
        try project(db, rowID: rowID, uuid: uuid, version: version, display: effective(tagged, overrides: overrides))
    }

    struct WebDAVProbeCandidate: Sendable {
        let rowID: Int64
        let reference: SourceItemRef
        let etag: String
    }

    func webDAVProbeCandidates(for sourceID: UUID, after rowID: Int64, budget: WebDAVTagMode) async throws -> [WebDAVProbeCandidate] {
        try await pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT st.id, st.remote_id, json_extract(st.provider_payload_json, '$.etag') AS etag
                FROM source_track st JOIN source_instance si ON si.id = st.source_instance_id
                WHERE si.public_uuid = ? AND st.remote_namespace = 'path' AND st.id > ?
                  AND st.availability = 'available'
                  AND (st.probe_after_ms IS NULL OR st.probe_after_ms <= ?)
                  AND (json_extract(st.enrichment_json, '$.contentRevision') IS NULL OR
                       (json_extract(st.enrichment_json, '$.reason') = 'budget' AND
                        coalesce(json_extract(st.enrichment_json, '$.payloadBudget'), 0) < ?))
                  AND json_extract(st.provider_payload_json, '$.etag') GLOB '"*"'
                  AND (lower(st.remote_id) GLOB '*.flac' OR lower(st.remote_id) GLOB '*.mp3'
                     OR lower(st.remote_id) GLOB '*.m4a' OR lower(st.remote_id) GLOB '*.aac')
                ORDER BY st.id LIMIT 32
                """, arguments: [sourceID.uuidString, rowID, Self.now, budget.rawValue]).compactMap { row in
                    guard let etag = HTTPPolicy.strongETag(row["etag"]) else { return nil }
                    return WebDAVProbeCandidate(rowID: row["id"], reference: SourceItemRef(
                        sourceID: sourceID, namespace: "path", remoteID: row["remote_id"]), etag: etag)
                }
        }
    }

    func webDAVPlaybackProbeCandidate(for reference: SourceItemRef, etag: String) async throws -> WebDAVProbeCandidate? {
        try await pool.read { db in
            try Int64.fetchOne(db, sql: """
                SELECT st.id FROM source_track st JOIN source_instance si ON si.id = st.source_instance_id
                WHERE si.public_uuid = ? AND st.remote_namespace = 'path' AND st.remote_id = ?
                  AND st.availability = 'available' AND st.enrichment_json = '{}'
                  AND json_extract(st.provider_payload_json, '$.etag') = ?
                """, arguments: [reference.sourceID.uuidString, reference.remoteID, etag]).map {
                    WebDAVProbeCandidate(rowID: $0, reference: reference, etag: etag)
                }
        }
    }

    func apply(_ result: MetadataProbeResult, to candidate: WebDAVProbeCandidate) async throws {
        try await pool.write { db in
            guard result.contentRevision == candidate.etag, let row = try Row.fetchOne(db, sql: """
                SELECT st.public_uuid, st.metadata_version, st.source_metadata_json, ua.user_overrides_json
                FROM source_track st JOIN source_instance si ON si.id = st.source_instance_id
                LEFT JOIN user_asset ua ON ua.resolved_source_track_id = st.id AND ua.is_deleted = 0
                WHERE st.id = ? AND si.public_uuid = ? AND st.remote_namespace = 'path'
                  AND st.remote_id = ? AND st.availability = 'available'
                  AND json_extract(st.provider_payload_json, '$.etag') = ?
                  AND (json_extract(st.enrichment_json, '$.contentRevision') IS NULL OR
                       (json_extract(st.enrichment_json, '$.reason') = 'budget' AND
                        coalesce(json_extract(st.enrichment_json, '$.payloadBudget'), 0) < ?))
                """, arguments: [candidate.rowID, candidate.reference.sourceID.uuidString,
                                 candidate.reference.remoteID, candidate.etag, result.payloadBudget ?? 0]) else { return }
            let probe = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
            let metadata: String = row["source_metadata_json"]
            let original = try JSONDecoder().decode(TrackSnapshot.self, from: Data(metadata.utf8))
            let tagged = try Self.taggedDisplay(original, probe: probe)
            let display = try Self.effective(tagged, overrides: row["user_overrides_json"])
            try db.execute(sql: "UPDATE source_track SET enrichment_json = ?, probe_after_ms = NULL WHERE id = ?",
                           arguments: [probe, candidate.rowID])
            try Self.updateMatchKey(db, rowID: candidate.rowID, display: tagged)
            try Self.project(db, rowID: candidate.rowID, uuid: row["public_uuid"],
                             version: (row["metadata_version"] as Int) + 1, display: display)
        }
    }

    func deferWebDAVProbe(_ candidate: WebDAVProbeCandidate) async throws {
        try await pool.write { db in
            try db.execute(sql: """
                UPDATE source_track SET probe_after_ms = ? WHERE id = ?
                  AND json_extract(provider_payload_json, '$.etag') = ?
                """, arguments: [Self.now + 15 * 60_000, candidate.rowID, candidate.etag])
        }
    }

    private static func taggedDisplay(_ path: TrackSnapshot, probe: String) throws -> TrackSnapshot {
        guard probe != "{}" else { return path }
        let result = try JSONDecoder().decode(MetadataProbeResult.self, from: Data(probe.utf8))
        let tags = try JSONDecoder().decode(ProbedTags.self, from: result.verifiedFieldsJSON)
        return tags.overlay(path)
    }

    static func refreshOverrideProjection(_ db: Database, row: Row) throws {
        let metadata: String = row["source_metadata_json"]
        let original = try JSONDecoder().decode(TrackSnapshot.self, from: Data(metadata.utf8))
        let tagged = (row["remote_namespace"] as String) == "path"
            ? try taggedDisplay(original, probe: row["enrichment_json"]) : original
        let display = try effective(tagged, overrides: row["user_overrides_json"])
        try project(db, rowID: row["id"], uuid: row["public_uuid"],
                    version: (row["metadata_version"] as Int) + 1, display: display)
    }

    private static func effective(_ source: TrackSnapshot, overrides: String?) throws -> TrackSnapshot {
        struct Field: Decodable {
            var mode: String
            var value: String?
        }
        guard let overrides else { return source }
        let fields = try JSONDecoder().decode([String: Field].self, from: Data(overrides.utf8))
        func value(_ field: TrackTextField, inherited: String?) -> String? {
            switch fields[field.rawValue]?.mode {
            case "set": fields[field.rawValue]?.value
            case "clear": nil
            default: inherited
            }
        }
        let artist = value(.artist, inherited: source.artists.joined(separator: ", "))
        return TrackSnapshot(title: value(.title, inherited: source.title) ?? source.title,
            artists: artist.flatMap { $0.isEmpty ? nil : [$0] } ?? [],
            album: value(.album, inherited: source.album), duration: source.duration)
    }

    private static func project(_ db: Database, rowID: Int64, uuid: UUID, version: Int, display: TrackSnapshot) throws {
        let artist = display.artists.joined(separator: ", ")
        let album = display.album ?? ""
        let han = SearchAnalysis.hanTerms([display.title, artist, album])
        try db.execute(sql: """
            INSERT INTO search_document(source_track_id,source_track_uuid,metadata_version,analyzer_version,
                title,artist,album,han_terms) VALUES (?,?,?,0,?,?,?,?)
            ON CONFLICT(source_track_id) DO UPDATE SET metadata_version = excluded.metadata_version,
                title = excluded.title, artist = excluded.artist, album = excluded.album, han_terms = excluded.han_terms,
                analyzer_version = 0, pinyin_terms = '', initials = '', aliases = ''
            """, arguments: [rowID, uuid.uuidString, version, display.title, artist, album, han])
        try db.execute(sql: """
            UPDATE source_track SET effective_title = ?, effective_artist = ?, effective_album = ?, sort_title = ?,
                metadata_version = ?, indexed_version = ?, analyzer_version = 0 WHERE id = ?
            """, arguments: [display.title, artist, album, display.title.lowercased(), version, version, rowID])
    }

    private static func userAsset(_ db: Database, _ track: LibraryTrack) throws -> UUID {
        let ref = track.reference
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let id = SourceItemRef.stableUUID(try encoder.encode(ref))
        let snapshot = String(decoding: try encoder.encode(track.display), as: UTF8.self)
        let stamp = try Self.version(db)
        try db.execute(sql: """
            INSERT INTO user_asset(public_uuid,source_public_uuid,remote_namespace,remote_id,
                resolved_source_track_id,display_snapshot_json,field_versions_json)
            VALUES (?,?,?,?,(SELECT st.id FROM source_track st JOIN source_instance si ON si.id = source_instance_id
                WHERE si.public_uuid = ? AND remote_namespace = ? AND remote_id = ?),?,json_object('snapshot',json(?)))
            ON CONFLICT(source_public_uuid,remote_namespace,remote_id) DO UPDATE SET
                resolved_source_track_id = excluded.resolved_source_track_id,
                display_snapshot_json = CASE WHEN json_type(user_asset.field_versions_json,'$.snapshot') IS NULL
                    THEN excluded.display_snapshot_json ELSE user_asset.display_snapshot_json END,
                field_versions_json = json_insert(user_asset.field_versions_json,'$.snapshot',json(?))
            """, arguments: [id.uuidString, ref.sourceID.uuidString, ref.namespace, ref.remoteID,
                             ref.sourceID.uuidString, ref.namespace, ref.remoteID, snapshot, stamp, stamp])
        return try UUID.fetchOne(db, sql: """
            SELECT public_uuid FROM user_asset WHERE source_public_uuid = ? AND remote_namespace = ? AND remote_id = ?
            """, arguments: [ref.sourceID.uuidString, ref.namespace, ref.remoteID])!
    }

    static func version(_ db: Database) throws -> String {
        let device = try String.fetchOne(db, sql: """
            SELECT CAST(value AS TEXT) FROM local_state WHERE scope = 'cloud' AND state_key = 'device'
            """) ?? UUID().uuidString
        try db.execute(sql: "INSERT OR IGNORE INTO local_state VALUES ('cloud','device',CAST(? AS BLOB),0)", arguments: [device])
        let counter = try Int64.fetchOne(db, sql: """
            INSERT INTO local_state VALUES ('cloud','counter',CAST(1 AS BLOB),0)
            ON CONFLICT(scope,state_key) DO UPDATE SET value = CAST(CAST(value AS INTEGER) + 1 AS BLOB)
            RETURNING CAST(value AS INTEGER)
            """)!
        return "{\"counter\":\(counter),\"device\":\"\(device)\"}"
    }

    static func dirty(_ db: Database, _ type: String, _ id: UUID) throws {
        try db.execute(sql: """
            INSERT INTO cloud_record_state(record_type,public_uuid,local_revision) VALUES (?,?,1)
            ON CONFLICT(record_type,public_uuid) DO UPDATE SET local_revision = local_revision + 1
            """, arguments: [type, id.uuidString])
    }
}

enum LibraryError: LocalizedError {
    case invalidPage, inaccessibleFolder, invalidEndpoint, unsupportedAudio, invalidResponse, credentials, musicAuthorization

    var errorDescription: String? {
        switch self {
        case .invalidPage: "The source returned an incomplete scan."
        case .inaccessibleFolder: "Choose the folder again to restore access."
        case .invalidEndpoint: "Enter a valid HTTP or HTTPS URL."
        case .unsupportedAudio: "This audio representation is unavailable."
        case .invalidResponse: "The server returned an unexpected response."
        case .credentials: "The source credentials could not be accessed."
        case .musicAuthorization: "Allow Music access in Settings to connect Apple Music."
        }
    }
}
