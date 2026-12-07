import OvertoneCore
import ImageIO
import MusicKit
import SwiftUI

struct DefaultTrackCoverPlaceholder: View {
    let points: CGFloat

    var body: some View {
        Image(systemName: "music.note")
            .font(points >= 120 ? .system(size: points * 0.28, weight: .light) : (points > 60 ? .largeTitle : .body))
            .foregroundStyle(.secondary.opacity(0.75))
    }
}

private func filledArtworkSize(for artwork: MusicKit.Artwork, width: CGFloat, height: CGFloat) -> CGSize {
    let targetW = max(width, 1)
    let targetH = max(height, 1)
    let maxW = CGFloat(artwork.maximumWidth)
    let maxH = CGFloat(artwork.maximumHeight)
    guard maxW > 0, maxH > 0 else { return CGSize(width: targetW, height: targetH) }
    let scale = max(targetW / maxW, targetH / maxH)
    return CGSize(width: maxW * scale, height: maxH * scale)
}

private nonisolated func loadArtworkThumbnail(_ url: URL) async -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
}

struct TrackCover<Placeholder: View>: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorSchemeContrast) private var contrast
    let model: AppModel
    let reference: SourceItemRef
    let points: CGFloat
    var cornerRadiusOverride: CGFloat? = nil
    var fillContainer = false
    var showsBorder = true
    var loadFromProvider = false
    var offersOnlineLookup = false
    var onTintChange: ((TrackArtwork.Tint?) -> Void)? = nil
    private let placeholder: () -> Placeholder
    @State private var image: CGImage?
    @State private var musicArtwork: MusicKit.Artwork?
    @State private var tint: TrackArtwork.Tint?
    @State private var canLookUp = false
    @State private var coverAttempt = 0
    @State private var lookupStatus: LookupStatus?

    init(
        model: AppModel,
        reference: SourceItemRef,
        points: CGFloat,
        cornerRadiusOverride: CGFloat? = nil,
        fillContainer: Bool = false,
        showsBorder: Bool = true,
        loadFromProvider: Bool = false,
        offersOnlineLookup: Bool = false,
        onTintChange: ((TrackArtwork.Tint?) -> Void)? = nil,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.model = model
        self.reference = reference
        self.points = points
        self.cornerRadiusOverride = cornerRadiusOverride
        self.fillContainer = fillContainer
        self.showsBorder = showsBorder
        self.loadFromProvider = loadFromProvider
        self.offersOnlineLookup = offersOnlineLookup
        self.onTintChange = onTintChange
        self.placeholder = placeholder
    }

    private enum LookupStatus {
        case searching
        case noMatch
        case failed(String)
    }

    private struct Request: Equatable {
        let reference: SourceItemRef
        let pixels: Int
        let libraryRevision: Int
        let artworkRevision: Int
        let downloaded: Bool
        let attempt: Int
    }

    private var cornerRadius: CGFloat {
        if let cornerRadiusOverride { return cornerRadiusOverride }
        if points >= 160 { return 16 }
        if points >= 60 { return 12 }
        return 6
    }

    var body: some View {
        let pixels = Int((points * displayScale).rounded(.up))
        VStack(spacing: 8) {
            picture
            if offersOnlineLookup, image == nil, musicArtwork == nil {
                switch lookupStatus {
                case .searching:
                    ProgressView().controlSize(.small).accessibilityLabel("Looking Up Cover")
                case .noMatch:
                    Text("No Matching Cover").font(.caption).foregroundStyle(.secondary)
                case let .failed(message):
                    Text(message).font(.caption).foregroundStyle(.secondary)
                    Button("Retry Cover Lookup") { coverAttempt += 1 }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                case nil:
                    if canLookUp {
                        Button("Find Cover Online", systemImage: "sparkles") { coverAttempt += 1 }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
            }
        }
        .task(id: Request(reference: reference, pixels: pixels, libraryRevision: model.revision,
                          artworkRevision: loadFromProvider ? 0 : model.artworkRevision,
                          downloaded: model.downloaded.contains(reference), attempt: coverAttempt),
              priority: .utility) {
            image = nil
            musicArtwork = nil
            tint = nil
            onTintChange?(nil)
            if loadFromProvider,
               let loadedMusicArtwork = await model.appleMusicArtwork(for: reference),
               !Task.isCancelled {
                musicArtwork = loadedMusicArtwork
                let extractedTint = Self.tint(from: loadedMusicArtwork.backgroundColor)
                tint = extractedTint
                onTintChange?(extractedTint)
                return
            }
            let online = offersOnlineLookup && coverAttempt > 0
            lookupStatus = online ? .searching : nil
            do {
                let result = try await model.artwork(for: reference, pixels: pixels, loadFromProvider: loadFromProvider,
                                                     lookupOnline: online)
                if let result, let loaded = await loadArtworkThumbnail(result.url), !Task.isCancelled {
                    image = loaded
                    tint = result.artwork.tint
                    onTintChange?(result.artwork.tint)
                } else if offersOnlineLookup {
                    let eligible = await model.canLookUpCover(for: reference)
                    if !Task.isCancelled {
                        canLookUp = eligible
                        if online { lookupStatus = .noMatch }
                    }
                }
            } catch is CancellationError {
            } catch {
                if online, !Task.isCancelled {
                    let message = (error as? CoverArtService.LookupError)?.errorDescription ?? "Cover lookup failed."
                    lookupStatus = .failed(message)
                }
            }
        }
    }

    private var picture: some View {
        Group {
            if fillContainer {
                GeometryReader { geo in
                    artworkContent(width: max(geo.size.width, 1), height: max(geo.size.height, 1))
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }
            } else {
                artworkContent(width: points, height: points)
                    .frame(width: points, height: points)
                    .clipped()
            }
        }
        .background {
            if let tint, contrast == .standard {
                Color(red: tint.red, green: tint.green, blue: tint.blue).opacity(0.28)
            } else {
                Color.secondary.opacity(0.14)
            }
        }
        .clipShape(.rect(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            if showsBorder && cornerRadius > 0 {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func artworkContent(width: CGFloat, height: CGFloat) -> some View {
        if let musicArtwork {
            let filled = filledArtworkSize(for: musicArtwork, width: width, height: height)
            ZStack {
                placeholder()
                ArtworkImage(musicArtwork, width: filled.width, height: filled.height)
            }
        } else if let image {
            Image(decorative: image, scale: displayScale)
                .resizable()
                .scaledToFill()
        } else {
            placeholder()
        }
    }

    private static func tint(from color: CGColor?) -> TrackArtwork.Tint? {
        guard let color,
              let srgb = color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil),
              let components = srgb.components, components.count >= 3 else { return nil }
        return TrackArtwork.Tint(red: Double(components[0]), green: Double(components[1]), blue: Double(components[2]))
    }
}

extension TrackCover where Placeholder == DefaultTrackCoverPlaceholder {
    init(
        model: AppModel,
        reference: SourceItemRef,
        points: CGFloat,
        cornerRadiusOverride: CGFloat? = nil,
        fillContainer: Bool = false,
        showsBorder: Bool = true,
        loadFromProvider: Bool = false,
        offersOnlineLookup: Bool = false,
        onTintChange: ((TrackArtwork.Tint?) -> Void)? = nil
    ) {
        self.init(
            model: model,
            reference: reference,
            points: points,
            cornerRadiusOverride: cornerRadiusOverride,
            fillContainer: fillContainer,
            showsBorder: showsBorder,
            loadFromProvider: loadFromProvider,
            offersOnlineLookup: offersOnlineLookup,
            onTintChange: onTintChange
        ) {
            DefaultTrackCoverPlaceholder(points: points)
        }
    }
}

struct ArtistAvatar<Placeholder: View>: View {
    @Environment(\.displayScale) private var displayScale
    let model: AppModel
    let scope: LibraryQuery.Scope
    let name: String
    let representativeTrack: SourceItemRef
    let points: CGFloat
    var loadFromProvider = true
    private let placeholder: () -> Placeholder
    @State private var image: CGImage?
    @State private var musicArtwork: MusicKit.Artwork?

    init(
        model: AppModel,
        scope: LibraryQuery.Scope,
        name: String,
        representativeTrack: SourceItemRef,
        points: CGFloat,
        loadFromProvider: Bool = true,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.model = model
        self.scope = scope
        self.name = name
        self.representativeTrack = representativeTrack
        self.points = points
        self.loadFromProvider = loadFromProvider
        self.placeholder = placeholder
    }

    private struct Request: Equatable {
        let scope: LibraryQuery.Scope
        let name: String
        let representativeTrack: SourceItemRef
        let pixels: Int
        let libraryRevision: Int
        let artworkRevision: Int
        let downloaded: Bool
    }

    var body: some View {
        let pixels = Int((points * displayScale).rounded(.up))
        ZStack {
            if let musicArtwork {
                let filled = filledArtworkSize(for: musicArtwork, width: points, height: points)
                placeholder()
                ArtworkImage(musicArtwork, width: filled.width, height: filled.height)
            } else if let image {
                Image(decorative: image, scale: displayScale)
                    .resizable()
                    .scaledToFill()
            } else {
                placeholder()
            }
        }
        .frame(width: points, height: points)
        .clipShape(Circle())
        .accessibilityHidden(true)
        .task(id: Request(
            scope: scope,
            name: name,
            representativeTrack: representativeTrack,
            pixels: pixels,
            libraryRevision: model.revision,
            artworkRevision: loadFromProvider ? 0 : model.artworkRevision,
            downloaded: model.downloaded.contains(representativeTrack)
        ), priority: .utility) {
            image = nil
            musicArtwork = nil
            if loadFromProvider {
                if let artistArtwork = await model.appleMusicArtistArtwork(
                    for: scope,
                    named: name,
                    representativeTrack: representativeTrack
                ), !Task.isCancelled {
                    musicArtwork = artistArtwork
                    return
                }
                if !Task.isCancelled,
                   let trackArtwork = await model.appleMusicArtwork(for: representativeTrack),
                   !Task.isCancelled {
                    musicArtwork = trackArtwork
                    return
                }
            }
            guard !Task.isCancelled else { return }
            do {
                if let result = try await model.artwork(
                    for: representativeTrack,
                    pixels: pixels,
                    loadFromProvider: loadFromProvider
                ), let loaded = await loadArtworkThumbnail(result.url), !Task.isCancelled {
                    image = loaded
                }
            } catch is CancellationError {
            } catch {
            }
        }
    }
}

#if os(macOS)
import AppKit

private struct WindowFrameAccessor: NSViewRepresentable {
    let targetSize: CGSize?
    let lockSquareAspect: Bool
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            if let window = view.window {
                applyAspect(to: window)
                onWindow(window)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = nsView.window else { return }
            onWindow(window)
            applyAspect(to: window)
            guard let targetSize else { return }
            let current = window.frame
            guard abs(current.width - targetSize.width) > 1 || abs(current.height - targetSize.height) > 1 else { return }
            // Keep top-left corner anchored while resizing smoothly (matches Apple Music Mini Player)
            let newOriginY = current.maxY - targetSize.height
            let targetFrame = NSRect(x: current.origin.x, y: newOriginY, width: targetSize.width, height: targetSize.height)
            window.setFrame(targetFrame, display: true, animate: true)
        }
    }

    private func applyAspect(to window: NSWindow) {
        if lockSquareAspect {
            window.contentAspectRatio = NSSize(width: 1, height: 1)
        } else {
            window.resizeIncrements = NSSize(width: 1, height: 1)
        }
    }
}

struct NowPlayingWindowView: View {
    let model: AppModel
    @State private var isSquareMode = false
    @State private var squareHasDrawer = false
    @State private var savedFullSize = CGSize(width: 900, height: 580)
    @State private var requestedSize: CGSize?
    @State private var hostWindow: NSWindow?

    var body: some View {
        Group {
            if isSquareMode {
                SquareMiniPlayerView(
                    model: model,
                    hasDrawer: $squareHasDrawer,
                    onExpandFullMode: {
                        isSquareMode = false
                        squareHasDrawer = false
                        requestedSize = savedFullSize
                    }
                )
            } else {
                NowPlayingDetails(model: model, onToggleSquareMode: {
                    if let window = hostWindow {
                        savedFullSize = window.frame.size
                    }
                    isSquareMode = true
                    squareHasDrawer = false
                    requestedSize = CGSize(width: 320, height: 320)
                })
                .frame(minWidth: 680, idealWidth: 900, maxWidth: .infinity,
                       minHeight: 480, idealHeight: 580, maxHeight: .infinity)
            }
        }
        .background {
            WindowFrameAccessor(targetSize: requestedSize, lockSquareAspect: isSquareMode && !squareHasDrawer) { window in
                if hostWindow !== window {
                    hostWindow = window
                    window.isOpaque = false
                    window.backgroundColor = .black
                }
            }
        }
        .onChange(of: squareHasDrawer) {
            guard isSquareMode else { return }
            let width = max(320, hostWindow?.frame.width ?? 320)
            requestedSize = CGSize(width: width, height: squareHasDrawer ? width + 310 : width)
        }
        .onChange(of: requestedSize) {
            // Clear requestedSize after applying so user can still freely drag-resize
            if requestedSize != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    requestedSize = nil
                }
            }
        }
        .ignoresSafeArea(.all)
    }
}
#endif

// MARK: - Immersive Apple Music-Style Now Playing View

struct NowPlayingDetails: View {
    private enum SidePanel { case lyrics, queue }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(macOS)
    @Environment(\.dismissWindow) private var dismissWindow
    #endif

    let model: AppModel
    var onToggleSquareMode: (() -> Void)? = nil
    @State private var sidePanel: SidePanel = .lyrics
    @State private var showsSettings = false
    @State private var showsSignalPath = false
    @State private var ambientTint: TrackArtwork.Tint?
    @State private var waveform: TrackWaveform?

    private var player: PlaybackCoordinator { model.playback }

    private func close() {
        #if os(macOS)
        dismissWindow(id: "now-playing")
        #else
        dismiss()
        #endif
    }

    var body: some View {
        ZStack {
            immersiveBackground

            if let entry = player.current {
                #if os(macOS)
                macOSSplitContent(entry: entry)
                    .padding(.top, 60)
                #else
                compactContent(entry: entry)
                    .padding(.top, 56)
                #endif
            } else {
                VStack(spacing: 12) {
                    ContentUnavailableView("No Song Playing", systemImage: "music.note")
                    Button("Done") { close() }
                        .buttonStyle(.bordered)
                }
            }
        }
        .overlay(alignment: .top) {
            if let entry = player.current {
                topControlBar(entry: entry)
                    #if os(macOS)
                    .padding(.leading, 84)
                    .padding(.trailing, 20)
                    .padding(.top, 12)
                    #else
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                    #endif
            }
        }
        .preferredColorScheme(.dark)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(macOS)
        .ignoresSafeArea(.all)
        #endif
        .task(id: player.current?.id, priority: .utility) {
            waveform = nil
            guard let entry = player.current else { return }
            let result = try? await model.waveform(for: entry)
            if !Task.isCancelled { waveform = result }
        }
    }

    private var immersiveBackground: some View {
        ZStack {
            Color(white: 0.10)
            if let entry = player.current, contrast == .standard {
                TrackCover(
                    model: model,
                    reference: entry.reference,
                    points: 420,
                    cornerRadiusOverride: 0,
                    fillContainer: true,
                    showsBorder: false,
                    loadFromProvider: true
                )
                .scaleEffect(1.35)
                .blur(radius: 90)
                .saturation(1.35)
                .opacity(0.82)
                .id(entry.id)
                .transition(.opacity)
                .animation(.easeInOut(duration: 0.55), value: entry.id)

                // Soft atmospheric scrim so white text & Liquid Glass pills stay luminous and legible
                LinearGradient(
                    colors: [
                        Color.black.opacity(0.28),
                        Color.black.opacity(0.42)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else if let ambientTint, contrast == .standard {
                RadialGradient(
                    colors: [
                        Color(red: ambientTint.red, green: ambientTint.green, blue: ambientTint.blue).opacity(0.45),
                        .clear
                    ],
                    center: .topLeading,
                    startRadius: 20,
                    endRadius: 680
                )
            }
        }
        .clipped()
        .ignoresSafeArea()
    }

    private func topControlBar(entry: QueueEntry) -> some View {
        let source = model.sources.first { $0.id == entry.reference.sourceID }
        return HStack {
            HStack(spacing: 4) {
                Button { close() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 36, height: 32)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Close Now Playing")

                #if os(macOS)
                if let onToggleSquareMode {
                    Button(action: onToggleSquareMode) {
                        Image(systemName: "pip.enter")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 36, height: 32)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Switch to Square Mini Player")
                    .help("Switch to Square Mini Player")
                }
                #endif
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white.opacity(0.95))
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .overtoneGlass(in: Capsule())

            Spacer()

            HStack(spacing: 10) {
                if let source {
                    Button { showsSignalPath.toggle() } label: {
                        SourceBadgePill(kind: source.kind, text: conciseBadge(source: source))
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $showsSignalPath) {
                        SignalPathPopover(sourceName: source.name, sourceKind: source.kind, format: player.format)
                    }
                }

                #if os(macOS)
                if player.format?.hasPrefix("Native") == true {
                    HStack(spacing: 8) {
                        Image(systemName: "speaker.fill")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.65))
                        Slider(value: Binding(get: { player.nativeVolume }, set: { player.nativeVolume = $0 }), in: 0...1)
                            .controlSize(.small)
                            .frame(width: 112)
                            .tint(.white)
                            .accessibilityLabel("Playback Volume")
                        Image(systemName: "speaker.wave.3.fill")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.9))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .overtoneGlass(in: Capsule())
                }
                #endif

                Button { showsSettings.toggle() } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 38, height: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(0.95))
                .overtoneGlass(in: Circle())
                .accessibilityLabel("Audio Settings")
                .popover(isPresented: $showsSettings) { PlaybackSettings(player: player) }
            }
        }
    }

    #if os(macOS)
    private func macOSSplitContent(entry: QueueEntry) -> some View {
        GeometryReader { geo in
            let coverSize = min(380, max(200, min(geo.size.height - 210, geo.size.width * 0.38)))
            let leftColumnWidth = max(300, coverSize + 24)
            HStack(spacing: 42) {
                // Left: Hero Artwork + Metadata + Scrubber + Transport
                VStack(spacing: 14) {
                    Spacer(minLength: 0)

                    TrackCover(
                        model: model,
                        reference: entry.reference,
                        points: coverSize,
                        cornerRadiusOverride: 16,
                        loadFromProvider: true,
                        offersOnlineLookup: true,
                        onTintChange: { ambientTint = $0 }
                    )
                    .shadow(color: .black.opacity(0.5), radius: 28, y: 14)
                    .scaleEffect(reduceMotion || player.intent == .play ? 1.0 : 0.94)
                    .animation(reduceMotion ? nil : .spring(duration: 0.35, bounce: 0.2), value: player.intent == .play)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.display.title)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        let subtitle = [
                            entry.display.artists.joined(separator: ", "),
                            entry.display.album ?? ""
                        ].filter { !$0.isEmpty }.joined(separator: " — ")
                        if !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.72))
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)

                    PlaybackScrubber(
                        player: player,
                        waveform: waveform,
                        barHeight: 30,
                        remainingStyle: true,
                        activeColor: .white.opacity(0.92),
                        inactiveColor: .white.opacity(0.24),
                        hairlineHeight: 6
                    )

                    immersiveTransportControls

                    if let error = player.error {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(2)
                    }

                    Spacer(minLength: 0)
                }
                .frame(width: leftColumnWidth)
                .padding(.leading, 36)
                .padding(.bottom, 18)

                // Right: Lyrics / Up Next Queue + Floating Bottom-Right Switcher
                ZStack(alignment: .bottomTrailing) {
                    Group {
                        switch sidePanel {
                        case .lyrics:
                            TrackLyricsPanel(model: model, entry: entry, immersiveStyle: true)
                                .id(entry.id)
                                .padding(.top, 8)
                                .padding(.bottom, 72)
                        case .queue:
                            ImmersiveQueuePanel(model: model, player: player)
                                .padding(.bottom, 72)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    // Floating Apple Music-style Lyrics / Queue switcher pill
                    HStack(spacing: 4) {
                        Button {
                            withAnimation(.snappy(duration: 0.2)) { sidePanel = .lyrics }
                        } label: {
                            Image(systemName: "quote.bubble.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(sidePanel == .lyrics ? .black : .white.opacity(0.9))
                                .frame(width: 38, height: 34)
                                .background(sidePanel == .lyrics ? Color.white : .clear, in: Circle())
                        }
                        .accessibilityLabel("Show Lyrics")

                        Button {
                            withAnimation(.snappy(duration: 0.2)) { sidePanel = .queue }
                        } label: {
                            Image(systemName: "list.bullet")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(sidePanel == .queue ? .black : .white.opacity(0.9))
                                .frame(width: 38, height: 34)
                                .background(sidePanel == .queue ? Color.white : .clear, in: Circle())
                        }
                        .accessibilityLabel("Show Up Next Queue")
                    }
                    .buttonStyle(.plain)
                    .padding(4)
                    .overtoneGlass(in: Capsule())
                    .padding(.bottom, 20)
                    .padding(.trailing, 20)
                }
                .padding(.trailing, 16)
            }
        }
    }
    #endif

    #if !os(macOS)
    private func compactContent(entry: QueueEntry) -> some View {
        VStack(spacing: 16) {
            Picker("Panel", selection: $sidePanel) {
                Text("Playback").tag(SidePanel.queue)
                Text("Lyrics").tag(SidePanel.lyrics)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 24)

            if sidePanel == .lyrics {
                TrackLyricsPanel(model: model, entry: entry, immersiveStyle: true)
                    .id(entry.id)
                    .padding(.horizontal, 20)
            } else {
                ScrollView {
                    VStack(spacing: 20) {
                        TrackCover(
                            model: model,
                            reference: entry.reference,
                            points: 260,
                            cornerRadiusOverride: 16,
                            loadFromProvider: true,
                            offersOnlineLookup: true,
                            onTintChange: { ambientTint = $0 }
                        )
                        .shadow(color: .black.opacity(0.45), radius: 22, y: 12)

                        VStack(spacing: 4) {
                            Text(entry.display.title)
                                .font(.title2.weight(.bold))
                                .foregroundStyle(.white)
                            let subtitle = [
                                entry.display.artists.joined(separator: ", "),
                                entry.display.album ?? ""
                            ].filter { !$0.isEmpty }.joined(separator: " — ")
                            if !subtitle.isEmpty {
                                Text(subtitle)
                                    .font(.subheadline)
                                    .foregroundStyle(.white.opacity(0.7))
                            }
                        }
                        .multilineTextAlignment(.center)

                        PlaybackScrubber(
                            player: player,
                            waveform: waveform,
                            barHeight: 34,
                            remainingStyle: true,
                            activeColor: .white.opacity(0.9),
                            inactiveColor: .white.opacity(0.24)
                        )

                        immersiveTransportControls
                    }
                    .padding(24)
                }
                .scrollIndicators(.hidden)
            }
        }
    }
    #endif

    private var immersiveTransportControls: some View {
        HStack(spacing: 22) {
            Button(action: player.toggleShuffle) {
                Image(systemName: "shuffle")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(player.shuffle ? Color.white : Color.white.opacity(0.65))
                    .frame(width: 36, height: 36)
                    .background(player.shuffle ? Color.white.opacity(0.22) : .clear, in: Circle())
            }
            .accessibilityLabel("Shuffle")

            Button(action: player.previous) {
                Image(systemName: "backward.fill")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 46, height: 46)
            }
            .accessibilityLabel("Previous")

            Button(action: player.toggle) {
                Image(systemName: player.intent == .play ? "pause.fill" : "play.fill")
                    .font(.system(size: 36, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 54, height: 54)
            }
            .accessibilityLabel(player.intent == .play ? "Pause" : "Play")

            Button(action: player.next) {
                Image(systemName: "forward.fill")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 46, height: 46)
            }
            .accessibilityLabel("Next")

            Button(action: cycleRepeatMode) {
                Image(systemName: player.repeatMode == .one ? "repeat.1" : "repeat")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(player.repeatMode == .off ? Color.white.opacity(0.65) : Color.white)
                    .frame(width: 36, height: 36)
                    .background(player.repeatMode == .off ? .clear : Color.white.opacity(0.22), in: Circle())
            }
            .accessibilityLabel("Repeat \(player.repeatMode.rawValue)")
        }
        .buttonStyle(.plain)
    }

    private func cycleRepeatMode() {
        switch player.repeatMode {
        case .off: player.repeatMode = .all
        case .all: player.repeatMode = .one
        case .one: player.repeatMode = .off
        }
    }

    private func conciseBadge(source: Source) -> String {
        if let format = player.format, !format.isEmpty {
            return format.components(separatedBy: " · ").first ?? source.name
        }
        return source.name
    }
}

private struct ImmersiveQueuePanel: View {
    let model: AppModel
    @Bindable var player: PlaybackCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Up Next")
                    .font(.headline)
                    .foregroundStyle(.white)
                Spacer()
                Text("\(player.queue.count) Songs")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.55))
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            Divider().overlay(.white.opacity(0.14))

            if player.queue.isEmpty {
                ContentUnavailableView("Queue Is Empty", systemImage: "list.bullet")
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(player.queue) { entry in
                            let isCurrent = player.current?.id == entry.id
                            Button { player.select(entry) } label: {
                                HStack(spacing: 12) {
                                    TrackCover(model: model, reference: entry.reference, points: 40, loadFromProvider: true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.display.title)
                                            .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                            .foregroundStyle(isCurrent ? Color.accentColor : Color.white)
                                            .lineLimit(1)
                                        let subtitle = [
                                            entry.display.artists.joined(separator: ", "),
                                            entry.display.album ?? ""
                                        ].filter { !$0.isEmpty }.joined(separator: " — ")
                                        if !subtitle.isEmpty {
                                            Text(subtitle)
                                                .font(.caption)
                                                .foregroundStyle(.white.opacity(0.6))
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 4)
                                    if isCurrent {
                                        Image(systemName: "waveform")
                                            .font(.caption)
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(isCurrent ? Color.white.opacity(0.10) : .clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
    }
}

// MARK: - Apple Music Square Mini Player Window (macOS)

#if os(macOS)
struct SquareMiniPlayerView: View {
    private enum DrawerPanel { case lyrics, queue }

    let model: AppModel
    @Binding var hasDrawer: Bool
    var onExpandFullMode: (() -> Void)? = nil
    @State private var drawer: DrawerPanel? = nil
    @State private var showsSettings = false
    @State private var isHoveringHero = false
    @State private var waveform: TrackWaveform?

    private var player: PlaybackCoordinator { model.playback }
    private var showsOverlayControls: Bool { isHoveringHero || showsSettings || drawer != nil }

    var body: some View {
        VStack(spacing: 0) {
            squareHero
                .frame(maxWidth: .infinity)
                .frame(height: drawer == nil ? nil : 320)
                .frame(maxHeight: drawer == nil ? .infinity : 320)

            if let drawer {
                Divider()
                drawerContent(drawer)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.regularMaterial)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(minWidth: 320, maxWidth: .infinity, minHeight: 320, maxHeight: .infinity)
        .background(Color.black)
        .ignoresSafeArea(.all)
        .animation(.snappy(duration: 0.24), value: drawer)
        .onChange(of: drawer) {
            hasDrawer = (drawer != nil)
        }
        .task(id: player.current?.id, priority: .utility) {
            waveform = nil
            guard let entry = player.current else { return }
            let result = try? await model.waveform(for: entry)
            if !Task.isCancelled { waveform = result }
        }
    }

    private var squareHero: some View {
        GeometryReader { geo in
            let side = max(geo.size.width, geo.size.height)
            ZStack {
                if let entry = player.current {
                    TrackCover(
                        model: model,
                        reference: entry.reference,
                        points: side,
                        cornerRadiusOverride: 0,
                        fillContainer: true,
                        showsBorder: false,
                        loadFromProvider: true
                    )
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                } else {
                    LinearGradient(
                        colors: [Color(white: 0.16), Color(white: 0.08)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    Image(systemName: "music.note")
                        .font(.system(size: 56, weight: .light))
                        .foregroundStyle(.white.opacity(0.3))
                }

                // Soft bottom-weighted gradient scrim (visible when hovering or drawer open)
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.18), location: 0.0),
                        .init(color: .clear, location: 0.30),
                        .init(color: .black.opacity(0.50), location: 0.62),
                        .init(color: .black.opacity(0.86), location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .opacity(showsOverlayControls ? 1 : 0)

                VStack(spacing: 0) {
                    // Top-right floating Liquid Glass pill (hover-revealed, Apple Music sized)
                    HStack {
                        Spacer()
                        HStack(spacing: 4) {
                            if let onExpandFullMode {
                                Button(action: onExpandFullMode) {
                                    Image(systemName: "pip.exit")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.95))
                                        .frame(width: 34, height: 30)
                                }
                                .accessibilityLabel("Expand Now Playing")
                                .help("Expand Full Now Playing")
                            }

                            Button {
                                drawer = (drawer == .lyrics) ? nil : .lyrics
                            } label: {
                                Image(systemName: "quote.bubble")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(drawer == .lyrics ? .white : .white.opacity(0.95))
                                    .frame(width: 34, height: 30)
                                    .background(drawer == .lyrics ? Color.accentColor : .clear, in: Circle())
                            }
                            .accessibilityLabel("Lyrics")
                            .help("Toggle Lyrics")

                            Button {
                                drawer = (drawer == .queue) ? nil : .queue
                            } label: {
                                Image(systemName: "list.bullet")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(drawer == .queue ? .white : .white.opacity(0.95))
                                    .frame(width: 34, height: 30)
                                    .background(drawer == .queue ? Color.accentColor : .clear, in: Circle())
                            }
                            .accessibilityLabel("Up Next Queue")
                            .help("Toggle Queue")

                            Button { showsSettings.toggle() } label: {
                                Image(systemName: "speaker.wave.2.fill")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.95))
                                    .frame(width: 34, height: 30)
                            }
                            .accessibilityLabel("Volume and Audio Settings")
                            .help("Volume & Audio Settings")
                            .popover(isPresented: $showsSettings) { PlaybackSettings(player: player) }
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .overtoneGlass(in: Capsule())
                        .environment(\.colorScheme, .dark)
                    }
                    .padding(.top, 10)
                    .padding(.trailing, 10)
                    .opacity(showsOverlayControls ? 1 : 0)

                    Spacer()

                    // Bottom metadata, scrubber & Apple Music-sized transport controls
                    VStack(spacing: 12) {
                        if let entry = player.current {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.display.title)
                                    .font(.title3.weight(.bold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                let subtitle = [
                                    entry.display.artists.joined(separator: ", "),
                                    entry.display.album ?? ""
                                ].filter { !$0.isEmpty }.joined(separator: " — ")
                                if !subtitle.isEmpty {
                                    Text(subtitle)
                                        .font(.subheadline)
                                        .foregroundStyle(.white.opacity(0.8))
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            PlaybackScrubber(
                                player: player,
                                waveform: waveform,
                                barHeight: 24,
                                remainingStyle: true,
                                activeColor: .white.opacity(0.95),
                                inactiveColor: .white.opacity(0.30),
                                hairlineHeight: 6
                            )
                        } else {
                            Text("No Song Playing")
                                .font(.headline)
                                .foregroundStyle(.white.opacity(0.85))
                        }

                        HStack(spacing: 24) {
                            Button(action: player.toggleShuffle) {
                                Image(systemName: "shuffle")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(player.shuffle ? .white : .white.opacity(0.75))
                                    .frame(width: 36, height: 36)
                                    .background(player.shuffle ? Color.white.opacity(0.24) : .clear, in: Circle())
                            }
                            .accessibilityLabel("Shuffle")

                            Button(action: player.previous) {
                                Image(systemName: "backward.fill")
                                    .font(.system(size: 24, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 40, height: 40)
                            }
                            .accessibilityLabel("Previous")

                            Button(action: player.toggle) {
                                Image(systemName: player.intent == .play ? "pause.fill" : "play.fill")
                                    .font(.system(size: 32, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 46, height: 46)
                            }
                            .accessibilityLabel(player.intent == .play ? "Pause" : "Play")

                            Button(action: player.next) {
                                Image(systemName: "forward.fill")
                                    .font(.system(size: 24, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 40, height: 40)
                            }
                            .accessibilityLabel("Next")

                            Button {
                                switch player.repeatMode {
                                case .off: player.repeatMode = .all
                                case .all: player.repeatMode = .one
                                case .one: player.repeatMode = .off
                                }
                            } label: {
                                Image(systemName: player.repeatMode == .one ? "repeat.1" : "repeat")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(player.repeatMode == .off ? .white.opacity(0.75) : .white)
                                    .frame(width: 36, height: 36)
                                    .background(player.repeatMode == .off ? .clear : Color.white.opacity(0.24), in: Circle())
                            }
                            .accessibilityLabel("Repeat")
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 18)
                    .opacity(showsOverlayControls ? 1 : 0)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: showsOverlayControls)
            .onHover { isHoveringHero = $0 }
        }
    }

    @ViewBuilder private func drawerContent(_ panel: DrawerPanel) -> some View {
        switch panel {
        case .lyrics:
            if let entry = player.current {
                TrackLyricsPanel(model: model, entry: entry)
                    .id(entry.id)
                    .padding(14)
            } else {
                ContentUnavailableView("No Song Playing", systemImage: "music.note")
            }
        case .queue:
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Up Next")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("\(player.queue.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                Divider()

                if player.queue.isEmpty {
                    ContentUnavailableView("Queue Is Empty", systemImage: "list.bullet")
                } else {
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(player.queue) { entry in
                                let isCurrent = player.current?.id == entry.id
                                Button { player.select(entry) } label: {
                                    HStack(spacing: 10) {
                                        TrackCover(model: model, reference: entry.reference, points: 34, loadFromProvider: true)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(entry.display.title)
                                                .font(.caption.weight(isCurrent ? .semibold : .regular))
                                                .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                                                .lineLimit(1)
                                            if !entry.display.artists.isEmpty {
                                                Text(entry.display.artists.joined(separator: ", "))
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                        }
                                        Spacer()
                                        if isCurrent {
                                            Image(systemName: "waveform")
                                                .font(.caption2)
                                                .foregroundStyle(Color.accentColor)
                                        }
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                }
            }
        }
    }
}
#endif

// MARK: - Playback Settings Popover (Volume, Audio Chain, EQ)

struct PlaybackSettings: View {
    @Bindable var player: PlaybackCoordinator

    var body: some View {
        Form {
            #if os(macOS)
            if player.format?.hasPrefix("Native") == true {
                Section("Volume") {
                    HStack(spacing: 8) {
                        Image(systemName: "speaker.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Slider(value: $player.nativeVolume, in: 0...1)
                            .accessibilityLabel("Playback Volume")
                        Image(systemName: "speaker.wave.3.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if player.current != nil {
                Section("Volume") {
                    Text("Apple Music playback uses your system volume.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            #endif
            if let format = player.format {
                Section("Audio Chain") {
                    Text(format)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if player.format?.hasPrefix("Native") == true {
                Section("Native Engine") {
                    Picker("Loudness Compensation", selection: Binding(get: { player.loudnessMode }, set: player.setLoudnessMode)) {
                        ForEach(LoudnessMode.allCases) { Text($0.rawValue.capitalized).tag($0) }
                    }
                }
                Section("Equalizer") {
                    ForEach(Array(["Bass", "Mid", "Treble"].enumerated()), id: \.offset) { index, band in
                        Slider(value: $player.eq[index], in: -12...12) { Text(band) }
                    }
                }
            }
            Section {
                Button("Stop Playback", systemImage: "stop.fill", role: .destructive, action: player.stop)
            }
        }
        .formStyle(.grouped)
        #if os(macOS)
        .frame(width: 300, height: player.format?.hasPrefix("Native") == true ? 370 : 155)
        #endif
    }
}

// MARK: - MenuBar Extra Mini Player

struct MenuBarPlayerView: View {
    @Environment(\.colorSchemeContrast) private var contrast
    let model: AppModel
    @State private var ambientTint: TrackArtwork.Tint?
    @State private var showsError = false

    private var player: PlaybackCoordinator { model.playback }

    var body: some View {
        VStack(spacing: 12) {
            if let entry = player.current {
                let source = model.sources.first { $0.id == entry.reference.sourceID }
                HStack(spacing: 12) {
                    TrackCover(
                        model: model,
                        reference: entry.reference,
                        points: 52,
                        loadFromProvider: true,
                        onTintChange: { ambientTint = $0 }
                    )
                    .shadow(color: .black.opacity(0.16), radius: 6, y: 3)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.display.title)
                            .font(.headline)
                            .lineLimit(1)
                        if !entry.display.artists.isEmpty {
                            Text(entry.display.artists.joined(separator: ", "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        if let source {
                            SourceBadgePill(kind: source.kind, text: source.name)
                                .padding(.top, 2)
                        }
                    }

                    Spacer(minLength: 0)

                    if let error = player.error {
                        Button { showsError.toggle() } label: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                        .buttonStyle(.plain)
                        .popover(isPresented: $showsError) {
                            Text(error)
                                .font(.caption)
                                .padding(12)
                                .frame(width: 220, alignment: .leading)
                        }
                    }
                }

                PlaybackScrubber(player: player, barHeight: 16, remainingStyle: true)

                HStack(spacing: 28) {
                    Button(action: player.previous) {
                        Image(systemName: "backward.fill").font(.body)
                    }
                    .accessibilityLabel("Previous")

                    Button(action: player.toggle) {
                        Image(systemName: player.intent == .play ? "pause.circle.fill" : "play.circle.fill")
                            .font(.title2)
                    }
                    .accessibilityLabel(player.intent == .play ? "Pause" : "Play")

                    Button(action: player.next) {
                        Image(systemName: "forward.fill").font(.body)
                    }
                    .accessibilityLabel("Next")
                }
                .buttonStyle(.plain)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "music.note")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("No Song Playing")
                        .font(.headline)
                    Text("Choose a song in Overtone to start listening.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.vertical, 12)
            }
        }
        .padding(16)
        .frame(width: 320)
        .background {
            if let ambientTint, contrast == .standard {
                LinearGradient(
                    colors: [
                        Color(red: ambientTint.red, green: ambientTint.green, blue: ambientTint.blue).opacity(0.18),
                        .clear
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
    }
}

struct PlexStatisticsView: View {
    private enum LoadState {
        case loading, unavailable, failed
        case loaded(Library.PlexStatistics)
    }

    let model: AppModel
    let reference: SourceItemRef
    var showsStatus = false
    @State private var state = LoadState.loading

    var body: some View {
        Group {
            if case let .loaded(statistics) = state {
                if let viewCount = statistics.viewCount {
                    LabeledContent("Plex Plays", value: viewCount.formatted())
                }
                if let userRating = statistics.userRating {
                    LabeledContent("Plex Rating", value: userRating.formatted(.number.precision(.fractionLength(0...1))))
                }
            } else if showsStatus {
                switch state {
                case .loading: ProgressView().accessibilityLabel("Loading Plex Statistics")
                case .unavailable: Text("No Plex Statistics Available").foregroundStyle(.secondary)
                case .failed: Text("Could Not Load Plex Statistics").foregroundStyle(.secondary)
                case .loaded: EmptyView()
                }
            }
        }
        .task(id: model.revision) {
            do {
                let statistics = try await model.plexStatistics(for: reference)
                if !Task.isCancelled { state = statistics.map(LoadState.loaded) ?? .unavailable }
            } catch {
                if !Task.isCancelled { state = .failed }
            }
        }
    }
}

struct PlaybackScrubber: View {
    let player: PlaybackCoordinator
    var waveform: TrackWaveform? = nil
    var barHeight: CGFloat = 20
    var showsTimeLabels: Bool = true
    var remainingStyle: Bool = false
    var activeColor: Color = .accentColor
    var inactiveColor: Color = .secondary.opacity(0.24)
    var hairlineHeight: CGFloat = 4
    @State private var preview: Double?
    @State private var isEditing = false

    private var position: Double { min(max(0, preview ?? player.position), player.duration) }
    private var progress: Double { player.duration > 0 ? min(max(0, position / player.duration), 1) : 0 }
    private var isDisabled: Bool { player.phase == .preparing || player.phase == .resolving }

    var body: some View {
        Group {
            if player.duration.isFinite && player.duration > 0 {
                let elapsed = formatted(position)
                let total = formatted(player.duration)
                let trailingLabel = remainingStyle ? "-\(formatted(max(0, player.duration - position)))" : total
                VStack(spacing: showsTimeLabels ? 4 : 0) {
                    GeometryReader { geo in
                        let width = max(geo.size.width, 1)
                        Group {
                            if let waveform, !waveform.barHeights.isEmpty {
                                WaveformStrip(
                                    values: waveform.barHeights,
                                    progress: progress,
                                    activeColor: activeColor,
                                    inactiveColor: inactiveColor
                                )
                            } else {
                                ZStack(alignment: .leading) {
                                    Capsule()
                                        .fill(inactiveColor)
                                        .frame(height: isEditing ? hairlineHeight + 2 : hairlineHeight)
                                    Capsule()
                                        .fill(activeColor)
                                        .frame(width: max(0, width * progress), height: isEditing ? hairlineHeight + 2 : hairlineHeight)
                                }
                                .frame(maxHeight: .infinity)
                            }
                        }
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    guard !isDisabled else { return }
                                    isEditing = true
                                    let ratio = min(max(0, value.location.x / width), 1)
                                    preview = ratio * player.duration
                                }
                                .onEnded { value in
                                    guard !isDisabled else { return }
                                    let ratio = min(max(0, value.location.x / width), 1)
                                    let target = ratio * player.duration
                                    isEditing = false
                                    preview = nil
                                    player.seek(target)
                                }
                        )
                    }
                    .frame(height: waveform == nil ? max(10, hairlineHeight + 8) : barHeight)
                    .animation(.snappy(duration: 0.14), value: isEditing)
                    .opacity(isDisabled ? 0.5 : 1.0)
                    .accessibilityElement()
                    .accessibilityLabel("Playback Position")
                    .accessibilityValue(Text("\(elapsed) of \(total)"))
                    .accessibilityAdjustableAction { direction in
                        guard !isDisabled else { return }
                        let step = max(5, player.duration * 0.05)
                        switch direction {
                        case .increment: player.seek(min(player.duration, position + step))
                        case .decrement: player.seek(max(0, position - step))
                        @unknown default: break
                        }
                    }

                    if showsTimeLabels {
                        HStack {
                            Text(elapsed)
                            Spacer()
                            Text(trailingLabel)
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(remainingStyle ? activeColor.opacity(0.65) : .secondary)
                        .accessibilityHidden(true)
                    }
                }
            }
        }
        .onChange(of: player.current?.id) {
            isEditing = false
            preview = nil
        }
    }

    private func formatted(_ seconds: Double) -> String {
        Duration.seconds(seconds.rounded(.down))
            .formatted(.time(pattern: player.duration >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}

struct TrackLyricsPanel: View {
    let model: AppModel
    let entry: QueueEntry
    var immersiveStyle = false
    @State private var lyrics: TrackLyrics?
    @State private var canLookup = false
    @State private var lookupAttempt = 0
    @State private var lookupRevision: Int?
    @State private var lyricError: String?

    private struct Request: Equatable {
        let libraryRevision: Int
        let decodedDuration: Double?
        let attempt: Int
    }

    private var lookupOnline: Bool { lookupRevision == model.revision }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !immersiveStyle {
                Text(entry.display.title)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
            }
            lyricBody
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: Request(libraryRevision: model.revision, decodedDuration: model.playback.decodedFileDuration,
                          attempt: lookupAttempt)) {
            lyrics = nil
            lyricError = nil
            do {
                let result = try await model.lyrics(for: entry, online: lookupOnline)
                let available = await model.canLookupLyrics(for: entry)
                guard !Task.isCancelled else { return }
                lyrics = result
                canLookup = available
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { lyricError = (error as? LyricsService.LookupError)?.errorDescription ?? "Lyrics could not be loaded." }
            }
        }
    }

    private func requestOnlineLookup() {
        lookupRevision = model.revision
        lookupAttempt += 1
    }

    @ViewBuilder private var lyricBody: some View {
        if let lyricError {
            VStack(alignment: .leading, spacing: 8) {
                Text(lyricError).foregroundStyle(.secondary)
                Button("Retry", action: requestOnlineLookup)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        } else {
            switch lyrics {
            case let .synchronized(lines):
                TimedLyrics(
                    lines: lines,
                    time: model.playback.position,
                    immersiveStyle: immersiveStyle,
                    seek: model.playback.seek
                )
            case let .plain(text):
                ScrollView {
                    Text(text)
                        .font(immersiveStyle ? .title3.weight(.medium) : .body)
                        .lineSpacing(immersiveStyle ? 10 : 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.hidden)
            case .instrumental:
                ContentUnavailableView("Instrumental", systemImage: "music.quarternote.3")
            case .notFound:
                ContentUnavailableView {
                    Label(lookupOnline ? "No Matching Lyrics" : "No Lyrics Available", systemImage: "quote.bubble")
                } actions: {
                    if !lookupOnline, canLookup {
                        Button("Look Up on LRCLIB", action: requestOnlineLookup)
                            .buttonStyle(.bordered)
                    }
                }
            case nil:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("Loading Lyrics")
            }
        }
    }
}

private struct TimedLyrics: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    let lines: [TrackLyrics.Line]
    let time: Double
    var immersiveStyle = false
    let seek: (Double) -> Void

    private var current: Int? { lines.lastIndex { $0.time <= time } }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: immersiveStyle ? 26 : 16) {
                    ForEach(lines.indices, id: \.self) { index in
                        let isActive = current == index
                        Button { seek(lines[index].time) } label: {
                            Text(lines[index].text.isEmpty ? "♪" : lines[index].text)
                                .font(lyricFont(isActive: isActive))
                                .foregroundStyle(lyricColor(isActive: isActive))
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .blur(radius: immersiveStyle && !isActive && !reduceMotion && contrast == .standard ? 1.0 : 0)
                                .scaleEffect(isActive && !reduceMotion ? 1.02 : 1.0, anchor: .leading)
                                .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: isActive)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isActive ? .isSelected : [])
                        .id(index)
                    }
                }
                .padding(.vertical, immersiveStyle ? 48 : 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            .onChange(of: current, initial: true) {
                if let current {
                    if reduceMotion {
                        proxy.scrollTo(current, anchor: .center)
                    } else {
                        withAnimation(.snappy(duration: 0.32)) {
                            proxy.scrollTo(current, anchor: .center)
                        }
                    }
                }
            }
        }
    }

    private func lyricFont(isActive: Bool) -> Font {
        if immersiveStyle {
            return isActive ? .system(size: 26, weight: .bold) : .system(size: 22, weight: .semibold)
        }
        return isActive ? .title3.weight(.bold) : .body.weight(.medium)
    }

    private func lyricColor(isActive: Bool) -> Color {
        if immersiveStyle {
            return isActive ? .white : .white.opacity(0.36)
        }
        return isActive ? .primary : .secondary.opacity(0.55)
    }
}

private struct WaveformStrip: View {
    let values: [Float]
    let progress: Double
    var activeColor: Color = .accentColor
    var inactiveColor: Color = .secondary.opacity(0.28)

    var body: some View {
        Canvas { context, size in
            guard !values.isEmpty else { return }
            let count = values.count
            let step = size.width / Double(count)
            let barWidth = max(1.5, step * 0.58)
            var played = Path()
            var remaining = Path()
            for (index, value) in values.enumerated() {
                let height = max(3, Double(value) * size.height)
                let rect = CGRect(
                    x: Double(index) * step + (step - barWidth) / 2,
                    y: (size.height - height) / 2,
                    width: barWidth,
                    height: height
                )
                let rounded = Path(roundedRect: rect, cornerRadius: barWidth / 2)
                if Double(index) / Double(count) <= progress {
                    played.addPath(rounded)
                } else {
                    remaining.addPath(rounded)
                }
            }
            context.fill(played, with: .color(activeColor))
            context.fill(remaining, with: .color(inactiveColor))
        }
        .accessibilityHidden(true)
    }
}
