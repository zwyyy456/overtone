import Foundation
import GRDB

extension Library {
    func movePlaylistItem(_ item: UUID, within playlist: UUID, by offset: Int) async throws {
        try await pool.write { db in
            var rows = try Row.fetchAll(db, sql: """
                SELECT pi.public_uuid,pi.order_key FROM playlist_item pi JOIN playlist p ON p.id = pi.playlist_id
                WHERE p.public_uuid = ? AND p.is_deleted = 0 AND pi.is_deleted = 0
                ORDER BY pi.order_key,pi.public_uuid
                """, arguments: [playlist.uuidString])
            guard let start = rows.firstIndex(where: { ($0["public_uuid"] as UUID) == item }),
                  rows.indices.contains(start + offset), offset != 0 else { return }
            let end = start + offset
            let moved = rows.remove(at: start)
            rows.insert(moved, at: end)
            let left: String? = end > 0 ? rows[end - 1]["order_key"] : nil
            let right: String? = end + 1 < rows.count ? rows[end + 1]["order_key"] : nil
            let stamp = try Self.version(db)
            if let key = Self.orderKey(between: left, and: right) {
                try Self.writeOrder(db, id: item, key: key, stamp: stamp)
            } else {
                for (index, row) in rows.enumerated() {
                    let key = String(format: "%020lld", Int64(index + 1) * 1_024)
                    if key != (row["order_key"] as String) {
                        try Self.writeOrder(db, id: row["public_uuid"], key: key, stamp: stamp)
                    }
                }
            }
        }
    }

    private static func writeOrder(_ db: Database, id: UUID, key: String, stamp: String) throws {
        try db.execute(sql: "UPDATE playlist_item SET order_key = ?, move_version_json = ? WHERE public_uuid = ?",
                       arguments: [key, stamp, id.uuidString])
        try dirty(db, "playlist_item", id)
    }

    // Decimal keys have space between distinct non-adjacent prefixes. A tie can require a local re-spacing.
    static func orderKey(between left: String?, and right: String?) -> String? {
        let lower = Array((left ?? "").utf8)
        var upper = right.map { Array($0.utf8) }
        var result: [UInt8] = []
        while true {
            let index = result.count
            if let upper, index >= upper.count { return nil }
            let a = lower.indices.contains(index) ? lower[index] : 48
            let b = upper?[index] ?? 58
            guard (48...57).contains(a), (48...58).contains(b), b >= a else { return nil }
            if b - a > 1 {
                result.append(a + (b - a) / 2)
                let key = String(decoding: result, as: UTF8.self)
                guard left.map({ $0 < key }) != false, right.map({ key < $0 }) != false else { return nil }
                return key
            }
            result.append(a)
            if a < b { upper = nil }
        }
    }
}
