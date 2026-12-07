import CloudKit
import Foundation
import OvertoneCore
import GRDB
import MusicKit
import Observation
#if os(iOS)
import UIKit
#endif

@MainActor @Observable
final class AppModel {
    private let resources = PlaybackResources()
    private var directory = URL.applicationSupportDirectory.appending(path: "Overtone", directoryHint: .isDirectory)
    private let cloudAccess = CloudLibraryAccess.configured()
    private var activeCloudScope: UUID?
    @ObservationIgnored private var cloud: CloudLibrarySync?
    @ObservationIgnored private var checkingCloudAccount = false
    private let lyricService = LyricsService()
    private let lyricRequests = MediaRequests<TrackLyrics>()
    private let artworkRequests = MediaRequests<TrackArtwork?>()
    @ObservationIgnored private var appleMusicArtworkCache: [SourceItemRef: MusicKit.Artwork] = [:]
    @ObservationIgnored private var appleMusicArtworkMisses: Set<SourceItemRef> = []
    @ObservationIgnored private var appleMusicArtistArtworkCache: [LibraryQuery.Scope: MusicKit.Artwork] = [:]
    @ObservationIgnored private var appleMusicArtistArtworkMisses: Set<LibraryQuery.Scope> = []
    private let waveformRequests = MediaRequests<TrackWaveform?>()
    @ObservationIgnored private lazy var artworkStore = ArtworkStore(directory: directory.appending(path: "Artwork"))
    private(set) var artworkRevision = 0
    private var library: Library?
    private(set) var sources: [Source] = []
    private(set) var playlists: [UnifiedPlaylist] = []
    private(set) var scanning: UUID?
    private(set) var started = false
    private(set) var downloading: SourceItemRef?
    private(set) var downloaded: Set<SourceItemRef> = []
    private(set) var addingMusicLibrarySongs: Set<SourceItemRef> = []
    private(set) var addedMusicLibrarySongs: Set<SourceItemRef> = []
    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    private var offlineFolder: URL { directory.appending(path: "Offline", directoryHint: .isDirectory) }
    private(set) var revision = 0
    private(set) var searchRevision = 0
    @ObservationIgnored private var searchIndexTask: Task<Void, Never>?
    @ObservationIgnored private var queuePersistenceTask: Task<Void, Never>?
    var error: String?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var playbackInstance: PlaybackCoordinator?
    @ObservationIgnored private var pendingScans: [UUID] = []
    @ObservationIgnored private var importingSource: UUID?
    @ObservationIgnored private var webDAVScanRequests: [UUID: WebDAVScanRequests] = [:]
    @ObservationIgnored private var readingPlaybackTags: [SourceItemRef: Int64] = [:]
    #if os(macOS)
    @ObservationIgnored private var folderWatchers: [UUID: FolderWatcher] = [:]
    #elseif os(iOS)
    @ObservationIgnored private var scansInForeground = false
    @ObservationIgnored private var scanBackgroundTime: UIBackgroundTaskIdentifier = .invalid
    #endif

    deinit {
        searchIndexTask?.cancel()
        queuePersistenceTask?.cancel()
    }

    var playback: PlaybackCoordinator {
        if let playbackInstance { return playbackInstance }
        let coordinator = PlaybackCoordinator(resources: resources, resolve: { [weak self] reference in
            guard let self, let source = sources.first(where: { $0.id == reference.sourceID }) else {
                throw PlaybackFailure.unavailable(reference: reference)
            }
            if let file = try await offlineFile(for: reference) {
                return await resources.register(.local(file, root: offlineFolder), reference: reference)
            }
            guard source.isBound else { throw PlaybackFailure.needsAuthorization(sourceID: source.id) }
            return try await provider(for: source).resolve(reference, purpose: .playback)
        }, musicSource: { [weak self] id in
            self?.sources.contains(where: { $0.id == id && $0.kind == .appleMusic }) == true
        })
        coordinator.observeAudioEnvironment()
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
            do { try await library.reconcileOfflineFiles(in: offlineFolder) }
            catch { self.error = safeDescription(error) }
            let savedQueue: PlaybackQueueState?
            do {
                savedQueue = try await library.playbackQueue()
            } catch {
                savedQueue = nil
                self.error = safeDescription(error)
            }
            self.library = library
            try await reload()
            if let savedQueue { playback.restoreQueue(savedQueue) }
            let queueChanges = playback.queueChanges
            queuePersistenceTask = Task { [weak self] in
                for await queue in queueChanges {
                    do { try await library.savePlaybackQueue(queue) }
                    catch is CancellationError { return }
                    catch { self?.error = safeDescription(error) }
                }
            }
            startSearchIndexing(in: library)
        }
        await refreshCloudAccount()
    }

    func checkpointPlaybackQueue() {
        if queuePersistenceTask != nil { playbackInstance?.checkpointQueue() }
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
        if let active = cloud {
            if await active.isRunning { return }
            guard cloud === active else { return }
            cloud = nil
        }
        let sync = CloudLibrarySync(library: library, container: container, account: account,
            onLibraryChange: { [weak self] in await self?.reloadAfterCloudChange() },
            onAccountChange: { [weak self] sync in await self?.cloudAccountDidChange(sync) })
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
    }

    private func cloudAccountDidChange(_ sync: CloudLibrarySync) async {
        guard cloud === sync else { return }
        cloud = nil
        await refreshCloudAccount()
    }

    func tracks(_ query: LibraryQuery) async -> [LibraryTrack] {
        do {
            return try await library?.tracks(query) ?? []
        } catch is CancellationError {
            return []
        } catch {
            self.error = safeDescription(error)
            return []
        }
    }

    func collections(_ kind: LibraryCollectionKind, search: String, offset: Int) async -> [LibraryCollection] {
        do { return try await library?.collections(kind, search: search, offset: offset) ?? [] }
        catch is CancellationError { return [] }
        catch let urlError as URLError where urlError.code == .cancelled { return [] }
        catch let nsError as NSError where nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return [] }
        catch {
            if !Task.isCancelled { self.error = safeDescription(error) }
            return []
        }
    }

    func versions(of track: LibraryTrack) async -> [Library.TrackVersion] {
        do { return try await library?.versions(of: track) ?? [] }
        catch is CancellationError { return [] }
        catch let urlError as URLError where urlError.code == .cancelled { return [] }
        catch let nsError as NSError where nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return [] }
        catch {
            if !Task.isCancelled { self.error = safeDescription(error) }
            return []
        }
    }

    func setVersionGrouping(_ version: Library.TrackVersion, with track: LibraryTrack, grouped: Bool) async {
        await perform {
            try await library?.setVersionGrouping(version.track, with: track, grouped: grouped)
            revision += 1
        }
    }

    func catalog(_ term: String) async -> [LibraryTrack] {
        guard let library, let source = sources.first(where: { $0.kind == .appleMusic && $0.isBound }) else { return [] }
        do {
            let results = try await AppleMusicSource.search(term, source: source)
            return try await library.applyingCatalogPreferences(to: results, sourceID: source.id)
        }
        catch is CancellationError { return [] }
        catch let urlError as URLError where urlError.code == .cancelled { return [] }
        catch let nsError as NSError where nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return [] }
        catch {
            if !Task.isCancelled { self.error = safeDescription(error) }
            return []
        }
    }

    func addToMusicLibrary(_ reference: SourceItemRef) async {
        guard reference.namespace == "catalog", let library,
              let source = sources.first(where: { $0.id == reference.sourceID && $0.kind == .appleMusic && $0.isBound }),
              addingMusicLibrarySongs.insert(reference).inserted else { return }
        defer { addingMusicLibrarySongs.remove(reference) }
        await perform {
            let song = try await AppleMusicSource.addToLibrary(reference)
            try await library.indexAppleMusicLibrarySong(song, source: source)
            addedMusicLibrarySongs.insert(reference)
            revision += 1
        }
    }

    func plexStatistics(for reference: SourceItemRef) async throws -> Library.PlexStatistics? {
        try await library?.plexStatistics(for: reference)
    }

    func addFolder(_ url: URL, reconnecting source: Source? = nil) async throws {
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

    func importFiles(_ urls: [URL], reconnecting reconnect: Source? = nil) async throws {
        guard importingSource == nil else { throw LibraryError.importInProgress }
        let source = reconnect.map { Source(id: $0.id, kind: .local, name: $0.name) }
            ?? sources.first { $0.kind == .local && $0.isBound && $0.bookmark == nil }
            ?? Source(id: UUID(), kind: .local, name: "Imported Music")
        importingSource = source.id
        defer {
            importingSource = nil
            startNextScan()
        }
        let staged = try await LocalImport.prepare(urls, in: importedRoot(for: source))
        defer { staged.discard() }
        if scanning == source.id { await scanTask?.value }
        let files = try staged.publish()
        do {
            let bound = try await saveBinding(source)
            scan(bound)
        } catch {
            LocalImport.remove(files)
            throw error
        }
        await perform { try await reload() }
    }

    func addWebDAV(name: String, address: String, username: String, password: String,
                   tagMode: WebDAVTagMode, reconnecting source: Source? = nil) async throws {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              HTTPPolicy.isHTTP(url), url.query == nil, url.fragment == nil else { throw LibraryError.invalidEndpoint }
        let id = source?.id ?? sources.first { $0.kind == .webDAV && $0.endpoint == url }?.id ?? UUID()
        let binding = Source(id: id, kind: .webDAV, name: source?.name ?? (name.isEmpty ? (url.host ?? "WebDAV") : name),
                             endpoint: url, tagMode: tagMode)
        let credential = Credential(username: username, secret: password)
        let provider = WebDAVSource(source: binding, resources: resources, scanRequests: scanRequests(for: id))
        try await provider.verifyAccess(using: credential)
        try Task.checkCancellation()
        try credential.save(id, space: activeCloudScope)
        try await add(binding)
    }

    func setWebDAVTagMode(_ mode: WebDAVTagMode, for source: Source) async {
        guard source.tagMode != mode else { return }
        await perform {
            var updated = source
            updated.tagMode = mode
            try await add(updated)
        }
    }

    func addPlex(_ server: PlexAPI.Server, reconnecting source: Source? = nil) async throws {
        guard let token = server.accessToken else { throw LibraryError.credentials }
        let id = server.sourceID
        guard source == nil || source?.id == id else { throw LibraryError.credentials }
        let endpoint = try await PlexAPI.endpoint(for: server, token: token)
        try Task.checkCancellation()
        try Credential(username: "", secret: token).save(id, space: activeCloudScope)
        try await add(Source(id: id, kind: .plex, name: source?.name ?? server.name, endpoint: endpoint))
    }

    func setPlexMP3(_ enabled: Bool, for source: Source) async {
        await perform {
            try await library?.setPlexMP3(enabled, for: source)
            try await reload()
        }
    }

    func addAppleMusic(reconnecting reconnect: Source? = nil) async throws {
        let authorization = await MusicAuthorization.request()
        try Task.checkCancellation()
        guard authorization == .authorized else { throw LibraryError.musicAuthorization }
        appleMusicArtworkMisses.removeAll()
        appleMusicArtistArtworkMisses.removeAll()
        let source = reconnect ?? sources.first { $0.kind == .appleMusic }
            ?? Source(id: UUID(), kind: .appleMusic, name: "Apple Music")
        try await add(source)
    }

    #if os(iOS)
    func setScanningForeground(_ isForeground: Bool) {
        guard scansInForeground != isForeground else { return }
        scansInForeground = isForeground
        if isForeground {
            startNextScan()
        } else if scanBackgroundTime == .invalid {
            deferScanUntilForeground()
        }
    }

    func refreshExternalFolders() {
        for source in sources where source.kind == .local && source.bookmark != nil {
            scan(source)
        }
    }

    private func deferScanUntilForeground() {
        guard let scanTask, !scanTask.isCancelled else { return }
        if let source = sources.first(where: { $0.id == scanning && $0.isBound }),
           !pendingScans.contains(source.id) {
            pendingScans.insert(source.id, at: 0)
        }
        scanTask.cancel()
    }

    private func endScanBackgroundTime() {
        let identifier = scanBackgroundTime
        scanBackgroundTime = .invalid
        if identifier != .invalid { UIApplication.shared.endBackgroundTask(identifier) }
    }
    #endif

    func scan(_ source: Source) {
        guard source.isBound, !pendingScans.contains(source.id) else { return }
        pendingScans.append(source.id)
        startNextScan()
    }

    private func startNextScan() {
        #if os(iOS)
        guard scansInForeground else { return }
        #endif
        guard let library, scanTask == nil,
              let index = pendingScans.firstIndex(where: { $0 != importingSource }) else { return }
        let sourceID = pendingScans.remove(at: index)
        scanning = sourceID
        let task = Task {
            defer {
                #if os(iOS)
                endScanBackgroundTime()
                #endif
                scanning = nil
                scanTask = nil
                revision += 1
                startNextScan()
            }
            do {
                guard let source = try await library.sources().first(where: { $0.id == sourceID && $0.isBound }) else { return }
                let provider = provider(for: source)
                try await library.scan(source, provider: provider)
                downloaded = try await library.downloadedReferences(in: offlineFolder)
                if source.tagMode != .paths, let dav = provider as? WebDAVSource {
                    revision += 1
                    try await scanTags(source, dav: dav, library: library)
                }
            }
            catch is CancellationError {}
            catch { self.error = safeDescription(error) }
        }
        scanTask = task
        #if os(iOS)
        scanBackgroundTime = UIApplication.shared.beginBackgroundTask(withName: "Music Library Scan") { [weak self] in
            guard let self, scanTask == task else { return }
            if !scansInForeground { deferScanUntilForeground() }
            endScanBackgroundTime()
        }
        #endif
    }

    private func scanTags(_ source: Source, dav: WebDAVSource, library: Library) async throws {
        var cursor: Int64 = 0
        do {
            while true {
                try Task.checkCancellation()
                let candidates = try await library.webDAVProbeCandidates(for: source, after: cursor, budget: source.tagMode)
                guard let last = candidates.last else { return }
                for start in stride(from: 0, to: candidates.count, by: 2) {
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        for candidate in candidates.dropFirst(start).prefix(2) {
                            group.addTask {
                                do {
                                    let result = try await dav.probeTags(for: candidate.reference, revision: candidate.etag)
                                    try Task.checkCancellation()
                                    try await library.apply(result, to: candidate)
                                } catch let error as WebDAVScanRequests.Backoff {
                                    throw error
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
        } catch WebDAVScanRequests.Backoff.deferred {
            // Path indexing has already finished. The source gate honors Retry-After on the next scan.
        }
    }

    func cancelScan() {
        pendingScans.removeAll { $0 == scanning }
        scanTask?.cancel()
    }

    func download(_ track: LibraryTrack) {
        guard let library, downloadTask == nil,
              let source = sources.first(where: { $0.id == track.reference.sourceID && $0.isBound }),
              let bindingRevision = source.bindingRevision else { return }
        downloading = track.reference
        downloadTask = Task {
            defer { downloading = nil; downloadTask = nil }
            await perform {
                try await OfflineDownload.run(reference: track.reference, bindingRevision: bindingRevision,
                                              library: library, folder: offlineFolder) {
                    guard case let .native(plan) = try await self.provider(for: source)
                        .resolve(track.reference, purpose: .explicitOfflineDownload),
                          case let .remote(request, _) = await self.resources.take(plan.resourceHandle)
                    else { throw LibraryError.unsupportedAudio }
                    return request
                }
                downloaded = try await library.downloadedReferences(in: offlineFolder)
            }
        }
    }

    func cancelDownload() { downloadTask?.cancel() }

    func removeDownload(_ track: LibraryTrack) async {
        await perform {
            guard let library else { return }
            if downloading == track.reference, let downloadTask {
                downloadTask.cancel()
                await downloadTask.value
            }
            let paths = try await library.removeDownloads(for: track.reference)
            for path in paths {
                try? FileManager.default.removeItem(at: offlineFolder.appending(component: path))
            }
            downloaded = try await library.downloadedReferences(in: offlineFolder)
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
            pendingScans.removeAll { $0 == source.id }
            if scanning == source.id { scanTask?.cancel() }
            if downloading?.sourceID == source.id { downloadTask?.cancel() }
            if playback.current?.reference.sourceID == source.id { playback.stop() }
            if onAllDevices { try await library?.removeSource(source.id) }
            else { try await library?.disconnectSource(source.id) }
            try await reload()
        }
    }

    private func add(_ source: Source) async throws {
        let bound = try await saveBinding(source)
        try await reload()
        scan(bound)
    }

    private func saveBinding(_ source: Source) async throws -> Source {
        try Task.checkCancellation()
        guard let library else { throw LibraryError.invalidResponse }
        var source = source
        source.isBound = true
        try await library.save(source)
        if scanning == source.id { scanTask?.cancel() }
        return source
    }

    private func reload() async throws {
        guard let library else { return }
        let updatedSources = try await library.sources()
        let removedSources = Set(sources.map(\.id)).subtracting(updatedSources.map(\.id))
        sources = updatedSources
        if !removedSources.isEmpty {
            pendingScans.removeAll { removedSources.contains($0) }
            if let scanning, removedSources.contains(scanning) { scanTask?.cancel() }
            if let downloading, removedSources.contains(downloading.sourceID) { downloadTask?.cancel() }
            if let entry = playbackInstance?.current, removedSources.contains(entry.reference.sourceID) {
                playbackInstance?.stop()
            }
        }
        playlists = try await library.playlists()
        downloaded = try await library.downloadedReferences(in: offlineFolder)
        #if os(macOS)
        updateFolderWatchers()
        #endif
        revision += 1
        if !removedSources.isEmpty {
            for path in try await library.removeDeletedSourceDownloads() {
                try? FileManager.default.removeItem(at: offlineFolder.appending(component: path))
            }
        }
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

    private func readPlaybackTags(_ response: RangeResponse, for reference: SourceItemRef, bindingRevision: Int64) async {
        guard let library, let etag = HTTPPolicy.strongETag(response.etag),
              sources.first(where: { $0.id == reference.sourceID })?.bindingRevision == bindingRevision,
              readingPlaybackTags[reference] != bindingRevision else { return }
        readingPlaybackTags[reference] = bindingRevision
        defer {
            if readingPlaybackTags[reference] == bindingRevision { readingPlaybackTags.removeValue(forKey: reference) }
        }
        do {
            guard let candidate = try await library.webDAVPlaybackProbeCandidate(
                for: reference, etag: etag, bindingRevision: bindingRevision) else { return }
            let result = try await RemoteTagProbe.readAvailable(response, revision: etag)
            let fields = try JSONDecoder().decode(ProbedTags.self, from: result.verifiedFieldsJSON)
            guard fields != ProbedTags() else { return }
            if try await library.apply(result, to: candidate) { revision += 1 }
        } catch {
            // Opportunistic tags have no bearing on playback or source availability.
        }
    }

    func waveform(for entry: QueueEntry) async throws -> TrackWaveform? {
        let reference = entry.reference
        guard let library, let source = sources.first(where: { $0.id == reference.sourceID }) else { return nil }
        if source.kind == .plex, let indexed = try await library.displayVersion(for: reference) {
            let identity = try DerivedMediaIdentity(reference: reference, revision: indexed.revision)
            return try await waveformRequests.load(identity) { @MainActor in
                if let saved = try await library.derived(TrackWaveform.self, identity: identity, kind: .waveform) { return saved }
                guard source.isBound,
                      try await library.derived(Bool.self, identity: identity, kind: .waveform, variant: "missing") != true,
                      let plex = self.provider(for: source) as? PlexSource else { return nil }
                let result = try await plex.waveform(for: reference)
                try Task.checkCancellation()
                guard try await library.displayVersion(for: reference)?.revision == indexed.revision else { return nil }
                if let result { try await library.saveDerived(result, identity: identity, kind: .waveform) }
                else {
                    try await library.saveDerived(true, identity: identity, kind: .waveform,
                                                  variant: "missing", negativeFor: 86_400)
                }
                return result
            }
        }
        guard let file = try await mediaFile(for: reference) else { return nil }
        let version = try file.revision()
        let identity = try DerivedMediaIdentity(reference: reference, revision: version)
        return try await waveformRequests.load(identity) {
            if let saved = try await library.derived(TrackWaveform.self, identity: identity, kind: .waveform) { return saved }
            let result = try await TrackWaveform.analyze(file)
            try Task.checkCancellation()
            guard let result, try file.revision() == version else { return nil }
            try await library.saveDerived(result, identity: identity, kind: .waveform)
            return result
        }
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
        let savedDisplay = indexed?.display ?? entry.display
        let display = lyricsDisplay(savedDisplay, for: entry)
        let fileRevision = try? file?.revision()
        let revision = try indexed?.revision ?? Self.signature(of: display)
        let timing = savedDisplay.duration == nil ? display.duration.map { ":decoded:\($0)" } ?? "" : ""
        let identity = try DerivedMediaIdentity(reference: reference, revision: revision + ":" + (fileRevision ?? "") + timing)
        if let result = try await library.derived(TrackLyrics.self, identity: identity, kind: .lyrics) { return result }
        guard online else { return .notFound }
        return try await lyricRequests.load(identity) { @MainActor in
            if let saved = try await library.derived(TrackLyrics.self, identity: identity, kind: .lyrics) { return saved }
            let result = try await self.lyricService.lookup(display)
            try Task.checkCancellation()
            guard try await library.displayVersion(for: reference)?.revision == indexed?.revision,
                  (try? await self.mediaFile(for: reference)?.revision()) == fileRevision,
                  self.lyricsDisplay(savedDisplay, for: entry).duration == display.duration else { throw CancellationError() }
            try await library.saveDerived(result, identity: identity, kind: .lyrics, negativeFor: result == .notFound ? 86_400 : nil)
            return result
        }
    }

    func canLookupLyrics(for entry: QueueEntry) async -> Bool {
        let display = (try? await library?.displayVersion(for: entry.reference))?.display ?? entry.display
        return LyricsService.canLookup(lyricsDisplay(display, for: entry))
    }

    private func lyricsDisplay(_ display: TrackSnapshot, for entry: QueueEntry) -> TrackSnapshot {
        guard display.duration == nil, let playbackInstance, playbackInstance.current?.id == entry.id,
              let duration = playbackInstance.decodedFileDuration, duration.isFinite, duration > 0 else { return display }
        return TrackSnapshot(title: display.title, artists: display.artists, album: display.album, duration: duration)
    }

    func canLookUpCover(for reference: SourceItemRef) async -> Bool {
        guard CoverArtService.configured != nil,
              let source = sources.first(where: { $0.id == reference.sourceID }),
              source.kind == .local || source.kind == .webDAV,
              let indexed = try? await library?.displayVersion(for: reference) else { return false }
        return CoverArtService.canLookup(indexed.display)
    }

    func appleMusicArtwork(for reference: SourceItemRef) async -> MusicKit.Artwork? {
        guard let source = sources.first(where: { $0.id == reference.sourceID }),
              source.kind == .appleMusic, source.isBound else { return nil }
        if let cached = appleMusicArtworkCache[reference] { return cached }
        if appleMusicArtworkMisses.contains(reference) { return nil }
        let descriptor = MusicKitItemDescriptor(reference: reference, musicItemID: reference.remoteID)
        do {
            if let artwork = try await AppleMusicSource.song(descriptor).artwork {
                appleMusicArtworkCache[reference] = artwork
                return artwork
            }
            if !Task.isCancelled {
                appleMusicArtworkMisses.insert(reference)
            }
        } catch {
            if !Task.isCancelled, case PlaybackFailure.unavailable = error {
                appleMusicArtworkMisses.insert(reference)
            }
        }
        return nil
    }

    func appleMusicArtistArtwork(for scope: LibraryQuery.Scope, named name: String,
                                 representativeTrack: SourceItemRef) async -> MusicKit.Artwork? {
        guard let source = sources.first(where: { $0.id == representativeTrack.sourceID }),
              source.kind == .appleMusic, source.isBound else { return nil }
        if let cached = appleMusicArtistArtworkCache[scope] { return cached }
        if appleMusicArtistArtworkMisses.contains(scope) { return nil }
        do {
            if let artwork = try await AppleMusicSource.artistArtwork(named: name, representativeTrack: representativeTrack) {
                appleMusicArtistArtworkCache[scope] = artwork
                return artwork
            }
            if !Task.isCancelled {
                appleMusicArtistArtworkMisses.insert(scope)
            }
        } catch {
            // Do not cache cancellations or transient network failures as misses.
        }
        return nil
    }

    func artwork(for reference: SourceItemRef, pixels: Int, loadFromProvider: Bool,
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
            if try await store.createThumbnail(for: cached, pixels: bucket) { return (path, cached) }
        }
        let useProvider = loadFromProvider && source.isBound && (source.kind == .plex || source.kind == .appleMusic)
        guard file != nil || useProvider || lookupOnline else { return nil }
        let missVariant = lookupOnline ? "missing-online" : (useProvider ? "missing-provider" : "missing")
        let artwork = try await artworkRequests.load(identity, variant: missVariant) { @MainActor in
            if let cached = try await library.derived(TrackArtwork.self, identity: identity, kind: .artwork),
               FileManager.default.fileExists(atPath: store.directory.appending(component: cached.originalName()).path) {
                return cached
            }
            if try await library.derived(Bool.self, identity: identity, kind: .artwork, variant: missVariant) == true {
                return nil
            }
            var artwork: TrackArtwork?
            if let file {
                artwork = try await store.storeEmbedded(from: file, pixels: bucket)
            }
            var bytes: Data?
            if artwork == nil, useProvider, let plex = self.provider(for: source) as? PlexSource {
                bytes = try await plex.cover(for: reference)
            } else if artwork == nil, useProvider, source.kind == .appleMusic {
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
            if artwork == nil, bytes == nil, lookupOnline, source.kind == .local || source.kind == .webDAV,
               let service = CoverArtService.configured, let indexed {
                bytes = try await service.lookup(indexed.display)
            }

            try Task.checkCancellation()
            if let bytes { artwork = try await store.store(bytes, pixels: bucket) }
            try Task.checkCancellation()
            guard (try? await self.mediaFile(for: reference)?.revision()) == fileRevision,
                  try await library.displayVersion(for: reference)?.revision == indexed?.revision else { return nil }
            guard let result = artwork else {
                try await library.saveDerived(true, identity: identity, kind: .artwork, variant: missVariant, negativeFor: 86_400)
                return nil
            }
            try await library.saveDerived(result, identity: identity, kind: .artwork,
                                          file: result.originalName(), hash: result.hash)
            if useProvider || lookupOnline { self.artworkRevision += 1 }
            return result
        }
        guard let artwork else { return nil }
        let path = store.directory.appending(component: artwork.thumbnailName(at: bucket))
        if FileManager.default.fileExists(atPath: path.path) { return (path, artwork) }
        return try await store.createThumbnail(for: artwork, pixels: bucket) ? (path, artwork) : nil
    }

    private func offlineFile(for reference: SourceItemRef) async throws -> URL? {
        let wasDownloaded = downloaded.contains(reference)
        let file = try await library?.cachedFile(for: reference, in: offlineFolder)
        if wasDownloaded, file == nil { downloaded.remove(reference) }
        return file
    }

    private func mediaFile(for reference: SourceItemRef) async throws -> TrackFile? {
        if let cached = try await offlineFile(for: reference) {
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
        case .local:
            LocalSource(source: source, importedRoot: importedRoot(for: source), resources: resources) { [library, id = source.id] revisions in
                try await library?.localScanSnapshots(for: id, revisions: revisions) ?? [:]
            }
        case .webDAV:
            WebDAVSource(source: source, resources: resources, scanRequests: scanRequests(for: source.id)) {
                [weak self, bindingRevision = source.bindingRevision] reference, response in
                guard let bindingRevision else { return }
                Task(priority: .utility) { await self?.readPlaybackTags(response, for: reference, bindingRevision: bindingRevision) }
            }
        case .plex: PlexSource(source: source, resources: resources)
        case .appleMusic: AppleMusicSource(sourceID: source.id)
        }
    }

    private func scanRequests(for sourceID: UUID) -> WebDAVScanRequests {
        if let requests = webDAVScanRequests[sourceID] { return requests }
        let requests = WebDAVScanRequests()
        webDAVScanRequests[sourceID] = requests
        return requests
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
