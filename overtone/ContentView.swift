import OvertoneCore
import SwiftUI
import UniformTypeIdentifiers

private enum LibraryPage: Hashable {
    case all, favorites, source(UUID), playlist(UUID), collections(LibraryCollectionKind)
}

private enum SearchScope: Hashable {
    case library, appleMusic
}

private extension LibraryCollectionKind {
    var title: String { self == .albums ? "Albums" : "Artists" }
    var icon: String { self == .albums ? "square.stack" : "music.mic" }
}

enum PlaybackInspectorPanel: Hashable {
    case queue, lyrics
}

struct ContentView: View {
    let model: AppModel
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    @State private var selection: LibraryPage? = .all
    private var page: LibraryPage { selection ?? .all }
    @State private var tracks: [LibraryTrack] = []
    @State private var collections: [LibraryCollection] = []
    @State private var selectedCollection: LibraryCollection?
    @State private var search = ""
    @State private var searchScope: SearchScope = .library
    @State private var isSearchPresented = false
    @FocusState private var macSearchFocused: Bool
    @State private var isLoading = false
    @State private var showsPlaybackInspector = false
    @State private var inspectorPanel: PlaybackInspectorPanel = .queue
    @State private var showsNowPlaying = false
    @State private var showsSources = false
    @State private var reconnectingSource: Source?
    @State private var removingSource: Source?
    @State private var showsPlaylist = false
    @State private var playlistName = ""
    @State private var editingTrack: LibraryTrack?
    @State private var statisticsTrack: LibraryTrack?
    @State private var versionTrack: LibraryTrack?
    @State private var deletingPlaylist: UnifiedPlaylist?
    @State private var hasMoreSongs = false
    @State private var loadingMore = false
    @State private var hoveredTrackID: UUID?
    @State private var hoveredCollectionID: LibraryQuery.Scope?

    private struct Query: Equatable {
        let page: LibraryPage
        let collection: LibraryQuery.Scope?
        let term: String
        let scope: SearchScope
        let revision: Int
        let searchRevision: Int
    }

    private var hasAppleMusic: Bool {
        model.sources.contains { $0.kind == .appleMusic && $0.isBound }
    }

    private var isCatalogSearch: Bool {
        hasAppleMusic && searchScope == .appleMusic && !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        rootContent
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
            .sheet(item: $statisticsTrack) { track in
                NavigationStack {
                    Form { PlexStatisticsView(model: model, reference: track.reference, showsStatus: true) }
                        .formStyle(.grouped)
                        .navigationTitle(track.display.title)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) { Button("Done") { statisticsTrack = nil } }
                        }
                }
                #if os(macOS)
                .frame(minWidth: 340, minHeight: 185)
                #endif
            }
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
            .onChange(of: page) {
                showCollection(nil)
                searchScope = .library
            }
    }

    @ViewBuilder private var rootContent: some View {
        #if os(macOS)
        HStack(spacing: 0) {
            NavigationSplitView {
                sidebar
            } detail: {
                detailView
            }
            if showsPlaybackInspector {
                Divider()
                PlaybackInspector(model: model, panel: $inspectorPanel)
                    .frame(width: 300)
                    .background(.regularMaterial)
                    .ignoresSafeArea(.container, edges: .top)
                    .transition(.move(edge: .trailing))
            }
        }
        .animation(.snappy(duration: 0.22), value: showsPlaybackInspector)
        #else
        NavigationSplitView {
            sidebar
        } detail: {
            detailView
        }
        .inspector(isPresented: $showsPlaybackInspector) {
            PlaybackInspector(model: model, panel: $inspectorPanel)
                .inspectorColumnWidth(min: 260, ideal: 300, max: 380)
        }
        .fullScreenCover(isPresented: $showsNowPlaying) {
            NowPlayingDetails(model: model)
        }
        #endif
    }

    private var detailView: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            macOSHeaderBar
            #endif
            if hasAppleMusic && (!search.isEmpty || searchScope == .appleMusic) {
                HStack {
                    Picker("Search Scope", selection: $searchScope) {
                        Text("Library").tag(SearchScope.library)
                        Text("Apple Music").tag(SearchScope.appleMusic)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 260)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                Divider()
            }
            library
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #if !os(macOS)
        .navigationTitle(title)
        .searchable(text: $search, isPresented: $isSearchPresented, prompt: searchPrompt)
        .toolbar { detailToolbar }
        #endif
        .onChange(of: search) {
            if search.isEmpty && searchScope == .appleMusic {
                searchScope = .library
            }
        }
        .background {
            #if os(macOS)
            Button("") { macSearchFocused = true }
                .keyboardShortcut("k")
                .hidden()
            #endif
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if model.playback.current != nil {
                PlayerBar(
                    model: model,
                    showsInspector: $showsPlaybackInspector,
                    inspectorPanel: $inspectorPanel,
                    showsNowPlaying: $showsNowPlaying
                )
            }
        }
    }

    #if os(macOS)
    private var macOSHeaderBar: some View {
        HStack(spacing: 12) {
            if case let .collections(kind) = page, selectedCollection != nil {
                Button {
                    showCollection(nil)
                } label: {
                    Image(systemName: "chevron.backward")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .overtoneGlass(in: Circle())
                .accessibilityLabel(kind.title)
            }

            Text(title)
                .font(.title3.weight(.bold))
                .lineLimit(1)

            Spacer(minLength: 12)

            if case let .source(id) = page,
               let source = model.sources.first(where: { $0.id == id }),
               model.scanning == source.id {
                Button("Cancel Scan", systemImage: "xmark.circle") { model.cancelScan() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }

            Menu {
                moreMenuItems
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .overtoneGlass(in: Circle())
            .help("More Actions")

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                TextField(searchPrompt, text: $search)
                    .textFieldStyle(.plain)
                    .focused($macSearchFocused)
                if !search.isEmpty {
                    Button {
                        search = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear Search")
                }
            }
            .padding(.horizontal, 12)
            .frame(width: 240, height: 32)
            .overtoneGlass(in: Capsule())
        }
        .padding(.horizontal, 18)
        .padding(.top, 10)
        .padding(.bottom, 10)
    }
    #endif

    @ViewBuilder private var moreMenuItems: some View {
        if case let .source(id) = page, let source = model.sources.first(where: { $0.id == id }) {
            sourceMenuItems(source)
            Divider()
        }
        if model.hasCloudLibrary {
            Menu("Library Space", systemImage: "icloud") {
                Button("Open iCloud Library") { Task { await model.refreshCloudAccount(interactive: true) } }
                if model.isUsingCloudLibrary {
                    Button("Open Local Library") { Task { await model.openLocalLibrary() } }
                }
            }
            Divider()
        }
        #if os(macOS)
        Button("Now Playing Window", systemImage: "pip.enter") {
            openWindow(id: "now-playing")
        }
        Divider()
        #endif
        Button("Add Source…", systemImage: "plus") { showsSources = true }
        Button("New Playlist…", systemImage: "music.note.list") { showsPlaylist = true }
    }

    @ToolbarContentBuilder private var detailToolbar: some ToolbarContent {
        if case let .collections(kind) = page, selectedCollection != nil {
            ToolbarItem(placement: .navigation) {
                Button(kind.title, systemImage: "chevron.backward") { showCollection(nil) }
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if case let .source(id) = page,
               let source = model.sources.first(where: { $0.id == id }),
               model.scanning == source.id {
                Button("Cancel Scan", systemImage: "xmark.circle") { model.cancelScan() }
            }
            Menu {
                moreMenuItems
            } label: {
                Label("More", systemImage: "ellipsis")
            }
            .menuIndicator(.hidden)
            .help("More Actions")
        }
    }

    private var sidebar: some View {
        List(selection: $selection) {
            Section("Library") {
                destination(.all, "Songs", "music.note.list")
                destination(.collections(.albums), "Albums", "square.stack")
                destination(.collections(.artists), "Artists", "music.mic")
                destination(.favorites, "Favorites", "heart")
            }
            Section {
                ForEach(model.sources) { source in
                    NavigationLink(value: LibraryPage.source(source.id)) {
                        HStack(spacing: 8) {
                            Label(source.name, systemImage: source.kind.symbolName)
                            Spacer()
                            Circle()
                                .fill(source.isBound ? source.kind.badgeColor.opacity(0.9) : Color.orange.opacity(0.75))
                                .frame(width: 7, height: 7)
                                .accessibilityHidden(true)
                        }
                    }
                }
                if model.sources.isEmpty {
                    Button("Add Source", systemImage: "plus") { showsSources = true }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                }
            } header: {
                HStack {
                    Text("Sources")
                    Spacer()
                    Button { showsSources = true } label: {
                        Image(systemName: "plus")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Add Source")
                    .help("Add Source")
                }
            }
            Section {
                ForEach(model.playlists) { playlist in
                    destination(.playlist(playlist.id), playlist.title, "music.note.list")
                        .contextMenu {
                            Button("Delete Playlist", systemImage: "trash", role: .destructive) {
                                deletingPlaylist = playlist
                            }
                        }
                }
                if model.playlists.isEmpty {
                    Button("New Playlist", systemImage: "plus") { showsPlaylist = true }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                }
            } header: {
                HStack {
                    Text("Playlists")
                    Spacer()
                    Button { showsPlaylist = true } label: {
                        Image(systemName: "plus")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("New Playlist")
                    .help("New Playlist")
                }
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("Overtone")
        #if os(macOS)
        .navigationSplitViewColumnWidth(min: 195, ideal: 225)
        #endif
    }

    @ViewBuilder private func sourceMenuItems(_ source: Source) -> some View {
        if model.scanning == source.id {
            Button("Cancel Scan", systemImage: "xmark.circle") { model.cancelScan() }
        } else {
            if source.isBound {
                Button("Scan Source", systemImage: "arrow.clockwise") { model.scan(source) }
                    .disabled(model.scanning != nil)
            } else {
                Button("Connect on This Device", systemImage: "link") { reconnectingSource = source }
            }
            if source.isBound, source.kind == .webDAV {
                Picker("Scan Metadata", selection: Binding(get: { source.tagMode }, set: { mode in
                    Task { await model.setWebDAVTagMode(mode, for: source) }
                })) { WebDAVTagPickerOptions() }
            }
            if source.isBound, source.kind == .plex {
                Toggle("Prefer MP3 Transcoding", isOn: Binding(get: { source.prefersPlexMP3 }, set: { enabled in
                    Task { await model.setPlexMP3(enabled, for: source) }
                }))
            }
            if source.isBound {
                Button("Disconnect This Device", systemImage: "link.badge.plus") {
                    Task { await model.disconnectSource(source, onAllDevices: false) }
                }
            }
            Button("Remove from All Devices", systemImage: "trash", role: .destructive) { removingSource = source }
        }
    }

    @ViewBuilder private var library: some View {
        if !isCatalogSearch, case let .collections(kind) = page, selectedCollection == nil {
            collectionGrid(kind)
        } else if isLoading && tracks.isEmpty {
            ProgressView(isCatalogSearch ? "Searching Apple Music…" : "Loading…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if tracks.isEmpty {
            ContentUnavailableView {
                Label(emptyStateTitle, systemImage: isCatalogSearch ? "magnifyingglass" : "music.note.list")
            } description: {
                if model.sources.isEmpty {
                    Text("Add a local folder, WebDAV server, Plex library, or Apple Music to build your library.")
                }
            } actions: {
                if model.sources.isEmpty {
                    Button("Add Source") { showsSources = true }
                        .buttonStyle(.borderedProminent)
                } else if hasAppleMusic && !search.isEmpty && searchScope == .library {
                    Button("Search Apple Music", systemImage: "magnifyingglass") {
                        searchScope = .appleMusic
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        } else {
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(tracks) { track in
                        trackRow(track)
                    }
                    if hasMoreSongs {
                        Button("Load More Songs") { Task { await load(page, offset: tracks.count) } }
                            .buttonStyle(.bordered)
                            .disabled(loadingMore)
                            .padding(.vertical, 16)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
        }
    }

    private var emptyStateTitle: String {
        search.isEmpty ? "No Songs" : "No Results"
    }

    private func trackRow(_ track: LibraryTrack) -> some View {
        let isCurrent = model.playback.current?.reference == track.reference
        let isPlayingCurrent = isCurrent && model.playback.intent == .play
        let isHovered = hoveredTrackID == track.id
        let isDownloaded = model.downloaded.contains(track.reference)

        return HStack(spacing: 12) {
            Button { play(track) } label: {
                HStack(spacing: 12) {
                    ZStack {
                        TrackCover(model: model, reference: track.reference, points: 42, loadFromProvider: true)
                        if isCurrent || isHovered {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(.black.opacity(0.45))
                            Image(systemName: isPlayingCurrent ? "waveform" : "play.fill")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(width: 42, height: 42)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.display.title)
                            .font(.body.weight(isCurrent ? .semibold : .regular))
                            .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                            .lineLimit(1)
                        let subtitle = (track.display.artists + [track.display.album ?? ""]).filter { !$0.isEmpty }
                        if !subtitle.isEmpty {
                            Text(subtitle.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 8) {
                        if !track.available && !isDownloaded {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .accessibilityLabel("Unavailable")
                        }
                        if isDownloaded {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Available Offline")
                        } else if model.downloading == track.reference {
                            ProgressView().controlSize(.small).accessibilityLabel("Downloading")
                        }
                        if track.favorite {
                            Image(systemName: "heart.fill")
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                                .accessibilityLabel("Favorite")
                        }
                        SourceBadgePill(kind: track.kind, text: track.source)
                        if let duration = track.display.duration, duration.isFinite, duration > 0 {
                            Text(Duration.seconds(duration.rounded(.down)).formatted(.time(pattern: .minuteSecond)))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 36, alignment: .trailing)
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu { trackContextMenu(track) }

            if track.hasVersions {
                Button("Versions", systemImage: "square.stack") { versionTrack = track }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Show Versions")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isCurrent ? Color.accentColor.opacity(0.08) : (isHovered ? Color.primary.opacity(0.04) : .clear))
        )
        #if os(macOS)
        .onHover { hoveredTrackID = $0 ? track.id : nil }
        #endif
    }

    @ViewBuilder private func trackContextMenu(_ track: LibraryTrack) -> some View {
        Button("Add to Queue", systemImage: "text.badge.plus") { model.playback.enqueue(track.queueEntry) }
            .disabled(!track.available && !model.downloaded.contains(track.reference))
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
        if track.kind == .plex {
            Button("Plex Statistics", systemImage: "chart.bar") { statisticsTrack = track }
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

    @ViewBuilder private func collectionGrid(_ kind: LibraryCollectionKind) -> some View {
        if collections.isEmpty {
            ContentUnavailableView(search.isEmpty ? "No \(kind.title)" : "No Results", systemImage: kind.icon)
        } else if kind == .albums {
            let columns = [GridItem(.adaptive(minimum: 156, maximum: 196), spacing: 20)]
            ScrollView {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 24) {
                    ForEach(collections) { collection in
                        albumCard(collection)
                    }
                }
                .padding(20)

                if hasMoreSongs {
                    Button("Load More") { Task { await load(page, offset: collections.count) } }
                        .buttonStyle(.bordered)
                        .disabled(loadingMore)
                        .padding(.bottom, 20)
                }
            }
        } else {
            let columns = [GridItem(.adaptive(minimum: 132, maximum: 168), spacing: 20)]
            ScrollView {
                LazyVGrid(columns: columns, spacing: 24) {
                    ForEach(collections) { collection in
                        artistCard(collection)
                    }
                }
                .padding(20)

                if hasMoreSongs {
                    Button("Load More") { Task { await load(page, offset: collections.count) } }
                        .buttonStyle(.bordered)
                        .disabled(loadingMore)
                        .padding(.bottom, 20)
                }
            }
        }
    }

    private func albumCard(_ collection: LibraryCollection) -> some View {
        let isHovered = hoveredCollectionID == collection.id
        let palette = OvertoneTheme.palette(for: collection.title + collection.source)
        let sourceKind = sourceKind(for: collection)
        let trackCount: Int? = if case let .album(album) = collection.summary { album.trackCount } else { nil }
        let artistLine: String = if case let .album(album) = collection.summary, !album.albumArtists.isEmpty {
            album.albumArtists.joined(separator: ", ")
        } else {
            collection.source
        }

        return Button { showCollection(collection) } label: {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .bottomTrailing) {
                    ZStack {
                        LinearGradient(colors: palette, startPoint: .topLeading, endPoint: .bottomTrailing)
                        Image(systemName: "square.stack.fill")
                            .font(.system(size: 42, weight: .light))
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    .aspectRatio(1, contentMode: .fit)
                    .clipShape(.rect(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(.white.opacity(0.14), lineWidth: 0.5)
                    }
                    .shadow(color: .black.opacity(isHovered ? 0.22 : 0.12), radius: isHovered ? 12 : 6, y: 4)

                    if isHovered {
                        Image(systemName: "play.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(Color.accentColor, in: Circle())
                            .shadow(radius: 4, y: 2)
                            .padding(10)
                            .transition(.scale.combined(with: .opacity))
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(collection.title)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(artistLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        SourceBadgePill(kind: sourceKind, text: collection.source)
                        if let trackCount {
                            Text("\(trackCount)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .onHover { hovering in
            withAnimation(.snappy(duration: 0.16)) {
                hoveredCollectionID = hovering ? collection.id : nil
            }
        }
        #endif
    }

    private func artistCard(_ collection: LibraryCollection) -> some View {
        let isHovered = hoveredCollectionID == collection.id
        let palette = OvertoneTheme.palette(for: collection.title)
        let sourceKind = sourceKind(for: collection)

        return Button { showCollection(collection) } label: {
            VStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(LinearGradient(colors: palette, startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 108, height: 108)
                        .shadow(color: .black.opacity(isHovered ? 0.22 : 0.12), radius: isHovered ? 10 : 6, y: 3)
                        .scaleEffect(isHovered ? 1.03 : 1.0)
                    Text(OvertoneTheme.initials(for: collection.title))
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.92))
                }

                VStack(spacing: 4) {
                    Text(collection.title)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    SourceBadgePill(kind: sourceKind, text: collection.source)
                }
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .onHover { hovering in
            withAnimation(.snappy(duration: 0.16)) {
                hoveredCollectionID = hovering ? collection.id : nil
            }
        }
        #endif
    }

    private func sourceKind(for collection: LibraryCollection) -> SourceKind? {
        switch collection.scope {
        case let .album(sourceID, _), let .artist(sourceID, _), let .source(sourceID):
            model.sources.first { $0.id == sourceID }?.kind
        default:
            nil
        }
    }

    private var searchPrompt: String {
        if searchScope == .appleMusic { return "Search Apple Music" }
        if case let .collections(kind) = page, selectedCollection == nil { return "Search \(kind.title)" }
        return hasAppleMusic ? "Search library or Apple Music" : "Search songs, artists, albums or pinyin"
    }

    private func showCollection(_ collection: LibraryCollection?) {
        selectedCollection = collection
        collections = []
        tracks = []
        hasMoreSongs = false
        search = ""
    }

    private func destination(_ value: LibraryPage, _ title: String, _ icon: String) -> some View {
        NavigationLink(value: value) {
            Label(title, systemImage: icon)
        }
    }

    private var title: String {
        if isCatalogSearch { return "Apple Music" }
        return switch page {
        case .all: "Songs"
        case .favorites: "Favorites"
        case let .source(id): model.sources.first { $0.id == id }?.name ?? "Source"
        case let .playlist(id): model.playlists.first { $0.id == id }?.title ?? "Playlist"
        case let .collections(kind): selectedCollection?.title ?? kind.title
        }
    }

    private var query: Query {
        Query(page: page, collection: selectedCollection?.scope, term: search, scope: searchScope,
              revision: isCatalogSearch ? 0 : model.revision,
              searchRevision: !isCatalogSearch && !search.isEmpty ? model.searchRevision : 0)
    }

    private func load(_ page: LibraryPage, offset: Int = 0) async {
        let query = self.query
        if offset > 0 {
            guard !loadingMore else { return }
            loadingMore = true
        } else {
            isLoading = true
            if isCatalogSearch { tracks = [] }
        }
        defer {
            if offset > 0 { loadingMore = false }
            else if query == self.query { isLoading = false }
        }
        if isCatalogSearch {
            let trimmed = search.trimmingCharacters(in: .whitespacesAndNewlines)
            try? await Task.sleep(for: .milliseconds(320))
            guard !Task.isCancelled, query == self.query else { return }
            let result = trimmed.isEmpty ? [] : await model.catalog(trimmed)
            guard !Task.isCancelled, query == self.query else { return }
            tracks = result
            hasMoreSongs = false
            return
        }
        if case let .collections(kind) = page, selectedCollection == nil {
            let result = await model.collections(kind, search: search, offset: offset)
            guard !Task.isCancelled, query == self.query else { return }
            if offset == 0 { collections = result } else { collections += result }
            hasMoreSongs = result.count == Library.pageSize
            return
        }
        let result: [LibraryTrack]
        switch page {
        case let .playlist(id):
            result = await model.tracks(LibraryQuery(scope: .playlist(id)))
        case let .source(id):
            result = await model.tracks(LibraryQuery(scope: .source(id), search: search, offset: offset))
        case .collections:
            guard let selectedCollection else { return }
            result = await model.tracks(LibraryQuery(scope: selectedCollection.scope, search: search, offset: offset))
        case .all, .favorites:
            let scope: LibraryQuery.Scope = page == .favorites ? .favorites : .songs
            result = await model.tracks(LibraryQuery(scope: scope, search: search, offset: offset))
        }
        guard !Task.isCancelled, query == self.query else { return }
        if offset == 0 { tracks = result } else { tracks += result }
        switch page {
        case .playlist: hasMoreSongs = false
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
    @Binding var showsInspector: Bool
    @Binding var inspectorPanel: PlaybackInspectorPanel
    @Binding var showsNowPlaying: Bool
    private var player: PlaybackCoordinator { model.playback }
    @Environment(\.dynamicTypeSize) private var typeSize
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    @State private var showsVolumeSettings = false
    @State private var showsError = false

    private var compact: Bool {
        #if os(iOS)
        horizontalSizeClass == .compact || typeSize.isAccessibilitySize
        #else
        false
        #endif
    }

    var body: some View {
        Group {
            if compact {
                compactBar
                    .overtoneGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            } else {
                appleMusicCapsuleBar
                    .overtoneGlass(in: Capsule())
            }
        }
        .shadow(color: .black.opacity(0.12), radius: 16, y: 6)
        .padding(.horizontal, compact ? 12 : 20)
        .padding(.bottom, compact ? 8 : 14)
    }

    private var compactBar: some View {
        HStack(spacing: 10) {
            Button { showsNowPlaying = true } label: {
                HStack(spacing: 10) {
                    if let entry = player.current {
                        TrackCover(model: model, reference: entry.reference, points: 40, loadFromProvider: true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.display.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            if !entry.display.artists.isEmpty {
                                Text(entry.display.artists.joined(separator: ", "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if player.error != nil {
                errorButton
            }
            Button(action: player.toggle) {
                Image(systemName: player.intent == .play ? "pause.fill" : "play.fill")
                    .font(.body.weight(.semibold))
                    .frame(minWidth: 40, minHeight: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.intent == .play ? "Pause" : "Play")

            Button(action: player.next) {
                Image(systemName: "forward.fill")
                    .font(.body)
                    .frame(minWidth: 40, minHeight: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Next")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // Apple Music-inspired floating capsule bar:
    // [ Shuffle  Prev  Play/Pause  Next  Repeat | Artwork + Track + Hairline Scrubber | Lyrics  Queue  Volume ]
    private var appleMusicCapsuleBar: some View {
        HStack(spacing: 14) {
            // Left: Transport Controls (larger, generous touch/click targets)
            HStack(spacing: 12) {
                Button(action: player.toggleShuffle) {
                    Image(systemName: "shuffle")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(player.shuffle ? Color.accentColor : Color.secondary)
                        .frame(width: 28, height: 28)
                        .background(player.shuffle ? Color.accentColor.opacity(0.14) : .clear, in: Circle())
                }
                .accessibilityLabel("Shuffle")
                .help("Shuffle")

                Button(action: player.previous) {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 30, height: 30)
                }
                .accessibilityLabel("Previous")

                Button(action: player.toggle) {
                    Image(systemName: player.intent == .play ? "pause.fill" : "play.fill")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(.primary)
                        .frame(width: 34, height: 34)
                }
                .accessibilityLabel(player.intent == .play ? "Pause" : "Play")

                Button(action: player.next) {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 30, height: 30)
                }
                .accessibilityLabel("Next")

                Button(action: cycleRepeatMode) {
                    Image(systemName: repeatIcon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(player.repeatMode == .off ? Color.secondary : Color.accentColor)
                        .frame(width: 28, height: 28)
                        .background(player.repeatMode == .off ? .clear : Color.accentColor.opacity(0.14), in: Circle())
                }
                .accessibilityLabel("Repeat \(player.repeatMode.rawValue)")
                .help("Repeat")
            }
            .buttonStyle(.plain)

            // Center: Clickable Artwork + Title/Artist + Integrated Hairline Scrubber
            if let entry = player.current {
                HStack(spacing: 10) {
                    Button { openNowPlaying() } label: {
                        TrackCover(model: model, reference: entry.reference, points: 40, loadFromProvider: true)
                            .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
                    }
                    .buttonStyle(.plain)
                    .help("Open Now Playing Window")

                    VStack(alignment: .leading, spacing: 2) {
                        Button { openNowPlaying() } label: {
                            HStack(spacing: 6) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(entry.display.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    let subtitle = [
                                        entry.display.artists.joined(separator: ", "),
                                        entry.display.album ?? ""
                                    ].filter { !$0.isEmpty }.joined(separator: " — ")
                                    if !subtitle.isEmpty {
                                        Text(subtitle)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 4)
                                if player.phase == .buffering || player.phase == .preparing || player.phase == .resolving {
                                    ProgressView()
                                        .controlSize(.small)
                                        .accessibilityLabel("Preparing Audio")
                                }
                                if player.error != nil {
                                    errorButton
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens Now Playing")

                        PlaybackScrubber(
                            player: player,
                            waveform: nil,
                            showsTimeLabels: false,
                            hairlineHeight: 3
                        )
                    }
                }
                .frame(minWidth: 120, maxWidth: 320)
                .layoutPriority(1)
            }

            // Right: Lyrics, Queue (controls right Inspector) & Volume/Audio Settings
            HStack(spacing: 8) {
                Button { toggleInspector(.lyrics) } label: {
                    let active = showsInspector && inspectorPanel == .lyrics
                    Image(systemName: active ? "quote.bubble.fill" : "quote.bubble")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(active ? Color.accentColor : Color.primary.opacity(0.85))
                        .frame(width: 34, height: 34)
                        .background(active ? Color.accentColor.opacity(0.14) : .clear, in: Circle())
                }
                .accessibilityLabel("Lyrics")
                .help("Toggle Lyrics Sidebar")

                Button { toggleInspector(.queue) } label: {
                    let active = showsInspector && inspectorPanel == .queue
                    Image(systemName: "list.bullet")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(active ? Color.accentColor : Color.primary.opacity(0.85))
                        .frame(width: 34, height: 34)
                        .background(active ? Color.accentColor.opacity(0.14) : .clear, in: Circle())
                }
                .accessibilityLabel("Up Next Queue")
                .help("Toggle Queue Sidebar")

                Button { showsVolumeSettings.toggle() } label: {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.85))
                        .frame(width: 34, height: 34)
                }
                .accessibilityLabel("Volume and Audio Settings")
                .help("Volume & Audio Settings")
                .popover(isPresented: $showsVolumeSettings) { PlaybackSettings(player: player) }
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func openNowPlaying() {
        #if os(macOS)
        openWindow(id: "now-playing")
        #else
        showsNowPlaying = true
        #endif
    }

    private func toggleInspector(_ target: PlaybackInspectorPanel) {
        withAnimation(.snappy(duration: 0.22)) {
            if showsInspector && inspectorPanel == target {
                showsInspector = false
            } else {
                inspectorPanel = target
                showsInspector = true
            }
        }
    }

    private var errorButton: some View {
        Button { showsError.toggle() } label: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Playback Error")
        .popover(isPresented: $showsError) {
            VStack(alignment: .leading, spacing: 6) {
                Label("Playback Issue", systemImage: "exclamationmark.triangle.fill")
                    .font(.headline)
                    .foregroundStyle(.orange)
                Text(player.error ?? "")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding()
            .frame(width: 240, alignment: .leading)
        }
    }

    private var repeatIcon: String {
        player.repeatMode == .one ? "repeat.1" : "repeat"
    }

    private func cycleRepeatMode() {
        switch player.repeatMode {
        case .off: player.repeatMode = .all
        case .all: player.repeatMode = .one
        case .one: player.repeatMode = .off
        }
    }
}

private struct PlaybackInspector: View {
    let model: AppModel
    @Binding var panel: PlaybackInspectorPanel

    var body: some View {
        VStack(spacing: 0) {
            switch panel {
            case .queue:
                QueueView(model: model, player: model.playback)
            case .lyrics:
                if let entry = model.playback.current {
                    TrackLyricsPanel(model: model, entry: entry)
                        .id(entry.id)
                        .padding(16)
                } else {
                    ContentUnavailableView("No Song Playing", systemImage: "music.note")
                }
            }
        }
    }
}

private struct QueueView: View {
    let model: AppModel
    @Bindable var player: PlaybackCoordinator
    @State private var hoveredID: UUID?

    var body: some View {
        VStack(spacing: 0) {
            // Apple Music-style solid pill toggles
            HStack(spacing: 10) {
                Button(action: player.toggleShuffle) {
                    Image(systemName: "shuffle")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(player.shuffle ? Color.white : Color.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 32)
                        .background(
                            Capsule().fill(player.shuffle ? Color.primary : Color.primary.opacity(0.08))
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Shuffle")
                .help("Shuffle")

                Button {
                    switch player.repeatMode {
                    case .off: player.repeatMode = .all
                    case .all: player.repeatMode = .one
                    case .one: player.repeatMode = .off
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: player.repeatMode == .one ? "repeat.1" : "repeat")
                            .font(.subheadline.weight(.semibold))
                        if player.repeatMode != .off {
                            Text(player.repeatMode.rawValue.capitalized)
                                .font(.caption.weight(.semibold))
                        }
                    }
                    .foregroundStyle(player.repeatMode == .off ? Color.primary : Color.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 32)
                    .background(
                        Capsule().fill(player.repeatMode == .off ? Color.primary.opacity(0.08) : Color.primary)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Repeat \(player.repeatMode.rawValue)")
                .help("Repeat: \(player.repeatMode.rawValue.capitalized)")
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 12)

            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Up Next")
                        .font(.headline)
                    if !player.queue.isEmpty {
                        Text("\(player.queue.count) Songs")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if !player.queue.isEmpty {
                    Button("Clear") { player.stop() }
                        .buttonStyle(.plain)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)

            Divider()
                .padding(.horizontal, 14)

            if player.queue.isEmpty {
                ContentUnavailableView("Queue Is Empty", systemImage: "list.bullet")
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(player.queue) { entry in
                            let isCurrent = player.current?.id == entry.id
                            let isHovered = hoveredID == entry.id
                            Button { player.select(entry) } label: {
                                HStack(spacing: 10) {
                                    TrackCover(model: model, reference: entry.reference, points: 40, loadFromProvider: true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.display.title)
                                            .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                            .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                                            .lineLimit(1)
                                        let subtitle = [
                                            entry.display.artists.joined(separator: ", "),
                                            entry.display.album ?? ""
                                        ].filter { !$0.isEmpty }.joined(separator: " — ")
                                        if !subtitle.isEmpty {
                                            Text(subtitle)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 4)
                                    if isCurrent {
                                        Image(systemName: "waveform")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(isCurrent ? Color.accentColor.opacity(0.08) : (isHovered ? Color.primary.opacity(0.05) : .clear))
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isCurrent ? .isSelected : [])
                            #if os(macOS)
                            .onHover { hoveredID = $0 ? entry.id : nil }
                            #endif
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 8)
                }
                .scrollIndicators(.hidden)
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
                Section {
                    Picker("Field", selection: $field) {
                        ForEach(TrackTextField.allCases) { Text($0.rawValue.capitalized).tag($0) }
                    }
                    TextField(field.rawValue.capitalized, text: $value)
                }
                Section {
                    Button("Use Source Value") { save(.inherit) }
                    if field != .title { Button("Clear Field", role: .destructive) { save(.clear) } }
                }
            }
            .formStyle(.grouped)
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
        .frame(width: 380, height: 260)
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
    @State private var selectedKind: SourceKind = .local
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

    private var activeKind: SourceKind { reconnecting?.kind ?? selectedKind }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if reconnecting == nil {
                    Picker("Source Type", selection: $selectedKind) {
                        Text("Local").tag(SourceKind.local)
                        Text("WebDAV").tag(SourceKind.webDAV)
                        Text("Plex").tag(SourceKind.plex)
                        Text("Apple Music").tag(SourceKind.appleMusic)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .padding([.horizontal, .top], 16)
                    .padding(.bottom, 8)
                }

                Form {
                    switch activeKind {
                    case .local:
                        Section {
                            Button("Reference Folder…", systemImage: "folder.badge.plus") { importType = .folder }
                            Button("Import Audio Files…", systemImage: "square.and.arrow.down") { importType = .files }
                        } header: {
                            Text("Local Music")
                        } footer: {
                            Text("Referenced folders stay in place without duplicating files; imported files are copied into Overtone.")
                        }

                    case .webDAV:
                        Section("Connection") {
                            if reconnecting == nil {
                                TextField("Name", text: $name, prompt: Text("Home NAS"))
                            }
                            TextField("Server URL", text: $address, prompt: Text("https://…"))
                            TextField("Username", text: $username)
                            SecureField("Password", text: $password)
                        }
                        Section {
                            Picker("Scan Metadata", selection: $tagMode) { WebDAVTagPickerOptions() }
                        } footer: {
                            Text("Paths Only avoids downloading audio bytes during scanning and reads tags lazily on playback.")
                        }

                    case .plex:
                        Section {
                            if servers.isEmpty {
                                Button("Authorize Plex…", systemImage: "server.rack", action: authorizePlex)
                            } else {
                                ForEach(servers) { server in
                                    Button(server.name, systemImage: "server.rack") {
                                        connect { try await model.addPlex(server, reconnecting: reconnecting) }
                                    }
                                }
                            }
                        } header: {
                            Text("Plex Media Server")
                        } footer: {
                            Text("Sign in to discover your Plex music libraries, loudness levels, and playback statistics.")
                        }

                    case .appleMusic:
                        Section {
                            Button("Connect Apple Music", systemImage: "music.note") {
                                connect { try await model.addAppleMusic(reconnecting: reconnecting) }
                            }
                        } header: {
                            Text("Apple Music")
                        } footer: {
                            Text("Integrates your Apple Music library and catalog into Overtone's unified queue.")
                        }
                    }

                    if let error {
                        Section {
                            Label(error, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                                .font(.caption)
                        }
                    }
                }
                .formStyle(.grouped)
            }
            .disabled(inFlight != nil)
            .overlay {
                if inFlight != nil {
                    ProgressView()
                        .padding(16)
                        .background(.regularMaterial, in: .rect(cornerRadius: 12))
                }
            }
            .navigationTitle(reconnecting?.name ?? "Add Source")
            .onAppear {
                if let reconnecting {
                    selectedKind = reconnecting.kind
                    address = reconnecting.endpoint?.absoluteString ?? ""
                    tagMode = reconnecting.tagMode
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(inFlight == nil ? "Done" : "Cancel") {
                        inFlight?.cancel()
                        dismiss()
                    }
                }
                if activeKind == .webDAV {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Connect") {
                            connect {
                                try await model.addWebDAV(name: name, address: address, username: username, password: password,
                                                         tagMode: tagMode, reconnecting: reconnecting)
                            }
                        }
                        .disabled(address.isEmpty || inFlight != nil)
                    }
                }
            }
            .fileImporter(isPresented: Binding(get: { importType != nil }, set: { if !$0 { importType = nil } }),
                          allowedContentTypes: importType == .folder ? [.folder] : [.audio] + [UTType(filenameExtension: "opus")].compactMap { $0 },
                          allowsMultipleSelection: importType == .files) { result in
                switch result {
                case let .success(urls):
                    connect {
                        if let first = urls.first, first.hasDirectoryPath { try await model.addFolder(first, reconnecting: reconnecting) }
                        else { try await model.importFiles(urls, reconnecting: reconnecting) }
                    }
                case let .failure(failure): error = safeDescription(failure)
                }
            }
        }
        #if os(macOS)
        .frame(width: 460, height: 420)
        #endif
        .onDisappear { inFlight?.cancel() }
    }

    private func connect(_ operation: @escaping @MainActor () async throws -> Void) {
        start {
            try await operation()
            try Task.checkCancellation()
            dismiss()
        }
    }

    private func start(_ operation: @escaping @MainActor () async throws -> Void) {
        guard inFlight == nil else { return }
        error = nil
        inFlight = Task {
            defer { inFlight = nil }
            do { try await operation() }
            catch {
                if !Task.isCancelled, !(error is CancellationError) { self.error = safeDescription(error) }
            }
        }
    }

    private func authorizePlex() {
        start {
            let pin = try await PlexAPI.pin()
            try Task.checkCancellation()
            openURL(pin.authorizationURL)
            let discovered = try await PlexAPI.servers(for: pin)
            try Task.checkCancellation()
            servers = discovered.filter { reconnecting == nil || $0.sourceID == reconnecting?.id }
            if servers.isEmpty {
                error = reconnecting == nil ? "No Plex music servers were found." : "The original Plex server was not found."
            }
        }
    }
}
