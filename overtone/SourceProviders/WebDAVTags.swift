import Foundation

enum WebDAVTagMode: Int, CaseIterable, Identifiable, Sendable {
    case paths = 0
    case nas = 131_072
    case nasLargerBudget = 262_144
    var id: Self { self }
}

struct WebDAVItemMetadata: Codable, Sendable {
    var etag: String?
}

actor WebDAVTags {
    enum Backoff: Error { case retryAfter(TimeInterval), deferred }

    private let clock = ContinuousClock()
    private var nextRequest: ContinuousClock.Instant?
    private var retryAt: ContinuousClock.Instant?
    private let session: URLSession

    init(session: URLSession = HTTPPolicy.session(maxRedirects: ProbeBudget().maxRedirectsPerRequest)) {
        self.session = session
    }

    deinit { session.invalidateAndCancel() }

    func probe(_ request: URLRequest, revision: String, mode: WebDAVTagMode) async throws -> MetadataProbeResult {
        let budget = ProbeBudget(maxPayloadBytes: mode.rawValue)
        let deadline = clock.now + .seconds(budget.timeout)
        return try await RemoteTagProbe.read(revision: revision, budget: budget) { range, length in
            try await self.read(range, request: request, revision: revision, length: length, deadline: deadline)
        }
    }

    private func read(_ range: Range<Int64>, request: URLRequest, revision: String,
                      length: Int64?, deadline: ContinuousClock.Instant) async throws -> RangeResponse {
        while true {
            try Task.checkCancellation()
            let now = clock.now
            if let retryAt, retryAt > now { throw Backoff.deferred }
            if now >= deadline { throw TagProbeIssue.budget }
            if let nextRequest, nextRequest > now {
                try await clock.sleep(until: min(nextRequest, deadline))
            } else {
                nextRequest = now + .milliseconds(500)
                break
            }
        }

        let session = self.session
        let clock = self.clock
        do {
            return try await withThrowingTaskGroup(of: RangeResponse.self) { group in
                group.addTask {
                    try await RangeResponse.read(range, request: request, in: session, revision: revision, total: length) { response in
                        if response.statusCode == 200, length == nil { throw TagProbeIssue.noRange }
                        if [429, 503].contains(response.statusCode) {
                            throw Backoff.retryAfter(HTTPPolicy.retryAfter(response.value(forHTTPHeaderField: "Retry-After"), default: 5))
                        }
                    }
                }
                group.addTask {
                    try await clock.sleep(until: deadline)
                    throw TagProbeIssue.budget
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
        } catch let Backoff.retryAfter(seconds) {
            let until = clock.now + .seconds(seconds)
            retryAt = max(retryAt ?? until, until)
            throw Backoff.deferred
        }
    }

}
