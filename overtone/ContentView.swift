import SwiftUI
import UniformTypeIdentifiers

private enum LibraryPage: Hashable {
    case all, favorites, source(UUID), playlist(UUID), catalog
}

struct ContentView: View {
    let model: AppModel
    @State private var selection: LibraryPage? = .all
    private var page: LibraryPage { selection ?? .all }
    @State private var tracks: [LibraryTrack] = []
    @State private var search = ""
    @State private var catalogSearch = ""
    @State private var showsQueue = false
    @State private var showsSources = false
    @State private var reconnectingSource: Source?
    @State private var removingSource: Source?
    @State private var showsPlaylist = false
    @State private var playlistName = ""
    @State private var editingTrack: LibraryTrack?
    @State private var versionTrack: LibraryTrack?
    @State private var deletingPlaylist: UnifiedPlaylist?
    @State private var hasMoreSongs = false
    @State private var loadingMore = false
    @FocusState private var searchFocused: Bool

    private struct Query: Equatable {
        let page: LibraryPage
        let term: String
        let revision: Int
        let searchRevision: Int
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section("Library") {
                    destination(.all, "Songs", "music.note.list")
                    destination(.favorites, "Favorites", "heart")
                    if model.sources.contains(where: { $0.kind == .appleMusic && $0.isBound }) {
                        destination(.catalog, "Apple Music Catalog", "magnifyingglass")
                    }
                }
                Section("Sources") {
                    ForEach(model.sources) { source in
                        destination(.source(source.id), source.name, icon(source.kind))
                    }
                    Button("Add Source", systemImage: "plus") { showsSources = true }
                }
                Section("Playlists") {
                    ForEach(model.playlists) { playlist in
                        destination(.playlist(playlist.id), playlist.title, "music.note.list")
                            .contextMenu {
                                Button("Delete Playlist", systemImage: "trash", role: .destructive) {
                                    deletingPlaylist = playlist
                                }
                            }
                    }
                    Button("New Playlist", systemImage: "plus") { showsPlaylist = true }
                }
            }
            .navigationTitle("Overtone")
            #if os(macOS)
            .navigationSplitViewColumnWidth(min: 180, ideal: 220)
            #endif
        } detail: {
            library
                .navigationTitle(title)
                .toolbar {
                    if case let .source(id) = page, let source = model.sources.first(where: { $0.id == id }) {
                        sourceControls(source)
                    }
                    if model.hasCloudLibrary {
                        Menu("Library Space", systemImage: "icloud") {
                            Button("Open iCloud Library") { Task { await model.refreshCloudAccount(interactive: true) } }
                            if model.isUsingCloudLibrary {
                                Button("Open Local Library") { Task { await model.openLocalLibrary() } }
                            }
                        }
                    }
                    Button("Queue", systemImage: "list.bullet") { showsQueue.toggle() }
                    #if os(macOS)
                    Button("Focus Search", systemImage: "magnifyingglass") { searchFocused = true }
                        .keyboardShortcut("k")
                    #endif
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if model.playback.current != nil { PlayerBar(model: model) }
                }
                .inspector(isPresented: $showsQueue) {
                    QueueView(player: model.playback)
                }
        }
        .sheet(isPresented: $showsSources) { SourceSheet(model: model) }
        .sheet(item: $reconnectingSource) { SourceSheet(model: model, reconnecting: $0) }
        .confirmationDialog("Remove Source from All Devices?", isPresented: Binding(
            get: { removingSource != nil }, set: { if !$0 { removingSource = nil } }
        ), presenting: removingSource) { source in
            Button("Remove Source", role: .destructive) {
                if page == .source(source.id) { selection = .all }
                Task { await model.disconnectSource(source, onAllDevices: true) }
            }
        }
        .sheet(item: $editingTrack) { track in TrackEditor(model: model, track: track) }
        .sheet(item: $versionTrack) { track in TrackVersionsView(model: model, track: track) }
        .alert("New Playlist", isPresented: $showsPlaylist) {
            TextField("Name", text: $playlistName)
            Button("Cancel", role: .cancel) { playlistName = "" }
            Button("Create") {
                let name = playlistName.trimmingCharacters(in: .whitespacesAndNewlines)
                playlistName = ""
                if !name.isEmpty { Task { await model.createPlaylist(name) } }
            }
        }
        .confirmationDialog("Delete Playlist?", isPresented: Binding(
            get: { deletingPlaylist != nil }, set: { if !$0 { deletingPlaylist = nil } }
        ), presenting: deletingPlaylist) { playlist in
            Button("Delete \(playlist.title)", role: .destructive) {
                if page == .playlist(playlist.id) { selection = .all }
                Task { await model.removePlaylist(playlist.id) }
            }
        }
        .alert("Overtone", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK", role: .cancel) { model.error = nil }
        } message: {
            Text(model.error ?? "")
        }
        .task(id: query) {
            await load(page)
        }
        .onChange(of: page) { tracks = []; hasMoreSongs = false; search = ""; catalogSearch = "" }
    }

    @ViewBuilder private func sourceControls(_ source: Source) -> some View {
        if model.scanning == source.id {
            Button("Cancel Scan", systemImage: "xmark.circle") { model.cancelScan() }
        } else {
            if source.isBound {
                Button("Scan Source", systemImage: "arrow.clockwise") { model.scan(source) }
                    .disabled(model.scanning != nil)
            } else {
                Button("Connect on This Device", systemImage: "link") { reconnectingSource = source }
            }
            Menu("Source Options", systemImage: "ellipsis.circle") {
                if source.isBound, source.kind == .webDAV {
                    Picker("Scan Metadata", selection: Binding(get: { source.tagMode }, set: { mode in
                        Task { await model.setWebDAVTagMode(mode, for: source) }
                    })) { WebDAVTagPickerOptions() }
                }
                if source.isBound {
                    Button("Disconnect This Device", systemImage: "link.badge.plus") {
                        Task { await model.disconnectSource(source, onAllDevices: false) }
                    }
                }
                Button("Remove from All Devices", systemImage: "trash", role: .destructive) { removingSource = source }
            }
        }
    }

    private var library: some View {
        VStack(spacing: 0) {
            if page == .catalog {
                TextField("Search Apple Music", text: $search)
                    .focused($searchFocused)
                    .onSubmit { catalogSearch = search }
                    .textFieldStyle(.roundedBorder)
                    .padding()
            } else if case .playlist = page {
                EmptyView()
            } else {
                TextField("Search songs, artists, albums or pinyin", text: $search)
                    .focused($searchFocused)
                    .textFieldStyle(.roundedBorder)
                    .padding()
            }
            if tracks.isEmpty {
                ContentUnavailableView {
                    Label(search.isEmpty ? "No Songs" : "No Results", systemImage: "music.note.list")
                } description: {
                    if model.sources.isEmpty { Text("Add a source to build your library.") }
                } actions: {
                    if model.sources.isEmpty { Button("Add Source") { showsSources = true } }
                }
            } else {
                List {
                    ForEach(tracks) { track in
                        HStack {
                            Button { play(track) } label: {
                                HStack {
                                    TrackCover(model: model, reference: track.reference, points: 36)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(track.display.title)
                                        let subtitle = (track.display.artists + [track.display.album ?? ""]).filter { !$0.isEmpty }
                                        if !subtitle.isEmpty {
                                            Text(subtitle.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    if model.downloaded.contains(track.reference) {
                                        Image(systemName: "arrow.down.circle.fill").accessibilityLabel("Available Offline")
                                    } else if model.downloading == track.reference {
                                        ProgressView().controlSize(.small).accessibilityLabel("Downloading")
                                    }
                                    if track.favorite { Image(systemName: "heart.fill").accessibilityLabel("Favorite") }
                                    Text(track.source).font(.caption).foregroundStyle(.secondary)
                                    if !track.available { Image(systemName: "exclamationmark.circle").accessibilityLabel("Unavailable") }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("Add to Queue", systemImage: "text.badge.plus") { model.playback.enqueue(track.queueEntry) }
                                    .disabled(!track.available)
                                Button(track.favorite ? "Remove from Favorites" : "Add to Favorites", systemImage: "heart") {
                                    Task { await model.favorite(track) }
                                }
                                Menu("Rating", systemImage: "star") {
                                    ForEach(1...5, id: \.self) { rating in
                                        Button {
                                            Task { await model.rate(track, rating) }
                                        } label: {
                                            Label("\(rating) Stars", systemImage: track.rating == rating ? "star.fill" : "star")
                                        }
                                    }
                                    if track.rating != nil {
                                        Button("Clear Rating") { Task { await model.rate(track, nil) } }
                                    }
                                }
                                if track.available && track.reference.namespace != "catalog" {
                                    Button("Edit Metadata", systemImage: "pencil") { editingTrack = track }
                                }
                                if track.kind == .webDAV || track.kind == .plex {
                                    if model.downloading == track.reference {
                                        Button("Cancel Download", systemImage: "xmark.circle", action: model.cancelDownload)
                                    } else if model.downloaded.contains(track.reference) {
                                        Button("Remove Download", systemImage: "trash") { Task { await model.removeDownload(track) } }
                                    } else {
                                        Button("Download Original", systemImage: "arrow.down.circle") { model.download(track) }
                                            .disabled(model.downloading != nil || !track.available)
                                    }
                                }
                                if !model.playlists.isEmpty {
                                    Menu("Add to Playlist", systemImage: "music.note.list") {
                                        ForEach(model.playlists) { playlist in
                                            Button(playlist.title) { Task { await model.add(track, to: playlist.id) } }
                                        }
                                    }
                                }
                                if case let .playlist(playlist) = page {
                                    Button("Move Up", systemImage: "arrow.up") {
                                        Task { await model.movePlaylistItem(track.id, in: playlist, by: -1) }
                                    }
                                    .disabled(tracks.first?.id == track.id)
                                    Button("Move Down", systemImage: "arrow.down") {
                                        Task { await model.movePlaylistItem(track.id, in: playlist, by: 1) }
                                    }
                                    .disabled(tracks.last?.id == track.id)
                                    Button("Remove from Playlist", systemImage: "trash", role: .destructive) {
                                        Task { await model.removeItem(track.id) }
                                    }
                                }
                            }
                            if track.hasVersions {
                                Button("Versions", systemImage: "square.stack") { versionTrack = track }
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(.borderless)
                                    .help("Show Versions")
                            }
                        }
                    }
                    if hasMoreSongs {
                        Button("Load More Songs") { Task { await load(page, offset: tracks.count) } }
                            .disabled(loadingMore)
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private func destination(_ value: LibraryPage, _ title: String, _ icon: String) -> some View {
        NavigationLink(value: value) {
            Label(title, systemImage: icon)
        }

    }

    private var title: String {
        switch page {
        case .all: "Songs"
        case .favorites: "Favorites"
        case .catalog: "Apple Music Catalog"
        case let .source(id): model.sources.first { $0.id == id }?.name ?? "Source"
        case let .playlist(id): model.playlists.first { $0.id == id }?.title ?? "Playlist"
        }
    }

    private var query: Query {
        Query(page: page, term: page == .catalog ? catalogSearch : search, revision: model.revision,
              searchRevision: page != .catalog && !search.isEmpty ? model.searchRevision : 0)
    }

    private func load(_ page: LibraryPage, offset: Int = 0) async {
        let query = self.query
        if offset > 0 {
            guard !loadingMore else { return }
            loadingMore = true
        }
        defer { if offset > 0 { loadingMore = false } }
        let result: [LibraryTrack]
        switch page {
        case .catalog:
            result = catalogSearch.isEmpty ? [] : await model.catalog(catalogSearch)
        case let .playlist(id):
            result = await model.tracks(search: "", source: nil, favorites: false, playlist: id)
        case let .source(id):
            result = await model.tracks(search: search, source: id, favorites: false, playlist: nil, offset: offset)
        case .all, .favorites:
            result = await model.tracks(search: search, source: nil, favorites: page == .favorites, playlist: nil,
                                        offset: offset, foldVersions: page == .all && search.isEmpty)
        }
        guard !Task.isCancelled, query == self.query else { return }
        if offset == 0 { tracks = result } else { tracks += result }
        switch page {
        case .catalog, .playlist: hasMoreSongs = false
        default: hasMoreSongs = result.count == Library.pageSize
        }
    }

    private func play(_ track: LibraryTrack) {
        guard track.available || model.downloaded.contains(track.reference) else { model.error = "This track is unavailable on this device."; return }
        let playable = tracks.filter { $0.available || model.downloaded.contains($0.reference) }
        if let index = playable.firstIndex(where: { $0.id == track.id }) {
            model.playback.replace(with: playable.map(\.queueEntry), at: index)
        }
    }

    private func icon(_ kind: SourceKind) -> String {
        switch kind {
        case .local: "folder"
        case .webDAV: "network"
        case .plex: "server.rack"
        case .appleMusic: "music.note"
        }
    }
}

private struct TrackVersionsView: View {
    let model: AppModel
    let track: LibraryTrack

    @Environment(\.dismiss) private var dismiss
    @State private var versions: [Library.TrackVersion]?
    @State private var updating = false

    var body: some View {
        NavigationStack {
            List {
                Section("Selected Version") {
                    versionLabel(track)
                }
                if let versions {
                    versionSection("Grouped Versions", versions.filter(\.grouped))
                    versionSection("Possible Matches", versions.filter { !$0.grouped })
                    if versions.isEmpty { Text("No Other Versions").foregroundStyle(.secondary) }
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("Versions")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 430, minHeight: 300)
        #endif
        .task(id: model.revision) {
            let result = await model.versions(of: track)
            if !Task.isCancelled { versions = result }
        }
    }

    @ViewBuilder private func versionSection(_ title: LocalizedStringKey, _ items: [Library.TrackVersion]) -> some View {
        if !items.isEmpty {
            Section(title) {
                ForEach(items) { version in
                    HStack {
                        versionLabel(version.track)
                        Spacer()
                        Button("Play", systemImage: "play.fill") {
                            model.playback.replace(with: [version.track.queueEntry], at: 0)
                            dismiss()
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .disabled(!version.track.available && !model.downloaded.contains(version.track.reference))
                        Button(version.grouped ? "Separate" : "Group") {
                            updating = true
                            Task {
                                await model.setVersionGrouping(version, with: track, grouped: !version.grouped)
                                updating = false
                            }
                        }
                        .buttonStyle(.borderless)
                        .disabled(updating)
                    }
                }
            }
        }
    }

    private func versionLabel(_ version: LibraryTrack) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(version.display.title)
            let time = version.display.duration.map { Duration.seconds($0).formatted(.time(pattern: .minuteSecond)) }
            let subtitle = [version.source, version.display.album, time].compactMap { $0 }.filter { !$0.isEmpty }
            Text(subtitle.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct PlayerBar: View {
    let model: AppModel
    private var player: PlaybackCoordinator { model.playback }
    @State private var showsDetails = false
    @State private var showsNowPlaying = false
    @State private var scrubPosition: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if let entry = player.current {
                    let reference = entry.reference
                    let complete = model.downloaded.contains(reference)
                        || model.sources.contains { $0.id == reference.sourceID && $0.kind == .local }
                    TrackCover(model: model, reference: reference, points: 38, loadIfNeeded: complete)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(player.current?.display.title ?? "No Song Playing").font(.headline).lineLimit(1)
                    if let entry = player.current, !entry.display.artists.isEmpty {
                        Text(entry.display.artists.joined(separator: ", ")).font(.caption).lineLimit(1)
                    }
                }
                Spacer()
                Button("Previous", systemImage: "backward.end.fill", action: player.previous)
                Button(player.intent == .play ? "Pause" : "Play",
                       systemImage: player.intent == .play ? "pause.fill" : "play.fill", action: player.toggle)
                Button("Next", systemImage: "forward.end.fill", action: player.next)
                Button("Now Playing", systemImage: "music.note") { showsNowPlaying = true }
                    .disabled(player.current == nil)
                Button("Playback Details", systemImage: "slider.horizontal.3") { showsDetails.toggle() }
            }
            .labelStyle(.iconOnly)
            if player.duration > 0 {
                Slider(value: Binding(get: { min(scrubPosition ?? player.position, player.duration) },
                                      set: { scrubPosition = $0 }), in: 0...player.duration) { started in
                    if !started, let scrubPosition { player.seek(scrubPosition); self.scrubPosition = nil }
                }
                .accessibilityLabel("Playback Position")
                .disabled(player.phase == .preparing || player.phase == .resolving)
            }
            if let error = player.error { Text(error).font(.caption).foregroundStyle(.red) }
            else if player.phase == .buffering || player.phase == .preparing || player.phase == .resolving {
                ProgressView().controlSize(.small).accessibilityLabel("Preparing Audio")
            }
        }
        .padding()
        .background(.regularMaterial)
        .sheet(isPresented: $showsNowPlaying) { NowPlayingDetails(model: model) }
        .popover(isPresented: $showsDetails) {
            VStack(alignment: .leading, spacing: 12) {
                if let format = player.format { Text(format).font(.caption) }
                if player.format?.hasPrefix("Native") == true {
                    #if os(macOS)
                    Slider(value: Binding(get: { player.nativeVolume }, set: { player.nativeVolume = $0 }), in: 0...1) {
                        Text("Playback Volume")
                    }
                    #endif
                    Picker("Loudness Compensation", selection: Binding(get: { player.loudnessMode }, set: player.setLoudnessMode)) {
                        ForEach(LoudnessMode.allCases) { Text($0.rawValue.capitalized).tag($0) }
                    }
                    ForEach(Array(["Bass", "Mid", "Treble"].enumerated()), id: \.offset) { index, band in
                        Slider(value: Binding(get: { player.eq[index] }, set: { player.eq[index] = $0 }), in: -12...12) {
                            Text(band)
                        }
                        .accessibilityLabel(band)
                    }
                }
                Button("Stop Playback", systemImage: "stop", action: player.stop)
            }
            .padding()
            .frame(minWidth: 240)
        }
    }
}

private struct QueueView: View {
    @Bindable var player: PlaybackCoordinator

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Queue").font(.headline)
                Spacer()
                Button("Shuffle", systemImage: "shuffle", action: player.toggleShuffle)
                    .tint(player.shuffle ? .accentColor : .secondary)
                    .labelStyle(.iconOnly)
                Picker("Repeat", selection: $player.repeatMode) {
                    ForEach(PlaybackCoordinator.Repeat.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                }
                .fixedSize()
            }
            .padding()
            List(player.queue) { entry in
                Button { player.select(entry) } label: {
                    Label(entry.display.title, systemImage: player.current?.id == entry.id ? "speaker.wave.2" : "music.note")
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct TrackEditor: View {
    @Environment(\.dismiss) private var dismiss
    let model: AppModel
    let track: LibraryTrack
    @State private var field: TrackTextField = .title
    @State private var value = ""

    var body: some View {
        NavigationStack {
            Form {
                Picker("Field", selection: $field) {
                    ForEach(TrackTextField.allCases) { Text($0.rawValue.capitalized).tag($0) }
                }
                TextField(field.rawValue.capitalized, text: $value)
                Button("Use Source Value") { save(.inherit) }
                if field != .title { Button("Clear Field") { save(.clear) } }
            }
            .navigationTitle("Edit Metadata")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save(.set(value.trimmingCharacters(in: .whitespacesAndNewlines))) }
                        .disabled(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onChange(of: field, initial: true) {
                value = switch field {
                case .title: track.display.title
                case .artist: track.display.artists.joined(separator: ", ")
                case .album: track.display.album ?? ""
                }
            }
        }
        #if os(macOS)
        .frame(width: 360, height: 220)
        #endif
    }

    private func save(_ change: TrackTextChange) {
        Task { await model.setText(track, field: field, change: change); dismiss() }
    }
}

private struct WebDAVTagPickerOptions: View {
    var body: some View {
        Text("Paths Only").tag(WebDAVTagMode.paths)
        Text("NAS Tags (128 KiB)").tag(WebDAVTagMode.nas)
        Text("NAS Tags (256 KiB)").tag(WebDAVTagMode.nasLargerBudget)
    }
}

private struct SourceSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    let model: AppModel
    var reconnecting: Source? = nil
    @State private var importType: ImportType?
    @State private var inFlight: Task<Void, Never>?
    @State private var servers: [PlexAPI.Server] = []
    @State private var name = ""
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var tagMode: WebDAVTagMode = .paths
    @State private var error: String?

    private enum ImportType { case folder, files }

    var body: some View {
        NavigationStack {
            Form {
                if reconnecting == nil || reconnecting?.kind == .local {
                    Section("Local Music") {
                        Button("Reference Folder", systemImage: "folder") { importType = .folder }
                        Button("Import Audio Files", systemImage: "square.and.arrow.down") { importType = .files }
                    }
                }
                if reconnecting == nil || reconnecting?.kind == .webDAV {
                    Section("WebDAV") {
                        if reconnecting == nil { TextField("Name", text: $name) }
                        TextField("Server URL", text: $address)
                        TextField("Username", text: $username)
                        SecureField("Password", text: $password)
                        Picker("Scan Metadata", selection: $tagMode) { WebDAVTagPickerOptions() }
                        Button("Connect WebDAV") {
                            start {
                                await model.addWebDAV(name: name, address: address, username: username, password: password,
                                                      tagMode: tagMode, reconnecting: reconnecting)
                                dismiss()
                            }
                        }
                        .disabled(address.isEmpty)
                    }
                }
                if reconnecting == nil || reconnecting?.kind == .plex || reconnecting?.kind == .appleMusic {
                    Section("Online Services") {
                        if reconnecting == nil || reconnecting?.kind == .appleMusic {
                            Button("Connect Apple Music", systemImage: "music.note") {
                                start { await model.addAppleMusic(reconnecting: reconnecting); dismiss() }
                            }
                        }
                        if reconnecting == nil || reconnecting?.kind == .plex {
                            if servers.isEmpty {
                                Button("Authorize Plex", systemImage: "server.rack", action: authorizePlex)
                            } else {
                                ForEach(servers) { server in
                                    Button(server.name) { start { await model.addPlex(server, reconnecting: reconnecting); dismiss() } }
                                }
                            }
                        }
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .disabled(inFlight != nil)
            .overlay { if inFlight != nil { ProgressView().padding().background(.regularMaterial, in: .rect(cornerRadius: 8)) } }
            .navigationTitle(reconnecting?.name ?? "Add Source")
            .onAppear {
                if let reconnecting {
                    address = reconnecting.endpoint?.absoluteString ?? ""
                    tagMode = reconnecting.tagMode
                }
            }
            .toolbar { Button("Done", action: { dismiss() }) }
            .fileImporter(isPresented: Binding(get: { importType != nil }, set: { if !$0 { importType = nil } }),
                          allowedContentTypes: importType == .folder ? [.folder] : [.audio] + [UTType(filenameExtension: "opus")].compactMap { $0 },
                          allowsMultipleSelection: importType == .files) { result in
                switch result {
                case let .success(urls):
                    start {
                        if let first = urls.first, first.hasDirectoryPath { await model.addFolder(first, reconnecting: reconnecting) }
                        else { await model.importFiles(urls, reconnecting: reconnecting) }
                        dismiss()
                    }
                case let .failure(failure): error = safeDescription(failure)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 410, minHeight: 470)
        #endif
        .onDisappear { inFlight?.cancel() }
    }

    private func start(_ operation: @escaping @MainActor () async -> Void) {
        inFlight = Task {
            defer { inFlight = nil }
            await operation()
        }
    }

    private func authorizePlex() {
        start {
            do {
                let pin = try await PlexAPI.pin()
                openURL(pin.authorizationURL)
                servers = try await PlexAPI.servers(for: pin).filter { reconnecting == nil || $0.sourceID == reconnecting?.id }
                if servers.isEmpty { error = "No Plex music servers were found." }
            } catch is CancellationError {}
            catch { self.error = safeDescription(error) }
        }
    }
}
