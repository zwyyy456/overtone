import Foundation
import OvertoneCore

struct PlexMP3: Sendable {
    let baseRequest: URLRequest
    let trackPath: String

    func open(at offset: TimeInterval, makeSession: @escaping @Sendable () -> URLSession = {
        HTTPPolicy.session(maxRedirects: 0)
    }) async throws -> PlaybackResources.SequentialMP3.Session {
        guard let base = baseRequest.url else { throw LibraryError.invalidEndpoint }
        let id = UUID().uuidString.lowercased()
        let sessionQuery = [URLQueryItem(name: "session", value: id)]
        let streamQuery = sessionQuery + [
            .init(name: "path", value: trackPath), .init(name: "offset", value: String(offset)),
            .init(name: "protocol", value: "http"), .init(name: "musicBitrate", value: "128"),
            .init(name: "directPlay", value: "0"), .init(name: "directStream", value: "0"),
            .init(name: "directStreamAudio", value: "0")
        ]
        var request = baseRequest
        request.setValue(id, forHTTPHeaderField: "X-Plex-Session-Identifier")
        request.setValue("Generic", forHTTPHeaderField: "X-Plex-Client-Profile-Name")
        request.setValue(
            "add-transcode-target(type=musicProfile&context=streaming&protocol=http&container=mp3&audioCodec=mp3&replace=true)",
            forHTTPHeaderField: "X-Plex-Client-Profile-Extra")
        request.url = base.appending(path: "decision").appending(queryItems: streamQuery)
        let session = makeSession()
        var opened = false
        defer { if !opened { session.invalidateAndCancel() } }
        let (body, response) = try await session.bytes(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode, status == 200 else {
            body.task.cancel()
            if (response as? HTTPURLResponse)?.statusCode == 401 { throw RangeResponse.Failure.authenticationRequired }
            throw PlaybackFailure.unsupportedRepresentation
        }
        let data = try await HTTPPolicy.collect(body, limit: 128 * 1_024)
        guard let decision = try? JSONDecoder().decode(Decision.self, from: data),
              decision.container.metadata?.first?.media?.first?.acceptsMP3 == true
        else { throw PlaybackFailure.unsupportedRepresentation }
        try Task.checkCancellation()

        request.url = base.appending(path: "start.mp3").appending(queryItems: streamQuery)
        request.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        var stop = baseRequest
        stop.url = base.appending(path: "stop").appending(queryItems: sessionQuery)
        stop.setValue(id, forHTTPHeaderField: "X-Plex-Session-Identifier")
        stop.timeoutInterval = 4
        let stopRequest = stop
        opened = true
        return .init(transport: session, request: request) {
            Task {
                let cleanup = makeSession()
                defer { cleanup.invalidateAndCancel() }
                if let (body, _) = try? await cleanup.bytes(for: stopRequest) { body.task.cancel() }
            }
        }
    }

    private struct Decision: Decodable {
        struct Container: Decodable {
            struct Item: Decodable {
                struct Media: Decodable {
                    struct Part: Decodable { let decision: String? }
                    let audioCodec: String?
                    let container: String?
                    let parts: [Part]?
                    enum CodingKeys: String, CodingKey { case audioCodec, container, parts = "Part" }

                    var acceptsMP3: Bool {
                        audioCodec == "mp3" && container == "mp3" && parts?.first?.decision == "transcode"
                    }
                }
                let media: [Media]?
                enum CodingKeys: String, CodingKey { case media = "Media" }
            }
            let metadata: [Item]?
            enum CodingKeys: String, CodingKey { case metadata = "Metadata" }
        }
        let container: Container
        enum CodingKeys: String, CodingKey { case container = "MediaContainer" }
    }
}
