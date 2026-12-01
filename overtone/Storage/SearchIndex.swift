import Foundation
import GRDB

enum SearchAnalysis {
    static let version = 2

    private static let artistAliases = [
        "单依纯": "shan yi chun shanyichun syc yichun shan",
        "單依純": "shan yi chun shanyichun syc yichun shan",
        "曾轶可": "zeng yi ke zengyike zyk yico tseng",
        "曾軼可": "zeng yi ke zengyike zyk yico tseng"
    ]

    static func matchPattern(_ search: String) -> String {
        terms(in: search).map { term in
            let prefix = "\"\(term)\"*"
            guard term.count > 1, term.allSatisfy(isHan) else { return prefix }
            let phrase = bigrams(term).joined(separator: " ")
            return "({title artist album} : \(prefix) OR han_terms : \"\(phrase)\")"
        }.joined(separator: " AND ")
    }

    static func terms(in search: String) -> [Substring] {
        search.split { !$0.isLetter && !$0.isNumber }
    }

    static func hanTerms(_ fields: [String]) -> String {
        fields.flatMap { field in
            hanWords(field).flatMap { word in word.map(String.init) + bigrams(word) }
        }.joined(separator: " ")
    }

    static func pinyin(_ fields: [String], artist: String) -> (terms: String, initials: String, aliases: String) {
        var terms: [String] = []
        var initials: [String] = []
        for field in fields {
            for word in hanWords(field) {
                let syllables = (String(word).applyingTransform(.mandarinToLatin, reverse: false) ?? "")
                    .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).split(separator: " ")
                terms.append(syllables.joined(separator: " "))
                terms.append(syllables.joined())
                initials.append(String(syllables.compactMap(\.first)))
            }
        }
        let aliases = hanWords(artist).compactMap { artistAliases[String($0)] }.joined(separator: " ")
        return (terms.joined(separator: " "), initials.joined(separator: " "), aliases)
    }

    private static func hanWords(_ field: String) -> [Substring] {
        field.split { !isHan($0) }
    }

    private static func isHan(_ character: Character) -> Bool {
        character.unicodeScalars.contains { $0.properties.isIdeographic }
    }

    private static func bigrams(_ word: Substring) -> [String] {
        zip(word, word.dropFirst()).map { String($0) + String($1) }
    }
}

extension Library {
    struct SearchIndexInput: FetchableRecord, Sendable, Equatable {
        let rowID: Int64
        let uuid: String
        let metadataVersion: Int
        let analyzerVersion: Int
        let title: String
        let artist: String
        let album: String

        init(row: Row) {
            rowID = row["source_track_id"]
            uuid = row["source_track_uuid"]
            metadataVersion = row["metadata_version"]
            analyzerVersion = row["analyzer_version"]
            title = row["title"]
            artist = row["artist"]
            album = row["album"]
        }
    }

    func observeSearchIndex() -> AsyncValueObservation<[SearchIndexInput]> {
        ValueObservation.tracking { db in
            try SearchIndexInput.fetchAll(db, sql: """
                SELECT source_track_id, source_track_uuid, metadata_version, analyzer_version, title, artist, album
                FROM search_document WHERE analyzer_version < ?
                ORDER BY analyzer_version, source_track_id LIMIT 64
                """, arguments: [SearchAnalysis.version])
        }
        .removeDuplicates()
        .values(in: pool, bufferingPolicy: .bufferingNewest(1))
    }

    @concurrent func enhanceSearchIndex(_ batch: [SearchIndexInput]) async throws -> Bool {
        let analyzed = try batch.map { input in
            try Task.checkCancellation()
            return (input, SearchAnalysis.pinyin([input.title, input.artist, input.album], artist: input.artist))
        }
        return try await pool.write { db in
            try Task.checkCancellation()
            var changed = false
            for (input, index) in analyzed {
                try db.execute(sql: """
                    UPDATE search_document SET pinyin_terms = ?, initials = ?, aliases = ?, analyzer_version = ?
                    WHERE source_track_id = ? AND source_track_uuid = ? AND metadata_version = ? AND analyzer_version = ?
                          AND EXISTS (SELECT 1 FROM source_track WHERE id = ? AND public_uuid = ? AND metadata_version = ?)
                    """, arguments: [index.terms, index.initials, index.aliases, SearchAnalysis.version,
                                     input.rowID, input.uuid, input.metadataVersion, input.analyzerVersion,
                                     input.rowID, input.uuid, input.metadataVersion])
                if db.changesCount > 0 {
                    try db.execute(sql: "UPDATE source_track SET analyzer_version = ? WHERE id = ?",
                                   arguments: [SearchAnalysis.version, input.rowID])
                    changed = true
                }
            }
            return changed
        }
    }
}
