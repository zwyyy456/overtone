import CloudKit
import Foundation
import MusicKit
import Observation

@MainActor @Observable
final class AppModel {
    private let resources = PlaybackResources()
    private var directory = URL.applicationSupportDirectory.appending(path: "Overtone", directoryHint: .isDirectory)
    private let cloudAccess = CloudLibraryAccess.configured()
    private var activeCloudScope: UUID?
    @ObservationIgnored private var cloud: CloudLibrarySync?
    @ObservationIgnored private var checkingCloudAccount = false
    private let lyricService = LyricsService()
    @ObservationIgnored private lazy var artworkStore = ArtworkStore(directory: directory.appending(path: "Artwork"))
    private(set) var artworkRevision = 0
    private var library: Library?
    private(set) var sources: [Source] = []
    private(set) var playlists: [UnifiedPlaylist] = []
    private(set) var scanning: UUID?
    private(set) var started = false
    private(set) var downloading: SourceItemRef?
    private(set) var downloaded: Set<SourceItemRef> = []
    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    private var offlineFolder: URL { directory.appending(path: "Offline", directoryHint: .isDirectory) }
    private(set) var revision = 0
    private(set) var searchRevision = 0
    @ObservationIgnored private var searchIndexTask: Task<Void, Never>?
    var error: String?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var playbackInstance: PlaybackCoordinator?
    @ObservationIgnored private var pendingScans: [Source] = []
    @ObservationIgnored private var webDAVTags: [UUID: WebDAVTags] = [:]
    @ObservationIgnored private var readingPlaybackTags: Set<SourceItemRef> = []
    #if os(macOS)
    @ObservationIgnored private var folderWatchers: [UUID: FolderWatcher] = [:]
    #endif

    deinit { searchIndexTask?.cancel() }

    var playback: PlaybackCoordinator {
        if let playbackInstance { return playbackInstance }
        let coordinator = PlaybackCoordinator(resources: resources, resolve: { [weak self] reference in
            guard let self, let source = sources.first(where: { $0.id == reference.sourceID }) else {
                throw PlaybackFailure.unavailable(reference: reference)
            }
            if let file = try await library?.cachedFile(for: reference, in: offlineFolder) {
                return await resources.register(.local(file, root: offlineFolder), reference: reference)
            }
            guard source.isBound else { throw PlaybackFailure.needsAuthorization(sourceID: source.id) }
            return try await provider(for: source).resolve(reference, purpose: .playback)
        }, musicSource: { [weak self] id in
            self?.sources.contains(where: { $0.id == id && $0.kind == .appleMusic }) == true
        })
        playbackInstance = coordinator
        return coordinator
    }

    func start() async {
        guard !started else { return }
        started = true
        if let cloudAccess {
            activeCloudScope = cloudAccess.rememberedScope
            directory = cloudAccess.directory(in: directory, scope: activeCloudScope)
        }
        await perform {
            guard let schema = Bundle.main.url(forResource: "schema", withExtension: "sql") else {
                throw LibraryError.invalidResponse
            }
            let library = try Library(directory: directory, schema: schema)
            self.library = library
            try library.removeUntrackedFiles(in: offlineFolder)
            try await reload()
            startSearchIndexing(in: library)
        }
        await refreshCloudAccount()
    }

    private func startSearchIndexing(in library: Library) {
        searchIndexTask = Task(priority: .utility) { [weak self] in
            do {
                for try await batch in library.observeSearchIndex() where !batch.isEmpty {
                    if try await library.enhanceSearchIndex(batch) { self?.searchRevision += 1 }
                }
            } catch is CancellationError {
            } catch {
                self?.error = safeDescription(error)
            }
        }
    }

    var hasCloudLibrary: Bool { cloudAccess != nil }
    var isUsingCloudLibrary: Bool { activeCloudScope != nil }

    func openLocalLibrary() async {
        guard let cloudAccess, activeCloudScope != nil else { return }
        cloudAccess.rememberLocal()
        await cloud?.stop()
        cloud = nil
        error = "Reopen Overtone to open the library stored on this device."
    }

    func refreshCloudAccount(interactive: Bool = false) async {
        guard let cloudAccess, let library, !checkingCloudAccount,
              interactive || (activeCloudScope != nil && !cloudAccess.prefersLocal) else { return }
        checkingCloudAccount = true
        defer { checkingCloudAccount = false }
        let container = CKContainer(identifier: cloudAccess.identifier)
        guard let account = try? await container.userRecordID() else {
            await cloud?.stop()
            cloud = nil
            if interactive { error = "Sign in to iCloud to open your iCloud library." }
            return
        }
        let scope = cloudAccess.scope(for: account)
        if scope != activeCloudScope {
            await cloud?.stop()
            cloud = nil
            if interactive || cloudAccess.rememberedScope != scope {
                cloudAccess.remember(scope)
                error = "Reopen Overtone to switch to this iCloud account’s library."
            }
            return
        }
        if interactive { cloudAccess.remember(scope) }
        guard cloud == nil else { return }
        let sync = CloudLibrarySync(library: library, container: container, account: account,
            onLibraryChange: { [weak self] in await self?.reloadAfterCloudChange() },
            onAccountChange: { [weak self] in await self?.cloudAccountDidChange() })
        cloud = sync
        do {
            let started = try await sync.start()
            if !started, cloud === sync { cloud = nil }
        } catch {
            await sync.stop()
            if cloud === sync { cloud = nil }
            self.error = safeDescription(error)
        }
    }

    private func reloadAfterCloudChange() async {
        await perform { try await reload() }
        if let entry = playback.current, !sources.contains(where: { $0.id == entry.reference.sourceID }) {
            playback.stop()
        }
    }

    private func cloudAccountDidChange() async {
        cloud = nil
        await refreshCloudAccount()
    }

    func tracks(search: String, source: UUID?, favorites: Bool, playlist: UUID?, offset: Int = 0,
                foldVersions: Bool = false) async -> [LibraryTrack] {
        do {
            if let playlist { return try await library?.playlistTracks(playlist) ?? [] }
            return try await library?.tracks(search: search, source: source, favorites: favorites, offset: offset,
                                             foldVersions: foldVersions) ?? []
        } catch is CancellationError {
            return []
        } catch {
            self.error = safeDescription(error)
            return []
        }
    }

    func versions(of track: LibraryTrack) async -> [Library.TrackVersion] {
        do { return try await library?.versions(of: track) ?? [] }
        catch is CancellationError { return [] }
        catch { self.error = safeDescription(error); return [] }
    }

    func setVersionGrouping(_ version: Library.TrackVersion, with track: LibraryTrack, grouped: Bool) async {
        await perform {
            try await library?.setVersionGrouping(version.track, with: track, grouped: grouped)
            revision += 1
        }
    }

    func catalog(_ term: String) async -> [LibraryTrack] {
        guard let source = sources.first(where: { $0.kind == .appleMusic && $0.isBound }) else { return [] }
        do { return try await AppleMusicSource.search(term, source: source) }
        catch is CancellationError { return [] }
        catch { self.error = safeDescription(error); return [] }
    }

    func addFolder(_ url: URL, reconnecting source: Source? = nil) async {
        await perform {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            #if os(macOS)
            let options: URL.BookmarkCreationOptions = [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
            #else
            let options: URL.BookmarkCreationOptions = []
            #endif
            let bookmark = try url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
            try await add(Source(id: source?.id ?? UUID(), kind: .local,
                                 name: source?.name ?? url.lastPathComponent, bookmark: bookmark))
        }
    }

    func importFiles(_ urls: [URL], reconnecting reconnect: Source? = nil) async {
        await perform {
            let source = reconnect.map { Source(id: $0.id, kind: .local, name: $0.name) }
                ?? sources.first { $0.kind == .local && $0.isBound && $0.bookmark == nil }
                ?? Source(id: UUID(), kind: .local, name: "Imported Music")
            let root = importedRoot(for: source)
            try await Self.copyFiles(urls, to: root)
            try await add(source)
        }
    }

    private nonisolated static func copyFiles(_ urls: [URL], to root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for url in urls {
            try Task.checkCancellation()
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            guard AudioTypes.supports(url) else { throw LibraryError.unsupportedAudio }
            var destination = root.appending(component: url.lastPathComponent)
            if FileManager.default.fileExists(atPath: destination.path) {
                destination = root.appending(component: url.deletingPathExtension().lastPathComponent + "-\(UUID().uuidString.prefix(8))")
                    .appendingPathExtension(url.pathExtension)
            }
            try FileManager.default.copyItem(at: url, to: destination)
        }
    }

    func addWebDAV(name: String, address: String, username: String, password: String,
                   tagMode: WebDAVTagMode, reconnecting source: Source? = nil) async {
        await perform {
            guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
                  HTTPPolicy.isHTTP(url), url.query == nil, url.fragment == nil else { throw LibraryError.invalidEndpoint }
            let id = source?.id ?? sources.first { $0.kind == .webDAV && $0.endpoint == url }?.id ?? UUID()
            try Credential(username: username, secret: password).save(id, space: activeCloudScope)
            try await add(Source(id: id, kind: .webDAV, name: source?.name ?? (name.isEmpty ? (url.host ?? "WebDAV") : name),
                                 endpoint: url, tagMode: tagMode))
        }
    }

    func setWebDAVTagMode(_ mode: WebDAVTagMode, for source: Source) async {
        guard source.tagMode != mode else { return }
        await perform {
            var updated = source
            updated.tagMode = mode
            try await add(updated)
        }
    }

    func addPlex(_ server: PlexAPI.Server, reconnecting source: Source? = nil) async {
        await perform {
            guard let token = server.accessToken else { throw LibraryError.credentials }
            let id = server.sourceID
            guard source == nil || source?.id == id else { throw LibraryError.credentials }
            let endpoint = try await PlexAPI.endpoint(for: server, token: token)
            try Credential(username: "", secret: token).save(id, space: activeCloudScope)
            try await add(Source(id: id, kind: .plex, name: source?.name ?? server.name, endpoint: endpoint))
        }
    }

    func addAppleMusic(reconnecting reconnect: Source? = nil) async {
        await perform {
            guard await MusicAuthorization.request() == .authorized else { throw LibraryError.musicAuthorization }
            let source = reconnect ?? sources.first { $0.kind == .appleMusic }
                ?? Source(id: UUID(), kind: .appleMusic, name: "Apple Music")
            try await add(source)
        }
    }

    #if os(iOS)
    func refreshExternalFolders() {
        for source in sources where source.kind == .local && source.bookmark != nil {
            scan(source)
        }
    }
    #endif

    func scan(_ source: Source) {
        guard source.isBound, !pendingScans.contains(where: { $0.id == source.id }) else { return }
        pendingScans.append(source)
        startNextScan()
    }

    private func startNextScan() {
        guard let library, scanTask == nil, !pendingScans.isEmpty else { return }
        let source = pendingScans.removeFirst()
        scanning = source.id
        scanTask = Task {
            defer {
                scanning = nil
                scanTask = nil
                revision += 1
                startNextScan()
            }
            do {
                let provider = provider(for: source)
                try await library.scan(source, provider: provider)
                downloaded = try await library.downloadedReferences()
                if source.tagMode != .paths, let dav = provider as? WebDAVSource {
                    revision += 1
                    let tags = webDAVTags[source.id] ?? WebDAVTags()
                    webDAVTags[source.id] = tags
                    try await scanTags(source, dav: dav, tags: tags, library: library)
                }
            }
            catch is CancellationError {}
            catch { self.error = safeDescription(error) }
        }
    }

    private func scanTags(_ source: Source, dav: WebDAVSource, tags: WebDAVTags, library: Library) async throws {
        var cursor: Int64 = 0
        do {
            while true {
                try Task.checkCancellation()
                let candidates = try await library.webDAVProbeCandidates(for: source.id, after: cursor, budget: source.tagMode)
                guard let last = candidates.last else { return }
                for start in stride(from: 0, to: candidates.count, by: 2) {
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        for candidate in candidates.dropFirst(start).prefix(2) {
                            group.addTask {
                                do {
                                    var request = try await dav.mediaRequest(for: candidate.reference)
                                    request.networkServiceType = .background
                                    let result = try await tags.probe(request, revision: candidate.etag, mode: source.tagMode)
                                    try Task.checkCancellation()
                                    try await library.apply(result, to: candidate)
                                } catch is WebDAVTags.Backoff {
                                    throw WebDAVTags.Backoff.deferred
                                } catch {
                                    try Task.checkCancellation()
                                    try await library.deferWebDAVProbe(candidate)
                                }
                            }
                        }
                        try await group.waitForAll()
                    }
                }
                cursor = last.rowID
                revision += 1
            }
        } catch WebDAVTags.Backoff.deferred {
            // Path indexing has already finished. The source gate honors Retry-After on the next scan.
        }
    }

    func cancelScan() {
        pendingScans.removeAll { $0.id == scanning }
        scanTask?.cancel()
    }

    func download(_ track: LibraryTrack) {
        guard let library, downloadTask == nil,
              let source = sources.first(where: { $0.id == track.reference.sourceID }) else { return }
        downloading = track.reference
        downloadTask = Task {
            defer { downloading = nil; downloadTask = nil }
            await perform {
                guard case let .native(plan) = try await provider(for: source)
                    .resolve(track.reference, purpose: .explicitOfflineDownload),
                      case let .remote(request, _) = await resources.take(plan.resourceHandle)
                else { throw LibraryError.unsupportedAudio }
                try await OfflineDownload.run(request, reference: track.reference, library: library, folder: offlineFolder)
                downloaded = try await library.downloadedReferences()
            }
        }
    }

    func cancelDownload() { downloadTask?.cancel() }

    func removeDownload(_ track: LibraryTrack) async {
        await perform {
            guard let library else { return }
            let paths = try await library.removeDownloads(for: track.reference)
            for path in paths {
                try? FileManager.default.removeItem(at: offlineFolder.appending(component: path))
            }
            downloaded = try await library.downloadedReferences()
        }
    }

    func favorite(_ track: LibraryTrack) async {
        await perform {
            try await library?.favorite(track, value: !track.favorite)
            revision += 1
        }
    }

    func rate(_ track: LibraryTrack, _ rating: Int?) async {
        await perform {
            try await library?.rate(track, rating)
            revision += 1
        }
    }

    func setText(_ track: LibraryTrack, field: TrackTextField, change: TrackTextChange) async {
        await perform {
            try await library?.setText(track, field: field, change: change)
            revision += 1
        }
    }

    func createPlaylist(_ title: String) async {
        await perform {
            try await library?.createPlaylist(title)
            try await reload()
        }
    }

    func add(_ track: LibraryTrack, to playlist: UUID) async {
        await perform {
            try await library?.add(track, to: playlist)
            try await reload()
        }
    }

    func removePlaylist(_ id: UUID) async {
        await perform {
            try await library?.removePlaylist(id)
            try await reload()
        }
    }

    func removeItem(_ id: UUID) async {
        await perform {
            try await library?.removeItem(id)
            try await reload()
        }
    }

    func movePlaylistItem(_ item: UUID, in playlist: UUID, by offset: Int) async {
        await perform {
            try await library?.movePlaylistItem(item, within: playlist, by: offset)
            revision += 1
        }
    }

    func disconnectSource(_ source: Source, onAllDevices: Bool) async {
        await perform {
            pendingScans.removeAll { $0.id == source.id }
            if scanning == source.id { scanTask?.cancel() }
            if playback.current?.reference.sourceID == source.id { playback.stop() }
            if onAllDevices { try await library?.removeSource(source.id) }
            else { try await library?.disconnectSource(source.id) }
            try await reload()
        }
    }

    private func add(_ source: Source) async throws {
        var source = source
        source.isBound = true
        try await library?.save(source)
        try await reload()
        scan(source)
    }

    private func reload() async throws {
        guard let library else { return }
        sources = try await library.sources()
        playlists = try await library.playlists()
        downloaded = try await library.downloadedReferences()
        #if os(macOS)
        updateFolderWatchers()
        #endif
        revision += 1
    }

    #if os(macOS)
    private func updateFolderWatchers() {
        let localSources = sources.filter { $0.kind == .local && $0.isBound && $0.bookmark != nil }
        let ids = Set(localSources.map(\.id))
        folderWatchers = folderWatchers.filter { ids.contains($0.key) }
        for source in localSources {
            guard let bookmark = source.bookmark, folderWatchers[source.id]?.bookmark != bookmark else { continue }
            folderWatchers[source.id] = FolderWatcher(bookmark: bookmark) { [weak self] in self?.scan(source) }
        }
    }
    #endif

    private func readPlaybackTags(_ response: RangeResponse, for reference: SourceItemRef) async {
        guard let library, let etag = HTTPPolicy.strongETag(response.etag),
              readingPlaybackTags.insert(reference).inserted else { return }
        defer { readingPlaybackTags.remove(reference) }
        do {
            guard let candidate = try await library.webDAVPlaybackProbeCandidate(for: reference, etag: etag) else { return }
            let result = try await RemoteTagProbe.readAvailable(response, revision: etag)
            let fields = try JSONDecoder().decode(ProbedTags.self, from: result.verifiedFieldsJSON)
            guard fields != ProbedTags() else { return }
            try await library.apply(result, to: candidate)
            revision += 1
        } catch {
            // Opportunistic tags have no bearing on playback or source availability.
        }
    }

    func waveform(for entry: QueueEntry) async throws -> TrackWaveform? {
        guard let source = sources.first(where: { $0.id == entry.reference.sourceID }) else { return nil }
        if source.kind == .plex, let plex = provider(for: source) as? PlexSource {
            return try await plex.waveform(for: entry.reference)
        }
        guard let library, let file = try await mediaFile(for: entry.reference) else { return nil }
        let version = try file.revision()
        let identity = try DerivedMediaIdentity(reference: entry.reference, revision: version)
        if let saved = try await library.derived(TrackWaveform.self, identity: identity, kind: .waveform) { return saved }
        let result = try await TrackWaveform.analyze(file)
        try Task.checkCancellation()
        if let result, try file.revision() == version {
            try await library.saveDerived(result, identity: identity, kind: .waveform)
            return result
        }
        return nil
    }

    func lyrics(for entry: QueueEntry, online: Bool) async throws -> TrackLyrics {
        guard let library else { return .notFound }
        let reference = entry.reference
        let file = try? await mediaFile(for: reference)
        try Task.checkCancellation()
        if let file {
            if let embedded = try? await file.embeddedLyrics() {
                let lyrics = TrackLyrics.parse(embedded)
                if lyrics != .notFound { return lyrics }
            }
            if let sidecar = try? file.sidecarLyrics() {
                let lyrics = TrackLyrics.parse(sidecar)
                if lyrics != .notFound { return lyrics }
            }
        }
        let indexed = try await library.displayVersion(for: reference)
        let display = indexed?.display ?? entry.display
        let fileRevision = try? file?.revision()
        let revision = try indexed?.revision ?? Self.signature(of: display)
        let identity = try DerivedMediaIdentity(reference: reference, revision: revision + ":" + (fileRevision ?? ""))
        if let result = try await library.derived(TrackLyrics.self, identity: identity, kind: .lyrics) { return result }
        guard online else { return .notFound }
        let result = try await lyricService.lookup(display)
        try Task.checkCancellation()
        guard try await library.displayVersion(for: reference)?.revision == indexed?.revision,
              (try? file?.revision()) == fileRevision else { throw CancellationError() }
        try await library.saveDerived(result, identity: identity, kind: .lyrics, negativeFor: result == .notFound ? 86_400 : nil)
        return result
    }

    func canLookupLyrics(for entry: QueueEntry) async -> Bool {
        let display = (try? await library?.displayVersion(for: entry.reference))?.display ?? entry.display
        return LyricsService.canLookup(display)
    }

    func canLookUpCover(for reference: SourceItemRef) async -> Bool {
        guard CoverArtService.configured != nil,
              let source = sources.first(where: { $0.id == reference.sourceID }),
              source.kind == .local || source.kind == .webDAV,
              let indexed = try? await library?.displayVersion(for: reference) else { return false }
        return CoverArtService.canLookup(indexed.display)
    }

    func artwork(for reference: SourceItemRef, pixels: Int, loadIfNeeded: Bool,
                 lookupOnline: Bool = false) async throws -> (url: URL, artwork: TrackArtwork)? {
        guard let library, let source = sources.first(where: { $0.id == reference.sourceID }) else { return nil }
        let file = try await mediaFile(for: reference)
        let indexed = try await library.displayVersion(for: reference)
        let fileRevision = try? file?.revision()
        let revision = (indexed?.revision ?? "catalog") + ":" + (fileRevision ?? "")
        let identity = try DerivedMediaIdentity(reference: reference, revision: revision)
        let bucket = ArtworkStore.pixelBucket(for: pixels)
        let store = artworkStore

        if let cached = try await library.derived(TrackArtwork.self, identity: identity, kind: .artwork) {
            let path = store.directory.appending(component: cached.thumbnailName(at: bucket))
            if FileManager.default.fileExists(atPath: path.path) { return (path, cached) }
            if try await store.createThumbnail(for: cached, pixels: bucket) { return (path, cached) }
        }
        guard loadIfNeeded else { return nil }
        let missVariant = lookupOnline ? "missing-online" : "missing"
        if try await library.derived(Bool.self, identity: identity, kind: .artwork, variant: missVariant) == true {
            return nil
        }

        var bytes: Data?
        if let file {
            bytes = try await file.embeddedArtwork()
        } else if let plex = provider(for: source) as? PlexSource {
            bytes = try await plex.cover(for: reference)
        } else if source.kind == .appleMusic {
            let descriptor = MusicKitItemDescriptor(reference: reference, musicItemID: reference.remoteID)
            if let url = try await AppleMusicSource.song(descriptor).artwork?.url(width: 1_536, height: 1_536) {
                let session = HTTPPolicy.session()
                defer { session.invalidateAndCancel() }
                let (body, response) = try await session.bytes(for: URLRequest(url: url))
                let status = (response as? HTTPURLResponse)?.statusCode
                if status == 200 {
                    bytes = try await HTTPPolicy.collect(body, limit: 20 * 1_024 * 1_024)
                } else {
                    body.task.cancel()
                    guard status == 404 else { throw LibraryError.invalidResponse }
                    bytes = nil
                }
            } else { bytes = nil }
        }
        if bytes == nil, lookupOnline, source.kind == .local || source.kind == .webDAV,
           let service = CoverArtService.configured, let indexed {
            bytes = try await service.lookup(indexed.display)
        }

        try Task.checkCancellation()
        let artwork: TrackArtwork? = if let bytes { try await store.store(bytes, pixels: bucket) } else { nil }
        try Task.checkCancellation()
        guard (try? await mediaFile(for: reference)?.revision()) == fileRevision,
              try await library.displayVersion(for: reference)?.revision == indexed?.revision else { return nil }
        guard let result = artwork else {
            try await library.saveDerived(true, identity: identity, kind: .artwork, variant: missVariant, negativeFor: 86_400)
            return nil
        }
        let filename = result.thumbnailName(at: bucket)
        try await library.saveDerived(result, identity: identity, kind: .artwork, file: result.originalName(), hash: result.hash)
        if loadIfNeeded { artworkRevision += 1 }
        return (store.directory.appending(component: filename), result)
    }

    private func mediaFile(for reference: SourceItemRef) async throws -> TrackFile? {
        if let cached = try await library?.cachedFile(for: reference, in: offlineFolder) {
            return TrackFile(url: cached, root: offlineFolder)
        }
        guard let source = sources.first(where: { $0.id == reference.sourceID }),
              source.isBound, let local = provider(for: source) as? LocalSource else { return nil }
        return try await local.file(for: reference)
    }

    private static func signature(of display: TrackSnapshot) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try SourceItemRef.stableUUID(encoder.encode(display)).uuidString
    }

    private func provider(for source: Source) -> any MusicSourceProvider {
        var source = source
        source.credentialSpace = activeCloudScope
        return switch source.kind {
        case .local: LocalSource(source: source, importedRoot: importedRoot(for: source), resources: resources)
        case .webDAV:
            WebDAVSource(source: source, resources: resources) { [weak self] reference, response in
                Task(priority: .utility) { await self?.readPlaybackTags(response, for: reference) }
            }
        case .plex: PlexSource(source: source, resources: resources)
        case .appleMusic: AppleMusicSource(sourceID: source.id)
        }
    }

    private func importedRoot(for source: Source) -> URL {
        directory.appending(path: "Imported/\(source.id.uuidString)", directoryHint: .isDirectory)
    }

    private func perform(_ operation: () async throws -> Void) async {
        do { try await operation() }
        catch is CancellationError {}
        catch { self.error = safeDescription(error) }
    }
}
