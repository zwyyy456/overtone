import Foundation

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
            case 429, 503:
                throw Failure.busy(retryAfter: HTTPPolicy.retryAfter(http.value(forHTTPHeaderField: "Retry-After"), default: 5))
            default: break
            }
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

// The condition owns request completion and cancellation. Only the decoder queue touches the byte window.
final class RemoteBytes: BlockingByteSource, @unchecked Sendable {
    let completeLength: Int64
    private let request: URLRequest
    private let session: URLSession
    private let revision: String?
    private let condition = NSCondition()
    private var cancelled = false
    private var active: Task<Void, Never>?
    private var result: Result<RangeResponse, any Error>?
    private var window: Data = Data()
    private var windowStart: Int64 = 0

    static func open(_ request: URLRequest, onInitialBytes: (@Sendable (RangeResponse) -> Void)? = nil,
                     session: URLSession = HTTPPolicy.session()) async throws -> RemoteBytes {
        do {
            let response = try await RangeResponse.readWithRetry(0..<262_144, request: request, in: session)
            guard response.etag != nil || response.data.count == response.total else {
                throw PlaybackFailure.unsupportedRepresentation
            }
            onInitialBytes?(response)
            return RemoteBytes(request: request, session: session, initial: response)
        } catch {
            session.invalidateAndCancel()
            throw error
        }
    }

    private init(request: URLRequest, session: URLSession, initial: RangeResponse) {
        self.request = request
        self.session = session
        revision = initial.etag
        completeLength = initial.total
        window = initial.data
    }

    deinit { session.invalidateAndCancel() }

    func cancel() {
        condition.lock()
        cancelled = true
        active?.cancel()
        condition.broadcast()
        condition.unlock()
    }

    func read(at offset: Int64, count: Int) throws -> Data {
        let end = offset + min(Int64(count), max(0, completeLength - offset))
        var position = offset
        var data = Data()
        while position < end {
            if position < windowStart || position >= windowStart + Int64(window.count) {
                let length = min(Int64(262_144), completeLength - position)
                window = try fetch(position..<(position + length)).data
                windowStart = position
            }
            let start = Int(position - windowStart)
            let length = min(Int(end - position), window.count - start)
            data.append(window[start..<(start + length)])
            position += Int64(length)
        }
        return data
    }

    private func fetch(_ range: Range<Int64>) throws -> RangeResponse {
        condition.lock()
        defer { condition.unlock() }
        guard !cancelled else { throw CancellationError() }
        guard let revision else { throw PlaybackFailure.unsupportedRepresentation }
        result = nil
        active = Task { [request, session, revision, completeLength] in
            let response: Result<RangeResponse, any Error>
            do {
                response = .success(try await RangeResponse.readWithRetry(range, request: request, in: session,
                                                                          revision: revision, total: completeLength))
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
