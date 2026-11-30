import Foundation

enum OfflineDownload {
    static func run(_ request: URLRequest, reference: SourceItemRef, library: Library, folder: URL,
                    session: URLSession = HTTPPolicy.session()) async throws {
        defer { session.invalidateAndCancel() }
        do {
            try await download(request, reference: reference, library: library, folder: folder, session: session)
        } catch PlaybackFailure.contentChanged {
            try Task.checkCancellation()
            try await download(request, reference: reference, library: library, folder: folder, session: session)
        }
    }

    private static func download(_ request: URLRequest, reference: SourceItemRef, library: Library, folder: URL,
                                 session: URLSession) async throws {
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = UUID().uuidString
        let working = folder.appending(component: name + ".partial")
        let complete = folder.appending(component: name)
        guard manager.createFile(atPath: working.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        var committed = false
        defer {
            if !committed {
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
        try manager.moveItem(at: working, to: complete)
        let replaced = try await library.recordDownload(for: reference, path: name, length: first.total, etag: etag)
        committed = true
        if let replaced { try? manager.removeItem(at: folder.appending(component: replaced)) }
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
