import Foundation
import GRDB
import OvertoneCore

enum LibraryCollectionKind: Hashable, Sendable {
    case albums, artists

    var keyColumn: String { self == .albums ? "album_group_key" : "artist_group_key" }
}

struct LibraryCollection: Identifiable, Sendable {
    enum Summary: Sendable {
        case album(UnifiedAlbum)
        case artist(UnifiedArtist)
    }

    let scope: LibraryQuery.Scope
    let source: String
    let summary: Summary

    var id: LibraryQuery.Scope { scope }
    var title: String {
        switch summary {
        case let .album(album): album.title
        case let .artist(artist): artist.name
        }
    }
    var subtitle: String {
        switch summary {
        case let .album(album): (album.albumArtists + [source]).joined(separator: " · ")
        case .artist: source
        }
    }
}

extension Library {
    static let updateCollectionKeysSQL = """
        UPDATE source_track SET
            artist_group_key = CASE WHEN trim(effective_artist) <> '' THEN
                coalesce(CASE WHEN effective_artist = json_extract(source_metadata_json, '$.artists[0]')
                              THEN 'provider:' || json_extract(provider_payload_json, '$.artistKey') END,
                         'name:' || lower(trim(effective_artist))) END,
            album_group_key = CASE WHEN trim(effective_album) <> '' THEN
                coalesce(CASE WHEN effective_album = json_extract(source_metadata_json, '$.album')
                              THEN 'provider:' || json_extract(provider_payload_json, '$.albumKey') END,
                         'tags:' || json_array(lower(trim(effective_album)),
                             CASE WHEN remote_namespace IN ('file','path') AND instr(remote_id, '/') > 0
                                  -- Trim all trailing non-slash characters to keep the parent path.
                                  THEN 'folder:' || rtrim(remote_id, replace(remote_id, '/', ''))
                                  ELSE 'artist:' || lower(trim(effective_artist)) END)) END
        """

    func collections(_ kind: LibraryCollectionKind, search: String, offset: Int) async throws -> [LibraryCollection] {
        let field = kind == .albums ? "effective_album" : "effective_artist"
        return try await pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT si.public_uuid AS source_id, si.display_name AS source_name, st.\(kind.keyColumn) AS key,
                    min(st.\(field)) AS title,
                    CASE WHEN min(st.effective_artist) = max(st.effective_artist) THEN min(st.effective_artist) END AS album_artist,
                    count(*) AS track_count
                FROM source_track st JOIN source_instance si ON si.id = st.source_instance_id
                WHERE si.is_deleted = 0 AND st.\(kind.keyColumn) IS NOT NULL AND st.availability <> 'missing'
                GROUP BY si.id, st.\(kind.keyColumn)
                HAVING instr(lower(title), lower(?)) > 0
                ORDER BY title COLLATE NOCASE, si.id, key
                LIMIT ? OFFSET ?
                """, arguments: [search.trimmingCharacters(in: .whitespacesAndNewlines), Self.pageSize, offset]).map { row in
                    let sourceID: UUID = row["source_id"]
                    let key: String = row["key"]
                    let title: String = row["title"]
                    let id = sourceID.uuidString + ":" + key
                    switch kind {
                    case .albums:
                        let artists = (row["album_artist"] as String?).flatMap { $0.isEmpty ? nil : [$0] } ?? []
                        return LibraryCollection(scope: .album(sourceID: sourceID, key: key), source: row["source_name"],
                            summary: .album(UnifiedAlbum(id: id, title: title, albumArtists: artists, trackCount: row["track_count"])))
                    case .artists:
                        return LibraryCollection(scope: .artist(sourceID: sourceID, key: key), source: row["source_name"],
                            summary: .artist(UnifiedArtist(id: id, name: title)))
                    }
                }
        }
    }
}
