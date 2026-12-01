import Foundation
import Synchronization
import Testing
import OvertoneCore
@testable import overtone

struct MediaRequestsTests {
    @Test(.timeLimit(.minutes(1))) func concurrentReadersShareARevisionButKeepVariantsSeparate() async throws {
        let loads = Mutex(0)
        let requests = MediaRequests<Int>()
        let key = try identity()

        let results = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try await requests.load(key) {
                        let ordinal = loads.withLock { count in
                            count += 1
                            return count
                        }
                        try await Task.sleep(for: .milliseconds(100))
                        return ordinal
                    }
                }
            }
            group.addTask {
                try await requests.load(key, variant: "online") {
                    try await Task.sleep(for: .milliseconds(100))
                    return 9
                }
            }
            var values: [Int] = []
            for try await value in group { values.append(value) }
            return values
        }
        #expect(results.sorted() == Array(repeating: 1, count: 8) + [9])
    }

    @Test(.timeLimit(.minutes(1))) func cancellingTheLastReaderCancelsWorkAndAllowsTheSameKeyToRestart() async throws {
        let requests = MediaRequests<Int>()
        let key = try identity()
        let (started, start) = AsyncStream<Void>.makeStream()
        let (cancelled, cancel) = AsyncStream<Void>.makeStream()
        let caller = Task {
            try await requests.load(key) {
                try await withTaskCancellationHandler {
                    start.finish()
                    try await Task.sleep(for: .seconds(30))
                    return 1
                } onCancel: {
                    cancel.finish()
                }
            }
        }
        for await _ in started {}
        caller.cancel()
        await #expect(throws: CancellationError.self) { try await caller.value }
        for await _ in cancelled {}
        #expect(try await requests.load(key) { 2 } == 2)
    }

    private func identity() throws -> DerivedMediaIdentity {
        try DerivedMediaIdentity(reference: SourceItemRef(sourceID: UUID(), namespace: "path", remoteID: "test"),
                                 revision: "v1")
    }
}
