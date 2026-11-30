import Foundation
import Synchronization
import Testing
@testable import overtone

struct HTTPTests {
    @Test func rangeValidatesResponseBeforeAcceptingBytes() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RangeFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let request = URLRequest(url: URL(string: "https://fixture.invalid/valid")!)
        let payload = try await RangeResponse.read(2..<4, request: request, in: session, revision: "\"v1\"", total: 6)
        #expect(payload.data == Data([3, 4]))
        #expect(payload.total == 6)

        for path in ["ignored", "wrong-range", "short-body"] {
            let request = URLRequest(url: URL(string: "https://fixture.invalid/\(path)")!)
            await #expect(throws: LibraryError.self) {
                _ = try await RangeResponse.read(2..<4, request: request, in: session)
            }
        }

        for path in ["changed", "changed-length"] {
            let changed = URLRequest(url: URL(string: "https://fixture.invalid/\(path)")!)
            await #expect(throws: PlaybackFailure.self) {
                _ = try await RangeResponse.read(2..<4, request: changed, in: session, revision: "\"v1\"", total: 6)
            }
        }
    }
    @Test func webDAVProbeReportsIgnoredRangesAndSuspendsAfterRetryAfter() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RangeFixture.self]
        let tags = WebDAVTags(session: URLSession(configuration: configuration))
        let ignored = URLRequest(url: URL(string: "https://fixture.invalid/probe-ignored")!)
        let unsupported = try await tags.probe(ignored, revision: "\"v1\"", mode: .nas)
        #expect(unsupported.completeness == .unsupported)
        #expect(unsupported.reason == .noRange)

        let busy = URLRequest(url: URL(string: "https://fixture.invalid/probe-busy")!)
        await #expect(throws: WebDAVTags.Backoff.self) {
            _ = try await tags.probe(busy, revision: "\"v1\"", mode: .nas)
        }
        await #expect(throws: WebDAVTags.Backoff.self) {
            _ = try await tags.probe(ignored, revision: "\"v1\"", mode: .nas)
        }
    }

    @Test func playbackRetriesShortBackoffAndReadsSmallFilesWithoutCombiningWeakRanges() async throws {
        func open(_ scenario: String) async throws -> RemoteBytes {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [RecoveryRangeFixture.self]
            let request = URLRequest(url: URL(string: "https://fixture.invalid/\(scenario)")!)
            return try await RemoteBytes.open(request, session: URLSession(configuration: configuration))
        }

        let recovered = try await open("retry")
        #expect(try recovered.read(at: 1, count: 2) == Data([2, 3]))
        let complete = try await open("complete")
        #expect(try complete.read(at: 0, count: 3) == Data([1, 2, 3]))
        await #expect(throws: PlaybackFailure.self) { try await open("partial") }
        await #expect(throws: RangeResponse.Failure.self) { try await open("long-backoff") }
    }

}

private final class RangeFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let scenario = url.lastPathComponent
        if scenario.hasPrefix("probe-") {
            let status = scenario == "probe-ignored" ? 200 : 503
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Retry-After": "120"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let expectedRange = request.value(forHTTPHeaderField: "Range") == "bytes=2-3"
        let status = expectedRange ? (scenario == "ignored" ? 200 : 206) : 400
        let range = scenario == "wrong-range" ? "bytes 1-2/6" : "bytes 2-3/\(scenario == "changed-length" ? 7 : 6)"
        let etag = scenario == "changed" ? "\"v2\"" : "\"v1\""
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Range": range, "ETag": etag])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: scenario == "short-body" ? Data([3]) : Data([3, 4]))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class RecoveryRangeFixture: URLProtocol, @unchecked Sendable {
    private static let attempts = Mutex<[String: Int]>([:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let scenario = url.lastPathComponent
        let number = Self.attempts.withLock { counts in
            counts[scenario, default: 0] += 1
            return counts[scenario]!
        }
        if scenario == "partial" {
            respond(206, at: url, headers: ["Content-Range": "bytes 0-262143/262145", "ETag": "W/\"copy\""],
                    body: Data(repeating: 1, count: 262_144))
        } else if number == 1 && ["retry", "long-backoff"].contains(scenario) {
            respond(429, at: url, headers: ["Retry-After": scenario == "retry" ? "0" : "30"])
        } else {
            respond(206, at: url, headers: ["Content-Range": "bytes 0-2/3"], body: Data([1, 2, 3]))
        }
    }

    private func respond(_ status: Int, at url: URL, headers: [String: String], body: Data = Data()) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
