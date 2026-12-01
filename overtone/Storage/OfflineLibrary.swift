import Foundation
import OvertoneCore
import GRDB

extension Library {
    struct DownloadOrigin: Sendable {
        let bindingRevision: Int64
        let etag: String?
        let plexRevision: String?
    }

    private struct OfflineFile: FetchableRecord, Sendable {
        let reference: SourceItemRef
        let path: String
        let length: Int64

        init(row: Row) {
            reference = SourceItemRef(sourceID: row["source_uuid"], namespace: row["remote_namespace"], remoteID: row["remote_id"])
            path = row["complete_relative_path"]
            length = row["expected_length"]
        }

        func verifiedURL(in folder: URL) -> URL? {
            let file = folder.appending(component: path)
            return Library.hasCompleteFile(file, length: length) ? file : nil
        }
    }

    private static let offlineFilesSQL = """
        SELECT si.public_uuid AS source_uuid, st.remote_namespace, st.remote_id,
               mc.complete_relative_path, mc.expected_length
        FROM media_cache mc JOIN asset_revision a ON a.id = mc.asset_revision_id
        JOIN source_track st ON st.id = a.source_track_id
        JOIN source_instance si ON si.id = st.source_instance_id
        WHERE si.is_deleted = 0 AND a.representation_key = 'original' AND a.is_current = 1 AND mc.state = 'ready'
        """

    private static let downloadOriginSQL = """
        SELECT st.id, sb.binding_revision, json_extract(st.provider_payload_json, '$.etag') AS etag,
            json_extract(st.provider_payload_json, '$.plexRevision') AS plex_revision
        FROM source_track st JOIN source_instance si ON si.id = st.source_instance_id
        JOIN source_binding sb ON sb.source_instance_id = si.id
        WHERE si.public_uuid = ? AND st.remote_namespace = ? AND st.remote_id = ? AND si.is_deleted = 0
        """

    func cachedFile(for reference: SourceItemRef, in folder: URL) async throws -> URL? {
        let entry = try await pool.read { db in
            try OfflineFile.fetchOne(db, sql: Self.offlineFilesSQL + """
                 AND si.public_uuid = ? AND st.remote_namespace = ? AND st.remote_id = ?
                """, arguments: [reference.sourceID.uuidString, reference.namespace, reference.remoteID])
        }
        return entry?.verifiedURL(in: folder)
    }

    func downloadOrigin(for reference: SourceItemRef) async throws -> DownloadOrigin {
        try await pool.read { db in
            guard let row = try Row.fetchOne(db, sql: Self.downloadOriginSQL,
                                             arguments: [reference.sourceID.uuidString, reference.namespace, reference.remoteID])
            else { throw PlaybackFailure.unavailable(reference: reference) }
            return DownloadOrigin(bindingRevision: row["binding_revision"], etag: HTTPPolicy.strongETag(row["etag"]),
                                  plexRevision: row["plex_revision"])
        }
    }

    func stageDownload(for reference: SourceItemRef, working: URL, destination: URL, length: Int64,
                       etag: String, observed: DownloadOrigin) async throws -> Bool {
        guard HTTPPolicy.strongETag(etag) != nil, Self.hasCompleteFile(working, length: length)
        else { throw LibraryError.invalidResponse }
        let result = try await pool.write { db -> (staged: Bool, replaced: String?) in
            try Task.checkCancellation()
            guard let row = try Row.fetchOne(db, sql: Self.downloadOriginSQL,
                                             arguments: [reference.sourceID.uuidString, reference.namespace, reference.remoteID])
            else { throw PlaybackFailure.unavailable(reference: reference) }
            let scannedETag = HTTPPolicy.strongETag(row["etag"])
            guard (row["binding_revision"] as Int64) == observed.bindingRevision,
                  (row["plex_revision"] as String?) == observed.plexRevision,
                  scannedETag == observed.etag || scannedETag == etag else { throw PlaybackFailure.contentChanged }
            let track: Int64 = row["id"]
            let revision = [observed.plexRevision, etag, String(length)].compactMap { $0 }.joined(separator: ":")
            let asset = try Int64.fetchOne(db, sql: """
                INSERT INTO asset_revision(public_uuid,source_track_id,representation_key,revision_key,revision_trust,
                                           transport_kind,locator_json,etag,expected_length,is_current)
                VALUES (?,?,'original',?,'strong','byte_range',
                        json_object('observedETag',?,'plexRevision',?,'bindingRevision',?),?,?,0)
                ON CONFLICT(source_track_id,representation_key,revision_key) DO UPDATE SET locator_json = excluded.locator_json
                RETURNING id
                """, arguments: [UUID().uuidString, track, revision, observed.etag, observed.plexRevision,
                                 observed.bindingRevision, etag, length])!
            var replaced: String?
            if let existing = try Row.fetchOne(db, sql: """
                SELECT mc.id, mc.complete_relative_path, a.is_current AND mc.state = 'ready' AS usable
                FROM media_cache mc JOIN asset_revision a ON a.id = mc.asset_revision_id WHERE a.id = ?
                """, arguments: [asset]) {
                if (existing["usable"] as Bool), let path: String = existing["complete_relative_path"],
                   Self.hasCompleteFile(destination.deletingLastPathComponent().appending(component: path), length: length) {
                    return (false, nil)
                }
                replaced = try Self.evictCacheRows([existing], from: db).first
            }
            try db.execute(sql: """
                INSERT INTO media_cache(asset_revision_id,state,working_relative_path,complete_relative_path,
                    expected_length,downloaded_bytes,is_pinned,content_verified)
                VALUES (?,'verifying',?,?,?,?,1,1)
                """, arguments: [asset, working.lastPathComponent, destination.lastPathComponent, length, length])
            try db.execute(sql: """
                INSERT INTO cache_extent(cache_id,start_offset,end_offset,state) VALUES (?,0,?,'ready')
                """, arguments: [db.lastInsertedRowID, length])
            return (true, replaced)
        }
        if let path = result.replaced, path != destination.lastPathComponent {
            let obsolete = destination.deletingLastPathComponent().appending(component: path)
            try? FileManager.default.removeItem(at: obsolete)
        }
        return result.staged
    }

    private static let stagedDownloadsSQL = """
        SELECT mc.id, mc.expected_length, mc.complete_relative_path, a.id AS asset_id, st.id AS track_id,
            sb.binding_revision, json_extract(a.locator_json, '$.bindingRevision') AS observed_binding_revision,
            a.etag, json_extract(a.locator_json, '$.observedETag') AS observed_etag,
            json_extract(st.provider_payload_json, '$.etag') AS scanned_etag,
            json_extract(a.locator_json, '$.plexRevision') AS observed_plex_revision,
            json_extract(st.provider_payload_json, '$.plexRevision') AS scanned_plex_revision
        FROM media_cache mc JOIN asset_revision a ON a.id = mc.asset_revision_id
        JOIN source_track st ON st.id = a.source_track_id JOIN source_instance si ON si.id = st.source_instance_id
        JOIN source_binding sb ON sb.source_instance_id = si.id
        WHERE mc.state = 'verifying' AND mc.content_verified = 1 AND si.is_deleted = 0
            AND a.representation_key = 'original' AND mc.complete_relative_path IS NOT NULL
        """

    func finishDownload(_ file: URL) async throws -> [String] {
        try await pool.write { db in
            try Task.checkCancellation()
            guard let row = try Row.fetchOne(db, sql: Self.stagedDownloadsSQL + " AND mc.complete_relative_path = ?",
                                             arguments: [file.lastPathComponent]),
                  Self.hasCompleteFile(file, length: row["expected_length"]) else { throw LibraryError.invalidResponse }
            return try Self.publishDownload(row, in: db)
        }
    }

    func discardStagedDownload(_ file: URL) throws {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM media_cache WHERE state = 'verifying' AND complete_relative_path = ?",
                           arguments: [file.lastPathComponent])
        }
    }

    private static func publishDownload(_ row: Row, in db: Database) throws -> [String] {
        let scannedETag = HTTPPolicy.strongETag(row["scanned_etag"])
        guard (row["binding_revision"] as Int64) == (row["observed_binding_revision"] as Int64?),
              (row["scanned_plex_revision"] as String?) == (row["observed_plex_revision"] as String?),
              scannedETag == (row["observed_etag"] as String?) || scannedETag == (row["etag"] as String?)
        else { throw PlaybackFailure.contentChanged }
        let cache: Int64 = row["id"]
        let asset: Int64 = row["asset_id"]
        let track: Int64 = row["track_id"]
        let previous = try Row.fetchAll(db, sql: """
            SELECT mc.id, mc.complete_relative_path FROM media_cache mc JOIN asset_revision a ON a.id = mc.asset_revision_id
            WHERE a.source_track_id = ? AND a.representation_key = 'original' AND mc.id <> ? AND mc.state <> 'verifying'
            """, arguments: [track, cache])
        let replaced = try evictCacheRows(previous, from: db)
        try db.execute(sql: """
            UPDATE asset_revision SET is_current = 0
            WHERE source_track_id = ? AND representation_key = 'original' AND is_current = 1 AND id <> ?
            """, arguments: [track, asset])
        try db.execute(sql: "UPDATE asset_revision SET is_current = 1 WHERE id = ?", arguments: [asset])
        try db.execute(sql: "UPDATE media_cache SET state = 'ready' WHERE id = ?", arguments: [cache])
        return replaced
    }

    @concurrent func downloadedReferences(in folder: URL) async throws -> Set<SourceItemRef> {
        let entries = try await pool.read { try OfflineFile.fetchAll($0, sql: Self.offlineFilesSQL) }
        return Set(entries.compactMap { $0.verifiedURL(in: folder) == nil ? nil : $0.reference })
    }

    func removeDownloads(for reference: SourceItemRef) async throws -> [String] {
        try await pool.write { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT mc.id, mc.complete_relative_path
                FROM media_cache mc JOIN asset_revision a ON a.id = mc.asset_revision_id
                JOIN source_track st ON st.id = a.source_track_id JOIN source_instance si ON si.id = st.source_instance_id
                WHERE si.public_uuid = ? AND st.remote_namespace = ? AND st.remote_id = ?
                """, arguments: [reference.sourceID.uuidString, reference.namespace, reference.remoteID])
            return try Self.evictCacheRows(rows, from: db)
        }
    }

    func removeDeletedSourceDownloads() async throws -> [String] {
        try await pool.write { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT mc.id, mc.complete_relative_path
                FROM media_cache mc JOIN asset_revision a ON a.id = mc.asset_revision_id
                JOIN source_track st ON st.id = a.source_track_id
                JOIN source_instance si ON si.id = st.source_instance_id
                WHERE si.is_deleted = 1
                """)
            return try Self.evictCacheRows(rows, from: db)
        }
    }

    @concurrent func reconcileOfflineFiles(in folder: URL) async throws {
        let manager = FileManager.default
        let validPaths = try await pool.write { db in
            for row in try Row.fetchAll(db, sql: Self.stagedDownloadsSQL + " ORDER BY mc.id") {
                let file = folder.appending(component: row["complete_relative_path"] as String)
                guard Self.hasCompleteFile(file, length: row["expected_length"]) else { continue }
                do { _ = try Self.publishDownload(row, in: db) }
                catch PlaybackFailure.contentChanged { continue }
            }
            let entries = try OfflineFile.fetchAll(db, sql: Self.offlineFilesSQL)
            let validPaths = Set(entries.compactMap { $0.verifiedURL(in: folder)?.lastPathComponent })
            let keep = String(decoding: try JSONEncoder().encode(validPaths), as: UTF8.self)
            let stale = try Row.fetchAll(db, sql: """
                SELECT id, complete_relative_path FROM media_cache
                WHERE complete_relative_path IS NULL OR complete_relative_path NOT IN (SELECT value FROM json_each(?))
                """, arguments: [keep])
            _ = try Self.evictCacheRows(stale, from: db)
            return validPaths
        }
        guard manager.fileExists(atPath: folder.path) else { return }
        for file in try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            if !validPaths.contains(file.lastPathComponent) { try manager.removeItem(at: file) }
        }
    }

    private static func hasCompleteFile(_ file: URL, length: Int64) -> Bool {
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize else { return false }
        return length > 0 && size == length
    }

    private static func evictCacheRows(_ rows: [Row], from db: Database) throws -> [String] {
        for row in rows {
            let id: Int64 = row["id"]
            try db.execute(sql: "UPDATE media_cache SET state = 'evicting' WHERE id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM media_cache WHERE id = ?", arguments: [id])
        }
        return rows.compactMap { $0["complete_relative_path"] as String? }
    }
}
