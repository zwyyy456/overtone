import AVFoundation
import Foundation
import OvertoneCore

actor LocalSource: MusicSourceProvider {
    let source: Source
    let importedRoot: URL
    let resources: PlaybackResources
    private let cachedSnapshots: @Sendable ([String: String]) async throws -> [String: SourceTrackSnapshot]
    private var paths: [URL] = []

    init(source: Source, importedRoot: URL, resources: PlaybackResources,
         cachedSnapshots: @escaping @Sendable ([String: String]) async throws -> [String: SourceTrackSnapshot] = { _ in [:] }) {
        self.source = source
        self.importedRoot = importedRoot
        self.resources = resources
        self.cachedSnapshots = cachedSnapshots
    }

    func capabilities(sourceID: UUID) async throws -> ProviderCapabilities { [.authoritativeFullScan] }

    func scanPage(_ request: ScanRequest) async throws -> ScanPage {
        let root = try rootURL()
        let accessing = root.startAccessingSecurityScopedResource()
        defer { if accessing { root.stopAccessingSecurityScopedResource() } }

        if request.cursor == nil { paths = try Self.files(in: root) }

        let offset = request.cursor.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
        var items: [SourceTrackSnapshot] = []
        let end = min(paths.count, offset + request.limit)
        let rootDepth = root.standardizedFileURL.pathComponents.count
        let files = try paths[offset..<end].map { url in
            try Task.checkCancellation()
            let relative = url.standardizedFileURL.pathComponents.dropFirst(rootDepth).joined(separator: "/")
            return (url: url, relative: relative, revision: try TrackFile.revision(at: url))
        }
        let revisions = Dictionary(files.map { ($0.relative, $0.revision) }, uniquingKeysWith: { first, _ in first })
        let cached = try await cachedSnapshots(revisions)
        for (url, relative, revision) in files {
            try Task.checkCancellation()
            if let item = cached[relative], item.providerRevision == revision {
                items.append(item)
                continue
            }
            let snapshot: TrackSnapshot
            let loudness: TrackLoudness?
            let extensionName = url.pathExtension.lowercased()
            let name = url.deletingPathExtension().lastPathComponent
            let opus = extensionName == "opus" ? try? await Self.inspectFile(url, root: root) : nil
            if let full = CompleteFileTags.read(url, readDuration: opus == nil) {
                let tags = full.tags
                snapshot = TrackSnapshot(title: tags.title ?? name, artists: full.artists, album: tags.album,
                                         duration: opus?.duration ?? full.duration)
                loudness = opus?.loudness ?? tags.replayGain?.profile
            } else if let opus {
                let fallback = TrackSnapshot(title: name, artists: [], duration: opus.duration)
                snapshot = opus.metadata?.overlay(fallback) ?? fallback
                loudness = opus.loudness
            } else {
                let asset = AVURLAsset(url: url)
                let tags = (try? await asset.load(.commonMetadata)) ?? []
                let title = await Self.tag(.commonIdentifierTitle, in: tags) ?? name
                let artist = await Self.tag(.commonIdentifierArtist, in: tags)
                let album = await Self.tag(.commonIdentifierAlbumName, in: tags)
                let duration = try? await asset.load(.duration).seconds
                snapshot = TrackSnapshot(title: title, artists: artist.map { [$0] } ?? [], album: album,
                                         duration: duration.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil })
                loudness = nil
            }
            try Task.checkCancellation()
            guard try TrackFile.revision(at: url) == revision else { throw LibraryError.invalidPage }
            let payload = try JSONEncoder().encode(LocalMetadata(fileRevision: revision, loudness: loudness))
            items.append(SourceTrackSnapshot(reference: SourceItemRef(sourceID: source.id, namespace: "file", remoteID: relative),
                                             display: snapshot, providerRevision: revision, metadataJSON: payload))
        }
        let more = end < paths.count
        if !more { paths = [] }
        return ScanPage(items: items, explicitDeletions: [], nextCursor: more ? Data(String(end).utf8) : nil,
                        completion: more ? .morePages : .completeFullScope)
    }

    func resolve(_ reference: SourceItemRef, purpose: ResolvePurpose) async throws -> PlaybackPlan {
        guard purpose == .playback else { throw PlaybackFailure.unsupportedRepresentation }
        let file = try file(for: reference)
        return await resources.register(.local(file.url, root: file.root), reference: reference)
    }

    func file(for reference: SourceItemRef) throws -> TrackFile {
        let root = try rootURL()
        let accessing = root.startAccessingSecurityScopedResource()
        defer { if accessing { root.stopAccessingSecurityScopedResource() } }
        let url = reference.remoteID.split(separator: "/").reduce(root) { $0.appending(component: String($1)) }
        let relativePath = url.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        guard reference.namespace == "file", relativePath.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/")
        else { throw PlaybackFailure.unavailable(reference: reference) }
        return TrackFile(url: url, root: root)
    }

    private static func files(in root: URL) throws -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        var enumerationError: Error?
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, error in enumerationError = error; return false }
        ) else { throw LibraryError.inaccessibleFolder }
        var paths: [URL] = []
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            let values = try url.resourceValues(forKeys: keys)
            if values.isRegularFile == true, values.isSymbolicLink == false, AudioTypes.supports(url) {
                paths.append(url)
            }
        }
        if let enumerationError { throw enumerationError }
        return paths
    }

    private func rootURL() throws -> URL {
        guard let bookmark = source.bookmark else { return importedRoot }
        return try Self.resolveBookmark(bookmark)
    }

    static func resolveBookmark(_ bookmark: Data) throws -> URL {
        var stale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
        #else
        let options: URL.BookmarkResolutionOptions = [.withoutUI]
        #endif
        let root = try URL(resolvingBookmarkData: bookmark, options: options, relativeTo: nil, bookmarkDataIsStale: &stale)
        guard !stale else { throw LibraryError.inaccessibleFolder }
        return root
    }

    private struct LocalMetadata: Encodable {
        let fileRevision: String
        let loudness: TrackLoudness?
    }

    private static func inspectFile(_ url: URL, root: URL) async throws -> FileDecoder.Format {
        let decoder = try FileDecoder(bytes: LocalBytes(url: url, root: root), qos: .utility)
        defer { decoder.cancel() }
        return try await decoder.open(at: 0)
    }

    private static func tag(_ identifier: AVMetadataIdentifier, in items: [AVMetadataItem], isolation: isolated (any Actor)? = #isolation) async -> String? {
        guard let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: identifier).first,
              let value = try? await item.load(.stringValue), !value.isEmpty else { return nil }
        return value
    }
}

enum AudioTypes {
    static func supports(_ url: URL) -> Bool {
        ["aac", "m4a", "mp3", "wav", "aif", "aiff", "flac", "caf", "opus"].contains(url.pathExtension.lowercased())
    }
}

actor PlaybackResources {
    struct SequentialMP3: Sendable {
        let duration: TimeInterval
        var originalFallback: URLRequest? = nil
        let open: @Sendable (TimeInterval) async throws -> Session

        struct Session: Sendable {
            let transport: URLSession
            let request: URLRequest
            let end: @Sendable () -> Void
        }
    }

    enum Resource: Sendable {
        case local(URL, root: URL)
        case remote(URLRequest, onInitialBytes: (@Sendable (RangeResponse) -> Void)? = nil)
        case sequentialMP3(SequentialMP3)
    }

    private var values: [UUID: Resource] = [:]

    func register(_ resource: Resource, reference: SourceItemRef) -> PlaybackPlan {
        let handle = UUID()
        values[handle] = resource
        let representation: (String, NativeTransport)
        switch resource {
        case .local, .remote: representation = ("original", .randomAccess)
        case .sequentialMP3: representation = ("plex-mp3", .sequentialTranscode)
        }
        return .native(NativeAssetDescriptor(reference: reference, assetRevisionID: UUID(),
            representationKey: representation.0, resourceHandle: handle, transport: representation.1))
    }

    func take(_ handle: UUID) -> Resource? { values.removeValue(forKey: handle) }
}
