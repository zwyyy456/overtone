import Foundation
import Synchronization
import Testing
import OvertoneCore
@testable import overtone

struct HTTPTests {
    @Test func webDAVBindingRequiresAnAuthorizedRootCollection() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WebDAVBindingFixture.self]
        let requests = WebDAVScanRequests(session: URLSession(configuration: configuration))
        let credential = Credential(username: "fixture", secret: "fixture")
        func verify(_ path: String) async throws {
            let source = Source(id: UUID(), kind: .webDAV, name: "Fixture", endpoint: URL(string: "https://fixture.invalid/\(path)")!)
            let provider = WebDAVSource(source: source, resources: PlaybackResources(), scanRequests: requests)
            try await provider.verifyAccess(using: credential)
        }
        try await verify("root")
        await #expect(throws: LibraryError.self) { try await verify("other") }
        await #expect(throws: PlaybackFailure.self) { try await verify("private") }
    }

    @Test(arguments: ["foreign", "out-of-scope", "encoded-separator"])
    func webDAVRefusesToCompleteAnInvalidDirectoryListing(path: String) async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WebDAVBindingFixture.self]
        let source = Source(id: UUID(), kind: .webDAV, name: "Fixture", endpoint: URL(string: "https://fixture.invalid/\(path)")!)
        let requests = WebDAVScanRequests(session: URLSession(configuration: configuration))
        let provider = WebDAVSource(source: source, resources: PlaybackResources(), scanRequests: requests)
        await #expect(throws: LibraryError.self) {
            _ = try await provider.scanPage(.init(sourceID: source.id, scopeKey: "root", mode: .full, cursor: nil, limit: 128))
        }
    }

    @Test func plexBindingChecksServerIdentityBeforeSendingItsToken() async throws {
        PlexIdentityFixture.requests.withLock { $0.removeAll() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PlexIdentityFixture.self]
        let server = try JSONDecoder().decode(PlexAPI.Server.self, from: Data("""
            {"name":"Fixture","clientIdentifier":"test-server","provides":"server","connections":[
                {"uri":"https://stale.fixture.invalid","local":true},
                {"uri":"https://current.fixture.invalid","local":false}
            ]}
            """.utf8))
        let selected = try await PlexAPI.endpoint(for: server, token: "fixture-token",
                                                  session: URLSession(configuration: configuration))
        #expect(selected.host == "current.fixture.invalid")
        #expect(PlexIdentityFixture.requests.withLock { $0 } == [
            .init(host: "stale.fixture.invalid", path: "/identity", authenticated: false),
            .init(host: "current.fixture.invalid", path: "/identity", authenticated: false),
            .init(host: "current.fixture.invalid", path: "/library/sections", authenticated: true)
        ])
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        await #expect(throws: LibraryError.self) {
            try await PlexAPI.verifyIdentity(at: server.connections[0].uri, sourceID: server.sourceID, session: session)
        }
    }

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
    @Test func webDAVDirectoryAndTagRequestsShareBackoffWithinEachSource() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RangeFixture.self]
        let requests = WebDAVScanRequests(session: URLSession(configuration: configuration))
        let ignored = URLRequest(url: URL(string: "https://fixture.invalid/probe-ignored")!)
        let unsupported = try await requests.probe(ignored, revision: "\"v1\"", mode: .nas)
        #expect(unsupported.completeness == .unsupported)
        #expect(unsupported.reason == .noRange)

        let busy = URLRequest(url: URL(string: "https://fixture.invalid/probe-busy")!)
        await #expect(throws: WebDAVScanRequests.Backoff.self) {
            _ = try await requests.probe(busy, revision: "\"v1\"", mode: .nas)
        }
        await #expect(throws: WebDAVScanRequests.Backoff.self) {
            _ = try await requests.probe(ignored, revision: "\"v1\"", mode: .nas)
        }
        let directory = URLRequest(url: URL(string: "https://fixture.invalid/directory")!)
        await #expect(throws: WebDAVScanRequests.Backoff.self) { try await requests.directory(directory) }

        let otherSource = WebDAVScanRequests(session: URLSession(configuration: configuration))
        #expect(try await otherSource.directory(directory).1.statusCode == 207)
        let busyDirectory = URLRequest(url: URL(string: "https://fixture.invalid/directory-busy")!)
        await #expect(throws: WebDAVScanRequests.Backoff.self) { try await otherSource.directory(busyDirectory) }
        await #expect(throws: WebDAVScanRequests.Backoff.self) {
            _ = try await otherSource.probe(ignored, revision: "\"v1\"", mode: .nas)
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

    @Test func crossOriginRedirectKeepsRangeAndDropsSourceCredentials() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.protocolClasses = [RedirectRangeFixture.self]
        let session = URLSession(configuration: configuration, delegate: HTTPPolicy(maxRedirects: 3), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: URL(string: "https://origin.fixture.invalid/file?token=fixture")!)
        request.setValue("fixture", forHTTPHeaderField: "Authorization")
        request.setValue("fixture", forHTTPHeaderField: "Cookie")
        request.setValue("fixture", forHTTPHeaderField: "X-Plex-Token")
        request.networkServiceType = .background
        let payload = try await RangeResponse.read(0..<1, request: request, in: session, revision: "\"v1\"")
        #expect(payload.data == Data([1]))
    }

    @Test func seekReaderReusesValidatedBlocksAndInvalidatesThemOnVersionChange() async throws {
        SeekRangeFixture.ranges.withLock { $0.removeAll() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SeekRangeFixture.self]
        let request = URLRequest(url: URL(string: "https://fixture.invalid/seek")!)
        let first = try await RemoteBytes.open(request, session: URLSession(configuration: configuration))
        let block: Int64 = 262_144
        #expect(try first.read(at: block - 1, count: 2) == Data([1, 2]))
        first.cancel()
        #expect(throws: CancellationError.self) { try first.read(at: 0, count: 1) }

        let resource = first.resource
        #expect(resource.canReuse(for: request))
        var changedRequest = request
        changedRequest.setValue("different", forHTTPHeaderField: "Authorization")
        #expect(!resource.canReuse(for: changedRequest))
        let seek = RemoteBytes(resource: resource)
        #expect(try seek.read(at: block + 15, count: 1) == Data([2]))
        #expect(try seek.read(at: 0, count: 1) == Data([1]))
        #expect(throws: PlaybackFailure.self) { try seek.read(at: block * 2, count: 1) }
        #expect(!resource.canReuse(for: request))
        #expect(throws: PlaybackFailure.self) { try seek.read(at: 0, count: 1) }
        #expect(SeekRangeFixture.ranges.withLock { $0 } == ["bytes=0-262143", "bytes=262144-524287", "bytes=524288-524288"])
    }

    @Test(.timeLimit(.minutes(1))) func cancellationWakesADecoderBlockedOnRangeBytes() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BlockedRangeFixture.self]
        let request = URLRequest(url: URL(string: "https://fixture.invalid/blocked")!)
        let source = try await RemoteBytes.open(request, session: URLSession(configuration: configuration))
        defer { source.cancel() }

        let (started, requestStarted) = AsyncStream<Void>.makeStream()
        BlockedRangeFixture.requestStarted.withLock { $0 = requestStarted }
        defer {
            requestStarted.finish()
            BlockedRangeFixture.requestStarted.withLock { $0 = nil }
        }
        let read = Task {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result { try source.read(at: 262_144, count: 1) })
                }
            } as Data
        }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        let began = ContinuousClock.now
        source.cancel()
        await #expect(throws: CancellationError.self) { try await read.value }
        #expect(began.duration(to: .now) < .seconds(1))
    }

}

private final class WebDAVBindingFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let path = url.lastPathComponent
        let incompleteListing = ["foreign", "out-of-scope", "encoded-separator"].contains(path)
        let status: Int
        if request.httpMethod == "PROPFIND", request.value(forHTTPHeaderField: "Depth") == "1", incompleteListing {
            status = 207
        } else if request.httpMethod != "PROPFIND" || request.value(forHTTPHeaderField: "Depth") != "0" {
            status = 400
        } else if request.value(forHTTPHeaderField: "Authorization") == nil || url.lastPathComponent == "private" {
            status = 401
        } else {
            status = 207
        }
        let root = incompleteListing ? path : "root"
        let child = switch path {
        case "foreign": "https://other.invalid/foreign/Song.mp3"
        case "encoded-separator": "/encoded-separator/a%2Fb.mp3"
        default: "/out-of-scope/nested/Song.mp3"
        }
        let unexpected = incompleteListing ? """
            <response><href>\(child)</href><propstat><prop><resourcetype/></prop>
            <status>HTTP/1.1 200 OK</status></propstat></response>
            """ : ""
        let body = """
            <multistatus xmlns="DAV:">
              <response><href>/\(root)/</href><propstat><prop><resourcetype><collection/></resourcetype></prop>
              <status>HTTP/1.1 200 OK</status></propstat></response>
              \(unexpected)
            </multistatus>
            """
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class PlexIdentityFixture: URLProtocol, @unchecked Sendable {
    struct Request: Equatable, Sendable {
        let host: String
        let path: String
        let authenticated: Bool
    }

    static let requests = Mutex<[Request]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let host = url.host!
        let authenticated = request.value(forHTTPHeaderField: "X-Plex-Token") == "fixture-token"
        Self.requests.withLock { $0.append(Request(host: host, path: url.path, authenticated: authenticated)) }
        let id = host == "current.fixture.invalid" ? "test-server" : "another-server"
        let body = url.path == "/identity" ? """
            {"MediaContainer":{"machineIdentifier":"\(id)"}}
            """ : "{}"
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class SeekRangeFixture: URLProtocol, @unchecked Sendable {
    static let ranges = Mutex<[String]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let range = request.value(forHTTPHeaderField: "Range") ?? ""
        Self.ranges.withLock { $0.append(range) }
        let status: Int
        let headers: [String: String]
        let data: Data
        switch range {
        case "bytes=0-262143":
            status = 206
            headers = ["Content-Range": "bytes 0-262143/524289", "ETag": "\"v1\""]
            data = Data(repeating: 1, count: 262_144)
        case "bytes=262144-524287" where request.value(forHTTPHeaderField: "If-Range") == "\"v1\"":
            status = 206
            headers = ["Content-Range": "bytes 262144-524287/524289", "ETag": "\"v1\""]
            data = Data(repeating: 2, count: 262_144)
        default:
            status = 416
            headers = ["Content-Range": "bytes */524288"]
            data = Data()
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class RedirectRangeFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        if url.host == "origin.fixture.invalid" {
            let destination = URL(string: "https://storage.fixture.invalid/file?signature=fixture")!
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": destination.absoluteString])!
            var redirected = request
            redirected.url = destination
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
        } else {
            let hasCleanRange = request.value(forHTTPHeaderField: "Range") == "bytes=0-0"
                && request.value(forHTTPHeaderField: "If-Range") == "\"v1\""
                && request.value(forHTTPHeaderField: "Accept-Encoding") == "identity"
                && request.networkServiceType == .background
                && url.query == "signature=fixture"
                && ["Authorization", "Cookie", "X-Plex-Token"].allSatisfy { request.value(forHTTPHeaderField: $0) == nil }
            let response = HTTPURLResponse(url: url, statusCode: hasCleanRange ? 206 : 400, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Range": "bytes 0-0/1", "ETag": "\"v1\""])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data([1]))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

private final class RangeFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let scenario = url.lastPathComponent
        let statusWithoutBody = ["probe-ignored": 200, "probe-busy": 503, "directory": 207, "directory-busy": 429]
        if let status = statusWithoutBody[scenario] {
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

private final class BlockedRangeFixture: URLProtocol, @unchecked Sendable {
    static let requestStarted = Mutex<AsyncStream<Void>.Continuation?>(nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        switch request.value(forHTTPHeaderField: "Range") {
        case "bytes=0-262143":
            let response = HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Range": "bytes 0-262143/262145", "ETag": "\"fixture\""])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(repeating: 0, count: 262_144))
            client?.urlProtocolDidFinishLoading(self)
        case "bytes=262144-262144":
            _ = Self.requestStarted.withLock { $0?.yield() }
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
        }
    }

    override func stopLoading() {}
}
