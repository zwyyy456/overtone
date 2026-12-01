import Foundation
import OvertoneCore
import Synchronization

// All FileHandle operations belong to the decoder queue.
final class LocalBytes: BlockingByteSource, @unchecked Sendable {
    let completeLength: Int64
    let url: URL
    private let handle: FileHandle
    private let root: URL
    private let accessing: Bool

    init(url: URL, root: URL) throws {
        let accessing = root.startAccessingSecurityScopedResource()
        do {
            handle = try FileHandle(forReadingFrom: url)
            completeLength = Int64(try handle.seekToEnd())
            self.url = url
            self.root = root
            self.accessing = accessing
        } catch {
            if accessing { root.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    deinit {
        if accessing { root.stopAccessingSecurityScopedResource() }
    }

    func read(at offset: Int64, count: Int) throws -> Data {
        try handle.seek(toOffset: UInt64(offset))
        return try handle.read(upToCount: count) ?? Data()
    }

    func cancel() {}
}

struct RangeResponse: Sendable {
    enum Failure: LocalizedError {
        case authenticationRequired, forbidden, busy(retryAfter: TimeInterval)

        var errorDescription: String? {
            switch self {
            case .authenticationRequired: "Reconnect the source to restore access."
            case .forbidden: "The source denied access to this file."
            case .busy: "The server is busy. Try again later."
            }
        }
    }

    let data: Data
    let total: Int64
    let etag: String?

    static func read(_ range: Range<Int64>, request: URLRequest, in session: URLSession,
                     revision: String? = nil, total: Int64? = nil,
                     checkStatus: (HTTPURLResponse) throws -> Void = { _ in }) async throws -> Self {
        if let revision, HTTPPolicy.strongETag(revision) == nil { throw PlaybackFailure.unsupportedRepresentation }
        var request = request
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(revision, forHTTPHeaderField: "If-Range")
        let (bytes, response) = try await session.bytes(for: request)
        do {
            guard let http = response as? HTTPURLResponse else { throw LibraryError.invalidResponse }
            try checkStatus(http)
            switch http.statusCode {
            case 401: throw Failure.authenticationRequired
            case 403: throw Failure.forbidden
            default: break
            }
            if let seconds = HTTPPolicy.busyDelay(for: http) { throw Failure.busy(retryAfter: seconds) }
            if revision != nil, [200, 412, 416].contains(http.statusCode) { throw PlaybackFailure.contentChanged }
            guard http.statusCode == 206,
                  let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
                  let values = parse(contentRange),
                  values.start == range.lowerBound, values.end == min(range.upperBound, values.total) - 1,
                  (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity"
            else { throw LibraryError.invalidResponse }
            let etag = HTTPPolicy.strongETag(http.value(forHTTPHeaderField: "ETag"))
            if let total, total != values.total { throw PlaybackFailure.contentChanged }
            if let revision, etag != revision { throw PlaybackFailure.contentChanged }
            let count = Int(values.end - values.start + 1)
            var data = Data(capacity: count)
            for try await byte in bytes {
                guard data.count < count else { throw LibraryError.invalidResponse }
                data.append(byte)
            }
            guard data.count == count else { throw LibraryError.invalidResponse }
            return Self(data: data, total: values.total, etag: etag)
        } catch {
            bytes.task.cancel()
            throw error
        }
    }

    static func readWithRetry(_ range: Range<Int64>, request: URLRequest, in session: URLSession,
                              revision: String? = nil, total: Int64? = nil) async throws -> Self {
        do {
            return try await read(range, request: request, in: session, revision: revision, total: total)
        } catch let Failure.busy(seconds) where seconds <= 3 {
            try await Task.sleep(for: .seconds(seconds))
        } catch let error as URLError where [.networkConnectionLost, .timedOut].contains(error.code) {
            try Task.checkCancellation()
        }
        return try await read(range, request: request, in: session, revision: revision, total: total)
    }

    private static func parse(_ header: String) -> (start: Int64, end: Int64, total: Int64)? {
        guard header.hasPrefix("bytes ") else { return nil }
        let values = header.dropFirst(6).split(omittingEmptySubsequences: false, whereSeparator: { $0 == "-" || $0 == "/" })
        guard values.count == 3, let start = Int64(values[0]), let end = Int64(values[1]),
              let total = Int64(values[2]), start >= 0, end >= start, total > end else { return nil }
        return (start, end, total)
    }
}

// Each decoder has its own cancellation condition. Readers opened by Seek can share one validated resource.
final class RemoteBytes: BlockingByteSource, @unchecked Sendable {
    private static let blockSize: Int64 = 262_144

    final class Resource: Sendable {
        private struct Cache {
            var blocks: [(start: Int64, data: Data)] = []
            var invalidated = false
        }

        let length: Int64
        private let request: URLRequest
        private let session: URLSession
        private let revision: String?
        private let initial: Data
        private let cache = Mutex(Cache())

        fileprivate init(request: URLRequest, session: URLSession, response: RangeResponse) {
            self.request = request
            self.session = session
            revision = response.etag
            length = response.total
            initial = response.data
        }

        deinit { session.invalidateAndCancel() }

        func canReuse(for request: URLRequest) -> Bool {
            revision != nil && self.request == request && self.request.allHTTPHeaderFields == request.allHTTPHeaderFields
                && cache.withLock { !$0.invalidated }
        }

        fileprivate func cachedBlock(at start: Int64) throws -> Data? {
            try cache.withLock { cache in
                guard !cache.invalidated else { throw PlaybackFailure.contentChanged }
                if start == 0 { return initial }
                guard let index = cache.blocks.firstIndex(where: { $0.start == start }) else { return nil }
                let block = cache.blocks.remove(at: index)
                cache.blocks.append(block)
                return block.data
            }
        }

        fileprivate func fetchBlock(at start: Int64) async throws -> Data {
            guard let revision else { throw PlaybackFailure.unsupportedRepresentation }
            let end = start + min(RemoteBytes.blockSize, length - start)
            let response: RangeResponse
            do {
                response = try await RangeResponse.readWithRetry(start..<end, request: request, in: session,
                                                                 revision: revision, total: length)
            } catch PlaybackFailure.contentChanged {
                cache.withLock {
                    $0.invalidated = true
                    $0.blocks.removeAll()
                }
                throw PlaybackFailure.contentChanged
            }
            try Task.checkCancellation()
            try cache.withLock { cache in
                guard !cache.invalidated else { throw PlaybackFailure.contentChanged }
                cache.blocks.removeAll { $0.start == start }
                cache.blocks.append((start, response.data))
                if cache.blocks.count > 8 { cache.blocks.removeFirst() }
            }
            return response.data
        }
    }

    let resource: Resource
    var completeLength: Int64 { resource.length }
    private let condition = NSCondition()
    private var cancelled = false
    private var active: Task<Void, Never>?
    private var result: Result<Data, any Error>?

    static func open(_ request: URLRequest, onInitialBytes: (@Sendable (RangeResponse) -> Void)? = nil,
                     session: URLSession = HTTPPolicy.session()) async throws -> RemoteBytes {
        do {
            let response = try await RangeResponse.readWithRetry(0..<blockSize, request: request, in: session)
            guard response.etag != nil || response.data.count == response.total else {
                throw PlaybackFailure.unsupportedRepresentation
            }
            onInitialBytes?(response)
            return RemoteBytes(resource: Resource(request: request, session: session, response: response))
        } catch {
            session.invalidateAndCancel()
            throw error
        }
    }

    init(resource: Resource) { self.resource = resource }

    func cancel() {
        condition.lock()
        cancelled = true
        active?.cancel()
        condition.broadcast()
        condition.unlock()
    }

    func read(at offset: Int64, count: Int) throws -> Data {
        guard !condition.withLock({ cancelled }) else { throw CancellationError() }
        let end = offset + min(Int64(count), max(0, completeLength - offset))
        var position = offset
        var data = Data()
        while position < end {
            let blockStart = position / Self.blockSize * Self.blockSize
            let window = try resource.cachedBlock(at: blockStart) ?? fetch(at: blockStart)
            let start = Int(position - blockStart)
            let length = min(Int(end - position), window.count - start)
            data.append(window[start..<(start + length)])
            position += Int64(length)
        }
        return data
    }

    private func fetch(at start: Int64) throws -> Data {
        condition.lock()
        defer { condition.unlock() }
        guard !cancelled else { throw CancellationError() }
        result = nil
        active = Task { [resource] in
            let response: Result<Data, any Error>
            do {
                response = .success(try await resource.fetchBlock(at: start))
            } catch {
                response = .failure(error)
            }
            condition.withLock {
                result = response
                condition.signal()
            }
        }
        while result == nil && !cancelled { condition.wait() }
        active = nil
        guard !cancelled, let result else { throw CancellationError() }
        return try result.get()
    }
}
