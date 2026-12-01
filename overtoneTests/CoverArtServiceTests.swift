import Foundation
import Testing
import OvertoneCore
@testable import overtone

struct CoverArtServiceTests {
    @Test(arguments: ["Unique", "Ambiguous", "Wrong Edition"])
    func fetchesCoverOnlyForOneMatchingReleaseGroup(title: String) async throws {
        let service = makeService()
        let track = TrackSnapshot(title: title, artists: ["Fixture Artist"], album: "Fixture Album", duration: 180)
        let art = try await service.lookup(track)
        if title == "Unique" {
            #expect(art == Data([1, 2, 3]))
        } else {
            #expect(art == nil)
        }
    }

    @Test func retryAfterAppliesToTheNextLookup() async throws {
        let service = makeService()
        let busy = TrackSnapshot(title: "Busy", artists: ["Fixture Artist"], album: "Fixture Album", duration: 180)
        let valid = TrackSnapshot(title: "Unique", artists: ["Fixture Artist"], album: "Fixture Album", duration: 180)
        await #expect(throws: CoverArtService.LookupError.self) { try await service.lookup(busy) }
        await #expect(throws: CoverArtService.LookupError.self) { try await service.lookup(valid) }
    }

    private func makeService() -> CoverArtService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CoverFixture.self]
        return CoverArtService(userAgent: "Overtone/Test (https://fixture.invalid/contact)",
                               session: URLSession(configuration: configuration))
    }
}

private final class CoverFixture: URLProtocol, @unchecked Sendable {
    private let groupA = "deadbeef-774d-4bd6-baa5-8715764f819b"
    private let groupB = "bbd10645-4923-40fe-ac1c-d85f5e52b9bb"

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              request.value(forHTTPHeaderField: "User-Agent") == "Overtone/Test (https://fixture.invalid/contact)"
        else { client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return }
        if url.host == "coverartarchive.org", url.path == "/release-group/\(groupA)/front" {
            respond(url, status: 200, body: Data([1, 2, 3]))
            return
        }
        guard url.host == "musicbrainz.org", url.path == "/ws/2/recording",
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let search = query.first(where: { $0.name == "query" })?.value,
              let title = ["Unique", "Ambiguous", "Wrong Edition", "Busy"].first(where: {
                  search == "recording:\"\($0)\" AND artist:\"Fixture Artist\" AND release:\"Fixture Album\""
              }) else { client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return }
        if title == "Busy" {
            respond(url, status: 503, headers: ["Retry-After": "120"])
            return
        }
        let album = title == "Wrong Edition" ? "Fixture Album (Live)" : "Fixture Album"
        let groups = title == "Ambiguous" ? [groupA, groupB] : [groupA]
        let releases = groups.map { "{\"title\":\"\(album)\",\"release-group\":{\"id\":\"\($0)\"}}" }.joined(separator: ",")
        let body = Data("""
            {"count":1,"recordings":[{"title":"\(title)","length":180000,
             "artist-credit":[{"name":"Fixture Artist"}],"releases":[\(releases)]}]}
            """.utf8)
        respond(url, status: 200, body: body)
    }

    private func respond(_ url: URL, status: Int, headers: [String: String] = [:], body: Data = Data()) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
