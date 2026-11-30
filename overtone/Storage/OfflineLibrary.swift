import Foundation
import GRDB

extension Library {
    func cachedFile(for reference: SourceItemRef, in folder: URL) async throws -> URL? {
        let path = try await pool.read { db in
            try String.fetchOne(db, sql: """
                SELECT mc.complete_relative_path
                FROM media_cache mc JOIN asset_revision a ON a.id = mc.asset_revision_id
                JOIN source_track st ON st.id = a.source_track_id
                JOIN source_instance si ON si.id = st.source_instance_id
                WHERE si.public_uuid = ? AND st.remote_namespace = ? AND st.remote_id = ?
                  AND a.representation_key = 'original' AND a.is_current = 1 AND mc.state = 'ready'
                """, arguments: [reference.sourceID.uuidString, reference.namespace, reference.remoteID])
        }
        guard let path else { return nil }
        let file = folder.appending(component: path)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    func recordDownload(for reference: SourceItemRef, path: String, length: Int64, etag: String) async throws -> String? {
        try await pool.write { db in
            guard let track = try Int64.fetchOne(db, sql: """
                SELECT st.id FROM source_track st JOIN source_instance si ON si.id = st.source_instance_id
                WHERE si.public_uuid = ? AND st.remote_namespace = ? AND st.remote_id = ?
                """, arguments: [reference.sourceID.uuidString, reference.namespace, reference.remoteID])
            else { throw PlaybackFailure.unavailable(reference: reference) }
            let revision = "\(etag):\(length)"
            try db.execute(sql: """
                UPDATE asset_revision SET is_current = 0 WHERE source_track_id = ? AND representation_key = 'original'
                  AND is_current = 1 AND revision_key <> ?
                """, arguments: [track, revision])
            let asset = try Int64.fetchOne(db, sql: """
                INSERT INTO asset_revision(public_uuid,source_track_id,representation_key,revision_key,revision_trust,
                                           transport_kind,locator_json,etag,expected_length)
                VALUES (?,?,'original',?,'strong','byte_range','{}',?,?)
                ON CONFLICT(source_track_id,representation_key,revision_key) DO UPDATE SET is_current = 1
                RETURNING id
                """, arguments: [UUID().uuidString, track, revision, etag, length])!
            let oldPath = try String.fetchOne(db, sql: """
                SELECT complete_relative_path FROM media_cache WHERE asset_revision_id = ?
                """, arguments: [asset])
            try db.execute(sql: "UPDATE media_cache SET state = 'evicting' WHERE asset_revision_id = ?", arguments: [asset])
            try db.execute(sql: "DELETE FROM media_cache WHERE asset_revision_id = ?", arguments: [asset])
            try db.execute(sql: """
                INSERT INTO media_cache(asset_revision_id,state,working_relative_path,expected_length,is_pinned)
                VALUES (?,'verifying',?,?,1)
                """, arguments: [asset, path, length])
            let cache = db.lastInsertedRowID
            try db.execute(sql: """
                INSERT INTO cache_extent(cache_id,start_offset,end_offset,state) VALUES (?,0,?,'ready')
                """, arguments: [cache, length])
            try db.execute(sql: """
                UPDATE media_cache SET state = 'ready', content_verified = 1, complete_relative_path = ?,
                    downloaded_bytes = ? WHERE id = ?
                """, arguments: [path, length, cache])
            return oldPath
        }
    }

    func downloadedReferences() async throws -> Set<SourceItemRef> {
        try await pool.read { db in
            Set(try Row.fetchAll(db, sql: """
                SELECT si.public_uuid, st.remote_namespace, st.remote_id
                FROM media_cache mc JOIN asset_revision a ON a.id = mc.asset_revision_id
                JOIN source_track st ON st.id = a.source_track_id JOIN source_instance si ON si.id = st.source_instance_id
                WHERE a.is_current = 1 AND mc.state = 'ready'
                """).map { SourceItemRef(sourceID: $0["public_uuid"], namespace: $0["remote_namespace"], remoteID: $0["remote_id"]) })
        }
    }

    func removeDownloads(for reference: SourceItemRef) async throws -> [String] {
        try await pool.write { db in
            let ids = try Row.fetchAll(db, sql: """
                SELECT mc.id, mc.complete_relative_path
                FROM media_cache mc JOIN asset_revision a ON a.id = mc.asset_revision_id
                JOIN source_track st ON st.id = a.source_track_id JOIN source_instance si ON si.id = st.source_instance_id
                WHERE si.public_uuid = ? AND st.remote_namespace = ? AND st.remote_id = ?
                """, arguments: [reference.sourceID.uuidString, reference.namespace, reference.remoteID])
            for row in ids {
                let id: Int64 = row["id"]
                try db.execute(sql: "UPDATE media_cache SET state = 'evicting' WHERE id = ?", arguments: [id])
                try db.execute(sql: "DELETE FROM media_cache WHERE id = ?", arguments: [id])
            }
            return ids.compactMap { $0["complete_relative_path"] as String? }
        }
    }

    func removeUntrackedFiles(in folder: URL) throws {
        let manager = FileManager.default
        guard manager.fileExists(atPath: folder.path) else { return }
        let paths = try pool.read { db in
            Set(try String.fetchAll(db, sql: """
                SELECT complete_relative_path FROM media_cache WHERE state = 'ready'
                """))
        }
        for file in try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            if !paths.contains(file.lastPathComponent) {
                try manager.removeItem(at: file)
            }
        }
    }
}
