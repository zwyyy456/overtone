import Foundation
import GRDB
import Testing
@testable import overtone

struct LibraryScanTests {
    @Test func deltaUsesCommittedCursorAndOnlyDeletesExplicitMembersOfItsScope() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        defer {
            try? library.pool.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let source = Source(id: UUID(), kind: .plex, name: "Fixture")
        try await library.save(source)

        func track(_ key: String) -> SourceTrackSnapshot {
            .init(reference: SourceItemRef(sourceID: source.id, namespace: "ratingKey", remoteID: key),
                  display: TrackSnapshot(title: key, artists: []), providerRevision: nil, metadataJSON: Data("{}".utf8))
        }

        let removed = track("1")
        let untouched = track("2")
        let otherSection = track("3")
        let inserted = track("4")
        let initialCursor = Data("committed".utf8)
        let intermediateCursor = Data("next page".utf8)
        let finalCursor = Data("final".utf8)
        let firstScope = "section:1"
        let secondScope = "section:2"
        for (scope, tracks) in [(firstScope, [removed, untouched]), (secondScope, [otherSection])] {
            try await library.scan(source, provider: ScanStub { _ in
                .init(items: tracks, explicitDeletions: [], nextCursor: initialCursor, completion: .completeFullScope)
            }, scopeKey: scope)
        }

        await #expect(throws: CancellationError.self) {
            try await library.scan(source, provider: ScanStub { request in
                if request.cursor == intermediateCursor { throw CancellationError() }
                #expect(request.cursor == initialCursor)
                return .init(items: [inserted], explicitDeletions: [], nextCursor: intermediateCursor,
                             completion: .morePages)
            }, scopeKey: firstScope, mode: .delta)
        }
        #expect(try await library.tracks().allSatisfy(\.available))

        try await library.scan(source, provider: ScanStub { request in
            #expect(request.scopeKey == firstScope)
            #expect(request.mode == .delta)
            #expect(request.cursor == initialCursor)
            return .init(items: [], explicitDeletions: [removed.reference, otherSection.reference],
                         nextCursor: finalCursor, completion: .completeDelta)
        }, scopeKey: firstScope, mode: .delta)

        let unavailable = try await library.tracks().filter { !$0.available }
        #expect(unavailable.map(\.reference) == [removed.reference])

        try await library.scan(source, provider: ScanStub { request in
            #expect(request.cursor == finalCursor)
            return .init(items: [], explicitDeletions: [], nextCursor: finalCursor, completion: .completeDelta)
        }, scopeKey: firstScope, mode: .delta)
        #expect(try await library.tracks().filter(\.available).count == 3)
    }

    @Test func failedSectionScanDoesNotReconcileSectionsThatDisappeared() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        defer {
            try? library.pool.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let source = Source(id: UUID(), kind: .plex, name: "Fixture")
        try await library.save(source)

        func scan(scopes: [String], brokenScope: String? = nil) async throws {
            try await library.scan(source, provider: ScanStub(scopes: scopes) { request in
                if request.scopeKey == brokenScope { throw LibraryError.invalidPage }
                let item = SourceTrackSnapshot(reference: SourceItemRef(sourceID: source.id, namespace: "ratingKey",
                                                                         remoteID: request.scopeKey),
                    display: TrackSnapshot(title: request.scopeKey, artists: []), providerRevision: nil,
                    metadataJSON: Data("{}".utf8))
                return .init(items: [item], explicitDeletions: [], nextCursor: nil, completion: .completeFullScope)
            })
        }

        try await scan(scopes: ["1", "2"])
        await #expect(throws: LibraryError.self) {
            try await scan(scopes: ["1"], brokenScope: "1")
        }

        func checkAvailability(_ expected: String) throws {
            try library.pool.read { db in
                let actual = try String.fetchOne(db, sql: "SELECT availability FROM source_track WHERE remote_id = '2'")
                #expect(actual == expected)
            }
        }

        try checkAvailability("available")
        try await scan(scopes: ["1"])
        try checkAvailability("suspected_missing")
        try await scan(scopes: ["1"])
        try checkAvailability("missing")
        try await scan(scopes: ["1", "2"])
        try checkAvailability("available")
    }

}

private struct ScanStub: MusicSourceProvider {
    var scopes = ["library"]
    let page: @Sendable (ScanRequest) throws -> ScanPage

    func scanScopes() async throws -> [String] { scopes }

    func capabilities(sourceID: UUID) async throws -> ProviderCapabilities { [] }

    func scanPage(_ request: ScanRequest) async throws -> ScanPage { try page(request) }

    func resolve(_ reference: SourceItemRef, purpose: ResolvePurpose) async throws -> PlaybackPlan {
        throw PlaybackFailure.unavailable(reference: reference)
    }
}
