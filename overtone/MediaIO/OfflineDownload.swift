import Foundation
import OvertoneCore

enum OfflineDownload {
    static func run(reference: SourceItemRef, bindingRevision: Int64, library: Library, folder: URL,
                    session: URLSession = HTTPPolicy.session(),
                    resolve: @MainActor @Sendable () async throws -> URLRequest) async throws {
        defer { session.invalidateAndCancel() }
        do {
            try await download(reference: reference, bindingRevision: bindingRevision, library: library,
                               folder: folder, session: session, resolve: resolve)
        } catch PlaybackFailure.contentChanged {
            try Task.checkCancellation()
            try await download(reference: reference, bindingRevision: bindingRevision, library: library,
                               folder: folder, session: session, resolve: resolve)
        }
    }

    private static func download(reference: SourceItemRef, bindingRevision: Int64, library: Library, folder: URL, session: URLSession,
                                 resolve: @MainActor @Sendable () async throws -> URLRequest) async throws {
        let observed = try await library.downloadOrigin(for: reference)
        guard observed.bindingRevision == bindingRevision else { throw CancellationError() }
        try Task.checkCancellation()
        let request = try await resolve()
        try Task.checkCancellation()
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = UUID().uuidString
        let working = folder.appending(component: name + ".partial")
        let complete = folder.appending(component: name)
        guard manager.createFile(atPath: working.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        var committed = false
        var attemptedStage = false
        defer {
            if !committed {
                if attemptedStage { try? library.discardStagedDownload(complete) }
                try? manager.removeItem(at: working)
                try? manager.removeItem(at: complete)
            }
        }
        let block: Int64 = 512 * 1_024
        let first = try await RangeResponse.readWithRetry(0..<block, request: request, in: session)
        guard let etag = first.etag else {
            throw PlaybackFailure.unsupportedRepresentation
        }
        let file = try FileHandle(forWritingTo: working)
        try await write(file, first: first, block: block, etag: etag, request: request, session: session)
        try Task.checkCancellation()
        attemptedStage = true
        guard try await library.stageDownload(for: reference, working: working, destination: complete,
                                               length: first.total, etag: etag, observed: observed) else { return }
        try Task.checkCancellation()
        try manager.moveItem(at: working, to: complete)
        let replaced = try await library.finishDownload(complete)
        committed = true
        for path in replaced { try? manager.removeItem(at: folder.appending(component: path)) }
    }

    private static func write(_ file: FileHandle, first: RangeResponse, block: Int64, etag: String,
                              request: URLRequest, session: URLSession) async throws {
        do {
            try file.write(contentsOf: first.data)
            var position = Int64(first.data.count)
            while position < first.total {
                try Task.checkCancellation()
                let end = position + min(block, first.total - position)
                let next = try await RangeResponse.readWithRetry(position..<end, request: request, in: session,
                                                        revision: etag, total: first.total)
                try file.write(contentsOf: next.data)
                position = end
            }
            try file.synchronize()
            try file.close()
        } catch {
            try? file.close()
            throw error
        }
    }
}
