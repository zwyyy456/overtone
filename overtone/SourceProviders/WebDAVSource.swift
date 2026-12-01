import Foundation
import OvertoneCore

actor WebDAVSource: MusicSourceProvider {
    let source: Source
    let resources: PlaybackResources
    private let scanRequests: WebDAVScanRequests
    private let onPlaybackBytes: (@Sendable (SourceItemRef, RangeResponse) -> Void)?
    private var directories: [URL] = []
    private var visited: Set<URL> = []
    private var pending: [SourceTrackSnapshot] = []
    private var page = 0

    init(source: Source, resources: PlaybackResources, scanRequests: WebDAVScanRequests,
         onPlaybackBytes: (@Sendable (SourceItemRef, RangeResponse) -> Void)? = nil) {
        self.source = source
        self.resources = resources
        self.scanRequests = scanRequests
        self.onPlaybackBytes = onPlaybackBytes
    }

    func capabilities(sourceID: UUID) async throws -> ProviderCapabilities { [] }

    func verifyAccess(using credential: Credential) async throws {
        _ = try await contents(of: rootURL(), credential: credential, depth: 0)
    }

    func scanPage(_ request: ScanRequest) async throws -> ScanPage {
        let root = try rootURL()
        if request.cursor == nil {
            directories = [root]
            visited = [root]
            pending = []
            page = 0
        }
        let credential = try Credential.load(source.id, space: source.credentialSpace)
        while pending.count < request.limit, let directory = directories.popLast() {
            try Task.checkCancellation()
            let entries = try await contents(of: directory, credential: credential, depth: 1, serviceType: .background)
            let rootParts = root.standardized.pathComponents
            let parentParts = directory.standardized.pathComponents
            for (url, entry) in entries {
                let parts = url.standardized.pathComponents
                guard parts != parentParts else { continue }
                if entry.collection {
                    let folder = url.absoluteString.hasSuffix("/") ? url : url.appending(component: "", directoryHint: .isDirectory)
                    if visited.insert(folder).inserted { directories.append(folder) }
                } else if AudioTypes.supports(url) {
                    let relative = parts.dropFirst(rootParts.count).joined(separator: "/")
                    let display = TrackSnapshot(title: url.deletingPathExtension().lastPathComponent,
                        artists: [], album: parts.count > rootParts.count + 1 ? parentParts.last : nil)
                    pending.append(SourceTrackSnapshot(reference: SourceItemRef(sourceID: source.id,
                        namespace: "path", remoteID: relative), display: display,
                        providerRevision: entry.etag, metadataJSON: try JSONEncoder().encode(WebDAVItemMetadata(etag: entry.etag))))
                }
            }
        }
        let items = Array(pending.prefix(request.limit))
        pending.removeFirst(items.count)
        let more = !pending.isEmpty || !directories.isEmpty
        page += 1
        return ScanPage(items: items, explicitDeletions: [], nextCursor: more ? Data(String(page).utf8) : nil,
                        completion: more ? .morePages : .completeFullScope)
    }

    private func rootURL() throws -> URL {
        guard let endpoint = source.endpoint, HTTPPolicy.isHTTP(endpoint) else { throw LibraryError.invalidEndpoint }
        return endpoint.absoluteString.hasSuffix("/") ? endpoint : endpoint.appending(component: "", directoryHint: .isDirectory)
    }

    private func contents(of directory: URL, credential: Credential?, depth: Int,
                          serviceType: URLRequest.NetworkServiceType = .default) async throws -> [(URL, DAVMultistatus.Entry)] {
        var query = URLRequest(url: directory)
        query.httpMethod = "PROPFIND"
        query.networkServiceType = serviceType
        query.setValue(String(depth), forHTTPHeaderField: "Depth")
        query.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        query.httpBody = Data("""
            <?xml version="1.0" encoding="utf-8"?>
            <propfind xmlns="DAV:"><prop><resourcetype/><getetag/></prop></propfind>
            """.utf8)
        credential?.apply(to: &query)
        let (data, http) = try await scanRequests.directory(query)
        if [401, 403].contains(http.statusCode) { throw PlaybackFailure.needsAuthorization(sourceID: source.id) }
        guard http.statusCode == 207 else { throw LibraryError.invalidResponse }
        let parent = directory.standardized.pathComponents
        let entries = try DAVMultistatus.entries(from: data).map { entry -> (URL, DAVMultistatus.Entry) in
            guard let url = URL(string: entry.href, relativeTo: http.url ?? directory)?.absoluteURL,
                  HTTPPolicy.sameOrigin(directory, url), url.query == nil, url.fragment == nil
            else { throw LibraryError.invalidResponse }
            let components = url.standardized.pathComponents
            let isRoot = components == parent && entry.collection
            let isChild = depth == 1 && components.dropLast().elementsEqual(parent)
                && components.last?.contains("/") == false
            guard isRoot || isChild else { throw LibraryError.invalidResponse }
            return (url, entry)
        }
        guard entries.contains(where: { url, entry in
            entry.collection && url.standardized.pathComponents == parent
        }) else { throw LibraryError.invalidResponse }
        return entries
    }

    func resolve(_ reference: SourceItemRef, purpose: ResolvePurpose) async throws -> PlaybackPlan {
        let request = try mediaRequest(for: reference)
        if purpose == .playback, source.tagMode == .paths, let onPlaybackBytes {
            return await resources.register(.remote(request, onInitialBytes: { onPlaybackBytes(reference, $0) }),
                                            reference: reference)
        }
        return await resources.register(.remote(request), reference: reference)
    }

    func mediaRequest(for reference: SourceItemRef) throws -> URLRequest {
        guard reference.namespace == "path", let root = source.endpoint else {
            throw PlaybackFailure.unsupportedRepresentation
        }
        let parts = reference.remoteID.split(separator: "/")
        guard !parts.isEmpty, parts.allSatisfy({ $0 != "." && $0 != ".." }) else {
            throw PlaybackFailure.unavailable(reference: reference)
        }
        let url = parts.reduce(root) { $0.appending(component: String($1)) }
        var request = URLRequest(url: url)
        try Credential.load(source.id, space: source.credentialSpace)?.apply(to: &request)
        return request
    }

    func probeTags(for reference: SourceItemRef, revision: String) async throws -> MetadataProbeResult {
        var request = try mediaRequest(for: reference)
        request.networkServiceType = .background
        return try await scanRequests.probe(request, revision: revision, mode: source.tagMode)
    }
}

private final class DAVMultistatus: NSObject, XMLParserDelegate {
    struct Entry {
        var href = ""
        var collection = false
        var etag: String?
        var status = ""
        var propertiesSucceeded = false
    }

    private var result: [Entry] = []
    private var current: Entry?
    private var properties: Entry?
    private var text = ""

    static func entries(from data: Data) throws -> [Entry] {
        let parser = XMLParser(data: data)
        let delegate = DAVMultistatus()
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        guard parser.parse(), delegate.result.allSatisfy({ entry in
            entry.propertiesSucceeded && !entry.href.isEmpty &&
                (entry.status.isEmpty || Self.success(entry.status))
        }) else { throw LibraryError.invalidResponse }
        return delegate.result
    }

    private static func success(_ status: String) -> Bool {
        status.split(separator: " ").dropFirst().first.flatMap { Int($0) }.map { (200..<300).contains($0) } == true
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        guard namespaceURI == "DAV:" else { return }
        text = ""
        switch name {
        case "response": current = Entry()
        case "propstat": properties = Entry()
        case "collection": properties?.collection = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard namespaceURI == "DAV:" else { return }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "href" where properties == nil: current?.href = value
        case "getetag": properties?.etag = value
        case "status":
            if properties != nil { properties?.status = value } else { current?.status = value }
        case "propstat":
            if let properties, Self.success(properties.status) {
                current?.propertiesSucceeded = true
                if properties.collection { current?.collection = true }
                if let etag = properties.etag { current?.etag = etag }
            }
            properties = nil
        case "response":
            if let current { result.append(current) }
            current = nil
        default: break
        }
        text = ""
    }
}
