import OvertoneCore
import ImageIO
import SwiftUI

struct TrackCover: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorSchemeContrast) private var contrast
    let model: AppModel
    let reference: SourceItemRef
    let points: CGFloat
    var loadFromProvider = false
    var offersOnlineLookup = false
    var onTintChange: ((TrackArtwork.Tint?) -> Void)? = nil
    @State private var image: CGImage?
    @State private var tint: TrackArtwork.Tint?
    @State private var canLookUp = false
    @State private var coverAttempt = 0
    @State private var lookupStatus: LookupStatus?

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
        if points >= 160 { return 16 }
        if points >= 60 { return 12 }
        return 6
    }

    var body: some View {
        let pixels = Int((points * displayScale).rounded(.up))
        VStack(spacing: 8) {
            picture
            if offersOnlineLookup, image == nil {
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
            tint = nil
            onTintChange?(nil)
            let online = offersOnlineLookup && coverAttempt > 0
            lookupStatus = online ? .searching : nil
            do {
                let result = try await model.artwork(for: reference, pixels: pixels, loadFromProvider: loadFromProvider,
                                                     lookupOnline: online)
                if let result, let loaded = await Self.loadThumbnail(result.url), !Task.isCancelled {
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
            if let image {
                Image(decorative: image, scale: displayScale)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "music.note")
                    .font(points >= 120 ? .system(size: points * 0.3, weight: .light) : (points > 60 ? .largeTitle : .body))
                    .foregroundStyle(.secondary.opacity(0.75))
            }
        }
        .frame(width: points, height: points)
        .background {
            if let tint, contrast == .standard {
                Color(red: tint.red, green: tint.green, blue: tint.blue).opacity(0.24)
            } else {
                Color.secondary.opacity(0.12)
            }
        }
        .clipShape(.rect(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
        }
        .accessibilityHidden(true)
    }

    private nonisolated static func loadThumbnail(_ url: URL) async -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

struct NowPlayingDetails: View {
    private enum Panel { case playback, lyrics }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var panel: Panel = .playback
    @State private var showsSettings = false
    @State private var ambientTint: TrackArtwork.Tint?
    let model: AppModel

    var body: some View {
        NavigationStack {
            ZStack {
                if let ambientTint, contrast == .standard {
                    LinearGradient(
                        colors: [
                            Color(red: ambientTint.red, green: ambientTint.green, blue: ambientTint.blue).opacity(0.28),
                            Color(red: ambientTint.red, green: ambientTint.green, blue: ambientTint.blue).opacity(0.08),
                            Color.clear
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .ignoresSafeArea()
                    .animation(.easeInOut(duration: 0.35), value: model.playback.current?.id)
                }

                Group {
                    if let entry = model.playback.current {
                        VStack(spacing: 0) {
                            Picker("Now Playing Panel", selection: $panel) {
                                Text("Playback").tag(Panel.playback)
                                Text("Lyrics").tag(Panel.lyrics)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(maxWidth: 260)
                            .padding(.horizontal)
                            .padding(.top, 10)
                            .padding(.bottom, 6)

                            switch panel {
                            case .playback:
                                TrackPresentation(model: model, entry: entry, ambientTint: $ambientTint)
                                    .id(entry.id)
                            case .lyrics:
                                TrackLyricsPanel(model: model, entry: entry)
                                    .id(entry.id)
                                    .padding(.horizontal, 20)
                                    .padding(.vertical, 12)
                            }
                        }
                    } else {
                        ContentUnavailableView("No Song Playing", systemImage: "music.note")
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Now Playing")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Playback Settings", systemImage: "slider.horizontal.3") { showsSettings.toggle() }
                        .popover(isPresented: $showsSettings) { PlaybackSettings(player: model.playback) }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 580)
        #endif
    }
}

struct PlaybackSettings: View {
    @Bindable var player: PlaybackCoordinator

    var body: some View {
        Form {
            if let format = player.format {
                Section("Audio Chain") {
                    Text(format)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if player.format?.hasPrefix("Native") == true {
                Section("Native Engine") {
                    #if os(macOS)
                    Slider(value: $player.nativeVolume, in: 0...1) { Text("Playback Volume") }
                    #endif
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
        .frame(width: 310, height: player.format?.hasPrefix("Native") == true ? 360 : 180)
        #endif
    }
}

private struct TrackPresentation: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let model: AppModel
    let entry: QueueEntry
    @Binding var ambientTint: TrackArtwork.Tint?
    @State private var waveform: TrackWaveform?
    @State private var showsSignalPath = false

    private var player: PlaybackCoordinator { model.playback }
    private var source: Source? { model.sources.first { $0.id == entry.reference.sourceID } }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                TrackCover(
                    model: model,
                    reference: entry.reference,
                    points: 224,
                    loadFromProvider: true,
                    offersOnlineLookup: true,
                    onTintChange: { ambientTint = $0 }
                )
                .shadow(color: shadowColor, radius: 22, y: 12)
                .scaleEffect(reduceMotion || player.intent == .play ? 1.0 : 0.94)
                .animation(reduceMotion ? nil : .spring(duration: 0.35, bounce: 0.22), value: player.intent == .play)
                .padding(.top, 8)

                VStack(spacing: 6) {
                    Text(entry.display.title)
                        .font(.title2.weight(.bold))
                        .lineLimit(2)
                    let subtitle = [
                        entry.display.artists.joined(separator: ", "),
                        entry.display.album ?? ""
                    ].filter { !$0.isEmpty }.joined(separator: " — ")
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    HStack(spacing: 8) {
                        if let source {
                            Button { showsSignalPath.toggle() } label: {
                                SourceBadgePill(kind: source.kind, text: badgeText(for: source))
                            }
                            .buttonStyle(.plain)
                            .popover(isPresented: $showsSignalPath) {
                                SignalPathPopover(sourceName: source.name, sourceKind: source.kind, format: player.format)
                            }
                        } else if let format = player.format {
                            Button { showsSignalPath.toggle() } label: {
                                SourceBadgePill(kind: nil, text: format)
                            }
                            .buttonStyle(.plain)
                            .popover(isPresented: $showsSignalPath) {
                                SignalPathPopover(sourceName: nil, sourceKind: nil, format: format)
                            }
                        }
                    }
                    .padding(.top, 4)

                    if let source, source.kind == .plex {
                        PlexStatisticsView(model: model, reference: entry.reference)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.top, 2)
                    }
                }
                .multilineTextAlignment(.center)

                PlaybackScrubber(player: player, waveform: waveform, barHeight: 36)
                    .padding(.top, 4)

                HStack(spacing: 34) {
                    Button(action: player.previous) {
                        Image(systemName: "backward.fill")
                            .font(.title2)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Previous")

                    Button(action: player.toggle) {
                        Image(systemName: player.intent == .play ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 52))
                            .foregroundStyle(.primary)
                    }
                    .accessibilityLabel(player.intent == .play ? "Pause" : "Play")

                    Button(action: player.next) {
                        Image(systemName: "forward.fill")
                            .font(.title2)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Next")
                }
                .buttonStyle(.plain)

                #if os(macOS)
                if player.format?.hasPrefix("Native") == true {
                    HStack(spacing: 10) {
                        Image(systemName: "speaker.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Slider(value: Binding(get: { player.nativeVolume }, set: { player.nativeVolume = $0 }), in: 0...1)
                            .controlSize(.small)
                            .accessibilityLabel("Playback Volume")
                        Image(systemName: "speaker.wave.3.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                }
                #endif

                if let error = player.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            .frame(maxWidth: 440)
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity)
        }
        .task(id: model.downloaded.contains(entry.reference), priority: .utility) {
            let result = try? await model.waveform(for: entry)
            if !Task.isCancelled { waveform = result }
        }
    }

    private var shadowColor: Color {
        if let ambientTint {
            return Color(red: ambientTint.red, green: ambientTint.green, blue: ambientTint.blue).opacity(0.45)
        }
        return .black.opacity(0.22)
    }

    private func badgeText(for source: Source) -> String {
        if let format = player.format, !format.isEmpty {
            let concise = format.components(separatedBy: " · ").first ?? format
            return "\(source.name) · \(concise)"
        }
        return source.name
    }
}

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

                PlaybackScrubber(player: player, barHeight: 16)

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
                VStack(spacing: 4) {
                    GeometryReader { geo in
                        let width = max(geo.size.width, 1)
                        Group {
                            if let waveform, !waveform.barHeights.isEmpty {
                                WaveformStrip(values: waveform.barHeights, progress: progress)
                            } else {
                                ZStack(alignment: .leading) {
                                    Capsule()
                                        .fill(.secondary.opacity(0.22))
                                        .frame(height: isEditing ? 6 : 4)
                                    Capsule()
                                        .fill(Color.accentColor)
                                        .frame(width: max(0, width * progress), height: isEditing ? 6 : 4)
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
                    .frame(height: waveform == nil ? 16 : barHeight)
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
                            Text(total)
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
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
            Text(entry.display.title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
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
                TimedLyrics(lines: lines, time: model.playback.position, seek: model.playback.seek)
            case let .plain(text):
                ScrollView {
                    Text(text)
                        .font(.body)
                        .lineSpacing(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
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
    let lines: [TrackLyrics.Line]
    let time: Double
    let seek: (Double) -> Void

    private var current: Int? { lines.lastIndex { $0.time <= time } }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(lines.indices, id: \.self) { index in
                        let isActive = current == index
                        Button { seek(lines[index].time) } label: {
                            Text(lines[index].text.isEmpty ? "♪" : lines[index].text)
                                .font(isActive ? .title3.weight(.bold) : .body.weight(.medium))
                                .foregroundStyle(isActive ? Color.primary : Color.secondary.opacity(0.55))
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .scaleEffect(isActive && !reduceMotion ? 1.02 : 1.0, anchor: .leading)
                                .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: isActive)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isActive ? .isSelected : [])
                        .id(index)
                    }
                }
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: current, initial: true) {
                if let current {
                    if reduceMotion {
                        proxy.scrollTo(current, anchor: .center)
                    } else {
                        withAnimation(.snappy(duration: 0.3)) {
                            proxy.scrollTo(current, anchor: .center)
                        }
                    }
                }
            }
        }
    }
}

private struct WaveformStrip: View {
    let values: [Float]
    let progress: Double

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
            context.fill(played, with: .color(.accentColor))
            context.fill(remaining, with: .color(.secondary.opacity(0.28)))
        }
        .accessibilityHidden(true)
    }
}
