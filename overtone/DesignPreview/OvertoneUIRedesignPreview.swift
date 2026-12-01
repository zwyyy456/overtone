#if DEBUG
import SwiftUI

// MARK: - Preview-Only Design System & Mock Data
// Open this file in Xcode and show the Canvas (Option+Cmd+Return) to interactively
// preview the proposed Apple HIG × Apple Music × Plexamp UI redesign for Overtone.

private enum PreviewTheme {
    /// Apple Music-inspired warm rose-coral accent (distinct from default system blue).
    static let accent = Color(red: 0.98, green: 0.24, blue: 0.36)
    static let plexGold = Color(red: 0.90, green: 0.63, blue: 0.05)
    static let webDAVTeal = Color(red: 0.14, green: 0.65, blue: 0.72)
    static let localIndigo = Color(red: 0.38, green: 0.44, blue: 0.92)
}

private enum PreviewSourceKind: String, CaseIterable, Identifiable {
    case local = "Local"
    case webDAV = "WebDAV"
    case plex = "Plex"
    case appleMusic = "Apple Music"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .local: "folder.fill"
        case .webDAV: "externaldrive.connected.to.line.below.fill"
        case .plex: "server.rack"
        case .appleMusic: "music.note"
        }
    }

    var badgeColor: Color {
        switch self {
        case .local: PreviewTheme.localIndigo
        case .webDAV: PreviewTheme.webDAVTeal
        case .plex: PreviewTheme.plexGold
        case .appleMusic: PreviewTheme.accent
        }
    }
}

private struct PreviewTrack: Identifiable, Hashable {
    let id = UUID()
    let title: String
    let artist: String
    let album: String
    let duration: Double
    let sourceKind: PreviewSourceKind
    let sourceName: String
    let qualityLabel: String
    let signalChain: [String]
    let favorite: Bool
    let downloaded: Bool
    let unavailableReason: String?
    let palette: [Color]
    let hasWaveform: Bool

    var formattedDuration: String {
        Duration.seconds(duration).formatted(.time(pattern: .minuteSecond))
    }
}

private struct PreviewAlbum: Identifiable, Hashable {
    let id = UUID()
    let title: String
    let artist: String
    let year: String
    let sourceKind: PreviewSourceKind
    let trackCount: Int
    let palette: [Color]
}

private struct PreviewArtist: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let albumCount: Int
    let trackCount: Int
    let sourceKind: PreviewSourceKind
    let palette: [Color]

    var initials: String {
        let parts = name.split(separator: " ")
        if parts.count >= 2 {
            return String(parts[0].prefix(1) + parts[1].prefix(1)).uppercased()
        }
        return String(name.prefix(2)).uppercased()
    }
}

private struct PreviewLyricLine: Identifiable {
    let id: Int
    let time: Double
    let text: String
}

private enum PreviewSampleData {
    static let tracks: [PreviewTrack] = [
        PreviewTrack(
            title: "1945 完整演奏版",
            artist: "骆集益",
            album: "海角七号 钢琴情诗",
            duration: 230,
            sourceKind: .local,
            sourceName: "Mac SSD",
            qualityLabel: "FLAC 24/96",
            signalChain: [
                "Source: Local FLAC · 24-bit / 96 kHz",
                "Transport: Direct File Read (Complete)",
                "DSP: ReplayGain Track (-2.4 dB) · 3-Band EQ Flat",
                "Output: CoreAudio · 48 kHz"
            ],
            favorite: true,
            downloaded: true,
            unavailableReason: nil,
            palette: [Color(red: 0.16, green: 0.28, blue: 0.44), Color(red: 0.56, green: 0.36, blue: 0.28)],
            hasWaveform: true
        ),
        PreviewTrack(
            title: "12 Études, Deuxième Livre, L. 136: XI",
            artist: "Kirill Gerstein",
            album: "Debussy / Komitas: Music in Time of War",
            duration: 284,
            sourceKind: .appleMusic,
            sourceName: "Apple Music",
            qualityLabel: "Apple Music",
            signalChain: [
                "Source: Apple Music Catalog",
                "Engine: MusicKit ApplicationMusicPlayer",
                "Output: System Audio Route"
            ],
            favorite: false,
            downloaded: false,
            unavailableReason: nil,
            palette: [Color(red: 0.38, green: 0.20, blue: 0.24), Color(red: 0.14, green: 0.12, blue: 0.18)],
            hasWaveform: false
        ),
        PreviewTrack(
            title: "Merry Christmas Mr. Lawrence",
            artist: "Ryuichi Sakamoto",
            album: "1996",
            duration: 291,
            sourceKind: .plex,
            sourceName: "Home NAS Plex",
            qualityLabel: "MP3 320 · Transcode",
            signalChain: [
                "Source: Plex Library FLAC · 16-bit / 44.1 kHz",
                "Transport: Plex HTTP MP3 Transcode (320 kbps)",
                "DSP: Loudness Off",
                "Output: CoreAudio · 44.1 kHz"
            ],
            favorite: true,
            downloaded: false,
            unavailableReason: nil,
            palette: [Color(red: 0.15, green: 0.18, blue: 0.22), Color(red: 0.42, green: 0.48, blue: 0.52)],
            hasWaveform: true
        ),
        PreviewTrack(
            title: "13 Preludes, Op. 32: No. 5 in G Major",
            artist: "Zlata Chochieva",
            album: "In One Take",
            duration: 202,
            sourceKind: .webDAV,
            sourceName: "Synology WebDAV",
            qualityLabel: "ALAC 16/44.1",
            signalChain: [
                "Source: WebDAV ALAC · 16-bit / 44.1 kHz",
                "Transport: Cached Offline (Verified)",
                "Output: CoreAudio · 44.1 kHz"
            ],
            favorite: false,
            downloaded: true,
            unavailableReason: nil,
            palette: [Color(red: 0.22, green: 0.36, blue: 0.32), Color(red: 0.12, green: 0.18, blue: 0.18)],
            hasWaveform: true
        ),
        PreviewTrack(
            title: "(Being) Around You",
            artist: "Alexander IV",
            album: "Islands - Single",
            duration: 198,
            sourceKind: .appleMusic,
            sourceName: "Apple Music",
            qualityLabel: "Apple Music",
            signalChain: ["Source: Apple Music"],
            favorite: false,
            downloaded: false,
            unavailableReason: "This audio representation is unavailable on this device.",
            palette: [Color(red: 0.48, green: 0.34, blue: 0.22), Color(red: 0.22, green: 0.16, blue: 0.14)],
            hasWaveform: false
        )
    ]

    static let albums: [PreviewAlbum] = [
        PreviewAlbum(title: "1996", artist: "Ryuichi Sakamoto", year: "1996", sourceKind: .plex, trackCount: 16,
                     palette: [Color(red: 0.14, green: 0.18, blue: 0.24), Color(red: 0.45, green: 0.50, blue: 0.55)]),
        PreviewAlbum(title: "海角七号 钢琴情诗", artist: "骆集益", year: "2008", sourceKind: .local, trackCount: 12,
                     palette: [Color(red: 0.16, green: 0.30, blue: 0.48), Color(red: 0.62, green: 0.38, blue: 0.26)]),
        PreviewAlbum(title: "Attack on Titan Season 3 OST", artist: "Hiroyuki Sawano", year: "2019", sourceKind: .appleMusic, trackCount: 31,
                     palette: [Color(red: 0.52, green: 0.16, blue: 0.14), Color(red: 0.16, green: 0.12, blue: 0.14)]),
        PreviewAlbum(title: "19 (Deluxe Edition)", artist: "Adele", year: "2008", sourceKind: .appleMusic, trackCount: 22,
                     palette: [Color(red: 0.24, green: 0.22, blue: 0.20), Color(red: 0.56, green: 0.48, blue: 0.42)]),
        PreviewAlbum(title: "In One Take", artist: "Zlata Chochieva", year: "2023", sourceKind: .webDAV, trackCount: 14,
                     palette: [Color(red: 0.18, green: 0.38, blue: 0.34), Color(red: 0.08, green: 0.18, blue: 0.20)]),
        PreviewAlbum(title: "Vesper", artist: "Sean Shibe", year: "2024", sourceKind: .local, trackCount: 9,
                     palette: [Color(red: 0.36, green: 0.24, blue: 0.48), Color(red: 0.16, green: 0.12, blue: 0.26)])
    ]

    static let artists: [PreviewArtist] = [
        PreviewArtist(name: "Ryuichi Sakamoto", albumCount: 6, trackCount: 74, sourceKind: .plex,
                      palette: [Color(red: 0.20, green: 0.26, blue: 0.34), Color(red: 0.46, green: 0.52, blue: 0.58)]),
        PreviewArtist(name: "A-Lin", albumCount: 4, trackCount: 42, sourceKind: .appleMusic,
                      palette: [Color(red: 0.64, green: 0.22, blue: 0.34), Color(red: 0.32, green: 0.14, blue: 0.24)]),
        PreviewArtist(name: "Hiroyuki Sawano", albumCount: 5, trackCount: 98, sourceKind: .appleMusic,
                      palette: [Color(red: 0.58, green: 0.20, blue: 0.16), Color(red: 0.24, green: 0.12, blue: 0.14)]),
        PreviewArtist(name: "骆集益", albumCount: 2, trackCount: 24, sourceKind: .local,
                      palette: [Color(red: 0.18, green: 0.36, blue: 0.52), Color(red: 0.56, green: 0.38, blue: 0.26)]),
        PreviewArtist(name: "Zlata Chochieva", albumCount: 3, trackCount: 31, sourceKind: .webDAV,
                      palette: [Color(red: 0.16, green: 0.44, blue: 0.38), Color(red: 0.10, green: 0.22, blue: 0.24)]),
        PreviewArtist(name: "Kirill Gerstein", albumCount: 2, trackCount: 19, sourceKind: .appleMusic,
                      palette: [Color(red: 0.40, green: 0.26, blue: 0.44), Color(red: 0.18, green: 0.14, blue: 0.24)])
    ]

    static let waveform: [Double] = [
        0.18, 0.24, 0.32, 0.46, 0.40, 0.58, 0.64, 0.52, 0.72, 0.86, 0.78, 0.66,
        0.54, 0.62, 0.74, 0.92, 0.88, 0.70, 0.58, 0.48, 0.42, 0.56, 0.68, 0.82,
        0.95, 0.84, 0.76, 0.60, 0.52, 0.66, 0.78, 0.88, 0.72, 0.64, 0.50, 0.44,
        0.58, 0.70, 0.80, 0.68, 0.54, 0.42, 0.36, 0.48, 0.56, 0.44, 0.30, 0.20
    ]

    static let lyrics: [PreviewLyricLine] = [
        PreviewLyricLine(id: 0, time: 0, text: "♪ 钢琴前奏"),
        PreviewLyricLine(id: 1, time: 28, text: "一九四五年的冬末，海风吹过恒春的港口"),
        PreviewLyricLine(id: 2, time: 58, text: "那封未能寄出的信，被折叠进岁月的琴键里"),
        PreviewLyricLine(id: 3, time: 92, text: "每一个休止符，都在等待潮汐再次靠岸"),
        PreviewLyricLine(id: 4, time: 130, text: "弦乐缓缓铺开，如同太平洋上微凉的晨雾"),
        PreviewLyricLine(id: 5, time: 168, text: "如果记忆有声音，大概就是此刻的余韵")
    ]
}

// MARK: - Reusable Visual Building Blocks

private struct PreviewArtwork: View {
    let palette: [Color]
    let size: CGFloat
    var cornerRadius: CGFloat = 8
    var icon: String = "music.note"

    var body: some View {
        ZStack {
            LinearGradient(colors: palette, startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: icon)
                .font(.system(size: size * 0.34, weight: .light))
                .foregroundStyle(.white.opacity(0.65))
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(.white.opacity(0.14), lineWidth: 0.5)
        }
    }
}

private struct PreviewSourceBadgePill: View {
    let kind: PreviewSourceKind
    var detail: String? = nil

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(kind.badgeColor)
                .frame(width: 6, height: 6)
            Text(detail ?? kind.rawValue)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(.quaternary.opacity(0.6), in: Capsule())
    }
}

/// Plexamp-inspired interactive waveform scrubber.
/// Falls back cleanly to a sleek hairline scrubber when waveform data is unavailable (e.g. Apple Music).
private struct InteractiveWaveformScrubber: View {
    @Binding var progress: Double
    let duration: Double
    let bars: [Double]?
    var height: CGFloat = 28
    var showsTimeLabels: Bool = true
    var activeColor: Color = PreviewTheme.accent

    @State private var isDragging = false

    private var elapsed: String {
        Duration.seconds((progress * duration).rounded(.down)).formatted(.time(pattern: .minuteSecond))
    }

    private var remaining: String {
        Duration.seconds(max(0, (1 - progress) * duration).rounded(.down)).formatted(.time(pattern: .minuteSecond))
    }

    var body: some View {
        VStack(spacing: 5) {
            GeometryReader { geo in
                let width = max(geo.size.width, 1)
                Group {
                    if let bars, !bars.isEmpty {
                        Canvas { context, size in
                            let count = bars.count
                            let step = size.width / Double(count)
                            let barWidth = max(2, step * 0.58)
                            for (index, value) in bars.enumerated() {
                                let ratio = Double(index) / Double(count)
                                let barHeight = max(3, value * size.height)
                                let rect = CGRect(
                                    x: Double(index) * step + (step - barWidth) / 2,
                                    y: (size.height - barHeight) / 2,
                                    width: barWidth,
                                    height: barHeight
                                )
                                let path = Path(roundedRect: rect, cornerRadius: barWidth / 2)
                                context.fill(path, with: .color(ratio <= progress ? activeColor : .secondary.opacity(0.28)))
                            }
                        }
                    } else {
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(.secondary.opacity(0.22))
                                .frame(height: isDragging ? 6 : 4)
                            Capsule()
                                .fill(activeColor)
                                .frame(width: max(0, width * progress), height: isDragging ? 6 : 4)
                        }
                        .frame(maxHeight: .infinity)
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            isDragging = true
                            progress = min(max(0, value.location.x / width), 1)
                        }
                        .onEnded { value in
                            progress = min(max(0, value.location.x / width), 1)
                            isDragging = false
                        }
                )
            }
            .frame(height: bars == nil ? 16 : height)
            .animation(.snappy(duration: 0.16), value: isDragging)

            if showsTimeLabels {
                HStack {
                    Text(elapsed)
                    Spacer()
                    Text("-\(remaining)")
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - 1. Main Window Redesign (Apple Music × Plexamp × macOS HIG)

private enum PreviewNavDestination: Hashable {
    case songs, albums, artists, favorites
    case source(PreviewSourceKind)
    case playlist(String)

    var title: String {
        switch self {
        case .songs: "Songs"
        case .albums: "Albums"
        case .artists: "Artists"
        case .favorites: "Favorites"
        case let .source(kind): kind.rawValue
        case let .playlist(name): name
        }
    }
}

private struct OvertoneMainRedesignPreview: View {
    @State private var selection: PreviewNavDestination? = .songs
    @State private var searchText = ""
    @State private var currentTrack: PreviewTrack = PreviewSampleData.tracks[0]
    @State private var isPlaying = true
    @State private var progress: Double = 0.34
    @State private var showsInspector = true
    @State private var showsNowPlaying = false
    @State private var showsAddSource = false
    @State private var showsSignalChain = false
    @State private var showsErrorPopover = false
    @State private var hoveredTrackID: UUID?
    @State private var hoveredAlbumID: UUID?

    private var filteredTracks: [PreviewTrack] {
        let base = PreviewSampleData.tracks.filter { track in
            switch selection ?? .songs {
            case .favorites: track.favorite
            case let .source(kind): track.sourceKind == kind
            default: true
            }
        }
        guard !searchText.isEmpty else { return base }
        return base.filter {
            $0.title.localizedCaseInsensitiveContains(searchText) ||
            $0.artist.localizedCaseInsensitiveContains(searchText) ||
            $0.album.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detailContent
                .navigationTitle((selection ?? .songs).title)
                .searchable(text: $searchText, prompt: "Songs, artists, albums or pinyin")
                .toolbar {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button {
                            showsAddSource = true
                        } label: {
                            Label("Add Source", systemImage: "plus")
                        }
                        .help("Add Music Source")

                        Button {
                            withAnimation(.snappy) { showsInspector.toggle() }
                        } label: {
                            Label("Queue & Lyrics", systemImage: "sidebar.trailing")
                        }
                        .help("Toggle Queue and Lyrics")
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    floatingPlayerBar
                }
                .inspector(isPresented: $showsInspector) {
                    RedesignInspectorView(currentTrack: currentTrack, progress: $progress)
                        .inspectorColumnWidth(min: 260, ideal: 300, max: 380)
                }
        }
        .tint(PreviewTheme.accent)
        .sheet(isPresented: $showsNowPlaying) {
            RedesignNowPlayingView(track: currentTrack, isPlaying: $isPlaying, progress: $progress)
        }
        .sheet(isPresented: $showsAddSource) {
            RedesignAddSourceSheet()
        }
    }

    // MARK: Sidebar (Eliminates bulky grey push-buttons inside List sections)
    private var sidebar: some View {
        List(selection: $selection) {
            Section("Library") {
                Label("Songs", systemImage: "music.note.list").tag(PreviewNavDestination.songs)
                Label("Albums", systemImage: "square.stack").tag(PreviewNavDestination.albums)
                Label("Artists", systemImage: "music.mic").tag(PreviewNavDestination.artists)
                Label("Favorites", systemImage: "heart").tag(PreviewNavDestination.favorites)
            }

            Section {
                ForEach(PreviewSourceKind.allCases) { kind in
                    HStack {
                        Label(kind.rawValue, systemImage: kind.icon)
                        Spacer()
                        Circle()
                            .fill(kind.badgeColor.opacity(0.85))
                            .frame(width: 7, height: 7)
                    }
                    .tag(PreviewNavDestination.source(kind))
                }
            } header: {
                HStack {
                    Text("Sources")
                    Spacer()
                    Button { showsAddSource = true } label: {
                        Image(systemName: "plus")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Add Source")
                }
            }

            Section {
                Label("Late Night Piano", systemImage: "music.note.list")
                    .tag(PreviewNavDestination.playlist("Late Night Piano"))
                Label("Lossless Reference", systemImage: "waveform")
                    .tag(PreviewNavDestination.playlist("Lossless Reference"))
            } header: {
                HStack {
                    Text("Playlists")
                    Spacer()
                    Button {} label: {
                        Image(systemName: "plus")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("New Playlist")
                }
            }
        }
        .listStyle(.sidebar)
        #if os(macOS)
        .navigationSplitViewColumnWidth(min: 195, ideal: 220)
        #endif
    }

    // MARK: Detail Content Router
    @ViewBuilder
    private var detailContent: some View {
        switch selection ?? .songs {
        case .albums:
            albumsGrid
        case .artists:
            artistsGrid
        default:
            songsList
        }
    }

    // MARK: Songs View (Dense, scannable, Apple Music-inspired rows)
    private var songsList: some View {
        ScrollView {
            LazyVStack(spacing: 2) {
                ForEach(filteredTracks) { track in
                    let isCurrent = track.id == currentTrack.id
                    let isHovered = hoveredTrackID == track.id

                    HStack(spacing: 12) {
                        ZStack {
                            PreviewArtwork(palette: track.palette, size: 42, cornerRadius: 6)
                            if isCurrent || isHovered {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(.black.opacity(0.45))
                                Image(systemName: isCurrent && isPlaying ? "waveform" : "play.fill")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.white)
                            }
                        }
                        .frame(width: 42, height: 42)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.title)
                                .font(.body.weight(isCurrent ? .semibold : .regular))
                                .foregroundStyle(isCurrent ? PreviewTheme.accent : .primary)
                                .lineLimit(1)
                            Text("\(track.artist) · \(track.album)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 8)

                        HStack(spacing: 10) {
                            if track.unavailableReason != nil {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                    .help(track.unavailableReason ?? "Unavailable")
                            }
                            if track.downloaded {
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .help("Available Offline")
                            }
                            if track.favorite {
                                Image(systemName: "heart.fill")
                                    .font(.caption)
                                    .foregroundStyle(PreviewTheme.accent)
                            }
                            PreviewSourceBadgePill(kind: track.sourceKind, detail: track.qualityLabel)
                            Text(track.formattedDuration)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 40, alignment: .trailing)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(isCurrent ? PreviewTheme.accent.opacity(0.08) : (isHovered ? Color.primary.opacity(0.04) : .clear))
                    )
                    .contentShape(Rectangle())
                    .onHover { hoveredTrackID = $0 ? track.id : nil }
                    .onTapGesture {
                        withAnimation(.snappy(duration: 0.2)) {
                            currentTrack = track
                            isPlaying = true
                            progress = 0.08
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    // MARK: Albums Grid (Fixes macOS List push-button bug with Apple Music cover grid)
    private var albumsGrid: some View {
        let columns = [GridItem(.adaptive(minimum: 156, maximum: 200), spacing: 20)]
        return ScrollView {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 24) {
                ForEach(PreviewSampleData.albums) { album in
                    let isHovered = hoveredAlbumID == album.id
                    VStack(alignment: .leading, spacing: 8) {
                        ZStack(alignment: .bottomTrailing) {
                            PreviewArtwork(palette: album.palette, size: 168, cornerRadius: 12)
                                .shadow(color: .black.opacity(isHovered ? 0.22 : 0.12), radius: isHovered ? 12 : 6, y: 4)

                            if isHovered {
                                Button {} label: {
                                    Image(systemName: "play.fill")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(.white)
                                        .frame(width: 34, height: 34)
                                        .background(PreviewTheme.accent, in: Circle())
                                        .shadow(radius: 4, y: 2)
                                }
                                .buttonStyle(.plain)
                                .padding(10)
                                .transition(.scale.combined(with: .opacity))
                            }
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text(album.title)
                                .font(.callout.weight(.semibold))
                                .lineLimit(1)
                            Text(album.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            HStack(spacing: 6) {
                                PreviewSourceBadgePill(kind: album.sourceKind)
                                Text("\(album.year)")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.top, 2)
                        }
                    }
                    .onHover { hovering in
                        withAnimation(.snappy(duration: 0.16)) {
                            hoveredAlbumID = hovering ? album.id : nil
                        }
                    }
                }
            }
            .padding(20)
        }
    }

    // MARK: Artists Grid (Circular avatars instead of raw push-button list rows)
    private var artistsGrid: some View {
        let columns = [GridItem(.adaptive(minimum: 130, maximum: 165), spacing: 20)]
        return ScrollView {
            LazyVGrid(columns: columns, spacing: 24) {
                ForEach(PreviewSampleData.artists) { artist in
                    VStack(spacing: 10) {
                        ZStack {
                            Circle()
                                .fill(LinearGradient(colors: artist.palette, startPoint: .topLeading, endPoint: .bottomTrailing))
                                .frame(width: 112, height: 112)
                                .shadow(color: .black.opacity(0.12), radius: 6, y: 3)
                            Text(artist.initials)
                                .font(.title2.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.9))
                        }

                        VStack(spacing: 3) {
                            Text(artist.name)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            Text("\(artist.albumCount) Albums · \(artist.trackCount) Songs")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(20)
        }
    }

    // MARK: Floating Bottom Player Bar (Apple Music 3-zone + Plexamp Waveform)
    private var floatingPlayerBar: some View {
        HStack(spacing: 16) {
            // Left: Artwork + Title/Artist + Clickable Signal Path
            Button { showsNowPlaying = true } label: {
                HStack(spacing: 10) {
                    PreviewArtwork(palette: currentTrack.palette, size: 46, cornerRadius: 8)
                        .shadow(color: .black.opacity(0.14), radius: 4, y: 2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(currentTrack.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text(currentTrack.artist)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(width: 210, alignment: .leading)

            // Center: Borderless Transport + Interactive Waveform/Hairline Scrubber
            VStack(spacing: 6) {
                HStack(spacing: 22) {
                    Button {} label: {
                        Image(systemName: "shuffle")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)

                    Button {} label: {
                        Image(systemName: "backward.fill")
                            .font(.body)
                    }
                    .buttonStyle(.plain)

                    Button {
                        withAnimation(.snappy) { isPlaying.toggle() }
                    } label: {
                        Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)

                    Button {} label: {
                        Image(systemName: "forward.fill")
                            .font(.body)
                    }
                    .buttonStyle(.plain)

                    Button {} label: {
                        Image(systemName: "repeat")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }

                InteractiveWaveformScrubber(
                    progress: $progress,
                    duration: currentTrack.duration,
                    bars: currentTrack.hasWaveform ? PreviewSampleData.waveform : nil,
                    height: 18,
                    showsTimeLabels: true
                )
            }
            .frame(maxWidth: 440)

            // Right: Signal Path Pill + Non-blocking Error Indicator + EQ
            HStack(spacing: 10) {
                if let reason = currentTrack.unavailableReason {
                    Button { showsErrorPopover.toggle() } label: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $showsErrorPopover) {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("Playback Issue", systemImage: "exclamationmark.triangle.fill")
                                .font(.headline)
                                .foregroundStyle(.orange)
                            Text(reason)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding()
                        .frame(width: 240)
                    }
                }

                Button { showsSignalChain.toggle() } label: {
                    PreviewSourceBadgePill(kind: currentTrack.sourceKind, detail: currentTrack.qualityLabel)
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showsSignalChain) {
                    SignalChainPopover(track: currentTrack)
                }

                Button { showsNowPlaying = true } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Expand Now Playing")
            }
            .frame(width: 200, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.10), radius: 14, y: 6)
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }
}

// MARK: - 2. Right Inspector (Queue + Apple Music Time-Synced Lyrics)

private struct RedesignInspectorView: View {
    private enum Tab: String, CaseIterable { case queue = "Queue", lyrics = "Lyrics" }
    let currentTrack: PreviewTrack
    @Binding var progress: Double
    @State private var tab: Tab = .lyrics

    private var currentTime: Double { progress * currentTrack.duration }
    private var activeLyricIndex: Int {
        PreviewSampleData.lyrics.lastIndex { $0.time <= currentTime } ?? 0
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Inspector", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(12)

            Divider()

            switch tab {
            case .queue:
                List(PreviewSampleData.tracks) { track in
                    HStack(spacing: 10) {
                        PreviewArtwork(palette: track.palette, size: 34, cornerRadius: 6)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.title)
                                .font(.subheadline.weight(track.id == currentTrack.id ? .semibold : .regular))
                                .foregroundStyle(track.id == currentTrack.id ? PreviewTheme.accent : .primary)
                                .lineLimit(1)
                            Text(track.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        if track.id == currentTrack.id {
                            Image(systemName: "waveform")
                                .font(.caption)
                                .foregroundStyle(PreviewTheme.accent)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.plain)

            case .lyrics:
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(PreviewSampleData.lyrics) { line in
                            let isActive = line.id == activeLyricIndex
                            Button {
                                withAnimation(.snappy) {
                                    progress = min(max(0, line.time / max(currentTrack.duration, 1)), 1)
                                }
                            } label: {
                                Text(line.text)
                                    .font(isActive ? .title3.weight(.bold) : .body.weight(.medium))
                                    .foregroundStyle(isActive ? Color.primary : Color.secondary.opacity(0.55))
                                    .multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .scaleEffect(isActive ? 1.02 : 1.0, anchor: .leading)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(18)
                }
            }
        }
    }
}

// MARK: - 3. Immersive Now Playing View (Plexamp Ambient Glow × Apple Music Hierarchy)

private struct RedesignNowPlayingView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var contrast
    let track: PreviewTrack
    @Binding var isPlaying: Bool
    @Binding var progress: Double
    @State private var showsSignalChain = false
    @State private var volume: Double = 0.72

    var body: some View {
        ZStack {
            // Subtle ambient artwork tint (respects Increased Contrast per ARCHITECTURE.md §10)
            if contrast == .standard {
                LinearGradient(
                    colors: [
                        track.palette[0].opacity(0.32),
                        track.palette.last?.opacity(0.14) ?? .clear,
                        Color.clear
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .ignoresSafeArea()
            }

            VStack(spacing: 22) {
                // Top bar
                HStack {
                    Button { showsSignalChain.toggle() } label: {
                        PreviewSourceBadgePill(kind: track.sourceKind, detail: track.qualityLabel)
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $showsSignalChain) {
                        SignalChainPopover(track: track)
                    }

                    Spacer()

                    Button("Done") { dismiss() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }

                Spacer(minLength: 0)

                // Hero Artwork
                PreviewArtwork(palette: track.palette, size: 248, cornerRadius: 18)
                    .shadow(color: track.palette[0].opacity(0.45), radius: 24, y: 12)
                    .scaleEffect(isPlaying ? 1.0 : 0.93)
                    .animation(.spring(duration: 0.35, bounce: 0.25), value: isPlaying)

                // Title & Artist
                VStack(spacing: 4) {
                    Text(track.title)
                        .font(.title2.weight(.bold))
                        .lineLimit(1)
                    Text("\(track.artist) — \(track.album)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .multilineTextAlignment(.center)

                // Interactive Plexamp-style Waveform Scrubber
                InteractiveWaveformScrubber(
                    progress: $progress,
                    duration: track.duration,
                    bars: track.hasWaveform ? PreviewSampleData.waveform : nil,
                    height: 36,
                    showsTimeLabels: true
                )

                // Borderless High-Contrast Transport
                HStack(spacing: 34) {
                    Button {} label: {
                        Image(systemName: "backward.fill")
                            .font(.title2)
                    }
                    .buttonStyle(.plain)

                    Button {
                        withAnimation(.snappy) { isPlaying.toggle() }
                    } label: {
                        Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 52))
                            .foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)

                    Button {} label: {
                        Image(systemName: "forward.fill")
                            .font(.title2)
                    }
                    .buttonStyle(.plain)
                }

                // Native Volume Row
                HStack(spacing: 10) {
                    Image(systemName: "speaker.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Slider(value: $volume, in: 0...1)
                        .controlSize(.small)
                    Image(systemName: "speaker.wave.3.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)

                Spacer(minLength: 0)
            }
            .padding(24)
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 580)
        #endif
    }
}

private struct SignalChainPopover: View {
    let track: PreviewTrack

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Audio Signal Path", systemImage: "waveform.path.ecg")
                .font(.headline)
            Divider()
            ForEach(Array(track.signalChain.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .top, spacing: 8) {
                    Circle()
                        .fill(index == 0 ? track.sourceKind.badgeColor : PreviewTheme.accent)
                        .frame(width: 7, height: 7)
                        .padding(.top, 4)
                    Text(step)
                        .font(.caption)
                        .foregroundStyle(.primary)
                }
            }
        }
        .padding()
        .frame(width: 280)
    }
}

// MARK: - 4. Dedicated MenuBarExtra Mini Player (Replaces Stretched PlayerBar)

private struct RedesignMenuBarMiniPlayer: View {
    let track: PreviewTrack
    @State private var isPlaying = true
    @State private var progress: Double = 0.42

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                PreviewArtwork(palette: track.palette, size: 54, cornerRadius: 10)
                    .shadow(color: .black.opacity(0.18), radius: 6, y: 3)

                VStack(alignment: .leading, spacing: 3) {
                    Text(track.title)
                        .font(.headline)
                        .lineLimit(1)
                    Text(track.artist)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    PreviewSourceBadgePill(kind: track.sourceKind, detail: track.qualityLabel)
                        .padding(.top, 2)
                }

                Spacer(minLength: 0)
            }

            InteractiveWaveformScrubber(
                progress: $progress,
                duration: track.duration,
                bars: track.hasWaveform ? PreviewSampleData.waveform : nil,
                height: 22,
                showsTimeLabels: true
            )

            HStack(spacing: 28) {
                Button {} label: { Image(systemName: "backward.fill").font(.body) }
                Button { isPlaying.toggle() } label: {
                    Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.title2)
                }
                Button {} label: { Image(systemName: "forward.fill").font(.body) }
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .frame(width: 310)
        .background(
            LinearGradient(
                colors: [track.palette[0].opacity(0.16), .clear],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }
}

// MARK: - 5. Add Source Sheet (Native macOS Grouped Form + Segmented Picker)

private struct RedesignAddSourceSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var selectedKind: PreviewSourceKind = .webDAV
    @State private var name = ""
    @State private var serverURL = "https://nas.local:5006/music"
    @State private var username = ""
    @State private var password = ""
    @State private var scanMode = "Paths Only"

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Source Type", selection: $selectedKind) {
                    ForEach(PreviewSourceKind.allCases) { kind in
                        Text(kind.rawValue).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding([.horizontal, .top], 16)
                .padding(.bottom, 8)

                Form {
                    switch selectedKind {
                    case .local:
                        Section {
                            Button("Reference Folder…", systemImage: "folder.badge.plus") {}
                            Button("Import Audio Files…", systemImage: "square.and.arrow.down") {}
                        } header: {
                            Text("Local Library")
                        } footer: {
                            Text("Referenced folders stay in place and sync changes automatically without duplicating files.")
                        }

                    case .webDAV:
                        Section {
                            TextField("Display Name", text: $name, prompt: Text("Home NAS"))
                            TextField("Server URL", text: $serverURL, prompt: Text("https://…"))
                            TextField("Username", text: $username)
                            SecureField("Password", text: $password)
                        } header: {
                            Text("Connection")
                        }

                        Section {
                            Picker("Metadata Scanning", selection: $scanMode) {
                                Text("Paths Only (Recommended for Cloud Mounts)").tag("Paths Only")
                                Text("NAS Tags (128 KiB Budget)").tag("NAS 128")
                                Text("NAS Tags (256 KiB Budget)").tag("NAS 256")
                            }
                        } footer: {
                            Text("Paths Only avoids downloading audio bytes during scanning and reads tags lazily on playback.")
                        }

                    case .plex:
                        Section {
                            Button("Authorize with Plex Account…", systemImage: "server.rack") {}
                        } header: {
                            Text("Plex Media Server")
                        } footer: {
                            Text("Sign in to discover your Plex music libraries, loudness levels, and playback statistics.")
                        }

                    case .appleMusic:
                        Section {
                            Button("Connect Apple Music Library", systemImage: "music.note") {}
                        } header: {
                            Text("Apple Music")
                        } footer: {
                            Text("Integrates your Apple Music library and catalog into Overtone's unified queue.")
                        }
                    }
                }
                .formStyle(.grouped)
            }
            .navigationTitle("Add Source")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                if selectedKind == .webDAV {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Connect") { dismiss() }
                            .disabled(serverURL.isEmpty)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(width: 460, height: 420)
        #endif
    }
}

// MARK: - Xcode Canvas Previews

#Preview("1. Main Window (macOS)") {
    OvertoneMainRedesignPreview()
        #if os(macOS)
        .frame(width: 1120, height: 720)
        #endif
}

#Preview("2. Now Playing (Plexamp × Apple Music)") {
    @Previewable @State var isPlaying = true
    @Previewable @State var progress = 0.34
    RedesignNowPlayingView(
        track: PreviewSampleData.tracks[0],
        isPlaying: $isPlaying,
        progress: $progress
    )
}

#Preview("3. MenuBar Mini Player") {
    RedesignMenuBarMiniPlayer(track: PreviewSampleData.tracks[0])
}

#Preview("4. Add Source Sheet") {
    RedesignAddSourceSheet()
}
#endif
