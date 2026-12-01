import Foundation
import GRDB
import OvertoneCore

struct PlaybackQueueState: Codable, Sendable {
    enum RepeatMode: String, Codable, CaseIterable, Sendable { case off, all, one }

    let entries: [QueueEntry]
    let shuffledOrder: [UUID]?
    let currentID: UUID?
    let position: Double
    let duration: Double
    let repeatMode: RepeatMode
}

extension Library {
    func playbackQueue() async throws -> PlaybackQueueState? {
        let data = try await pool.read { db in
            try Data.fetchOne(db, sql: "SELECT value FROM local_state WHERE scope = 'playback' AND state_key = 'queue'")
        }
        return try data.map { try JSONDecoder().decode(PlaybackQueueState.self, from: $0) }
    }

    func savePlaybackQueue(_ queue: PlaybackQueueState) async throws {
        let data = try JSONEncoder().encode(queue)
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO local_state(scope,state_key,value) VALUES ('playback','queue',?)
                ON CONFLICT(scope,state_key) DO UPDATE SET value = excluded.value
                """, arguments: [data])
        }
    }
}
