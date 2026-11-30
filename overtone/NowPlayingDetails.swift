import ImageIO
import SwiftUI

struct TrackCover: View {
    @Environment(\.displayScale) private var displayScale
    let model: AppModel
    let reference: SourceItemRef
    let points: CGFloat
    var loadIfNeeded = false
    var offersOnlineLookup = false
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
        let revision: Int
        let attempt: Int
    }

    var body: some View {
        let pixels = Int((points * displayScale).rounded(.up))
        VStack(spacing: 6) {
            picture
            if offersOnlineLookup, image == nil {
                switch lookupStatus {
                case .searching:
                    ProgressView().controlSize(.small).accessibilityLabel("Looking Up Cover")
                case .noMatch:
                    Text("No Matching Cover").font(.caption).foregroundStyle(.secondary)
                case let .failed(message):
                    Text(message).font(.caption).foregroundStyle(.secondary)
                    Button("Retry Cover Lookup") { coverAttempt += 1 }.font(.caption)
                case nil:
                    if canLookUp { Button("Find Cover Online") { coverAttempt += 1 }.font(.caption) }
                }
            }
        }
        .task(id: Request(reference: reference, pixels: pixels, revision: loadIfNeeded ? 0 : model.artworkRevision,
                          attempt: coverAttempt)) {
            image = nil
            tint = nil
            let online = offersOnlineLookup && coverAttempt > 0
            lookupStatus = online ? .searching : nil
            do {
                let result = try await model.artwork(for: reference, pixels: pixels, loadIfNeeded: loadIfNeeded,
                                                     lookupOnline: online)
                if let result, let loaded = await Self.loadThumbnail(result.url), !Task.isCancelled {
                    image = loaded
                    tint = result.artwork.tint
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
                    .scaledToFit()
            } else {
                Image(systemName: "music.note")
                    .font(points > 60 ? .largeTitle : .body)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: points, height: points)
        .background {
            if let tint {
                Color(red: tint.red, green: tint.green, blue: tint.blue).opacity(0.24)
            } else {
                Color.secondary.opacity(0.12)
            }
        }
        .clipShape(.rect(cornerRadius: points > 60 ? 12 : 5))
        .accessibilityHidden(true)
    }

    private nonisolated static func loadThumbnail(_ url: URL) async -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

struct NowPlayingDetails: View {
    @Environment(\.dismiss) private var dismiss
    let model: AppModel

    var body: some View {
        NavigationStack {
            Group {
                if let entry = model.playback.current {
                    TrackPresentation(model: model, entry: entry).id(entry.id)
                } else {
                    ContentUnavailableView("No Song Playing", systemImage: "music.note")
                }
            }
            .navigationTitle("Now Playing")
            .toolbar { Button("Done", action: { dismiss() }) }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 580)
        #endif
    }
}

private struct TrackPresentation: View {
    let model: AppModel
    let entry: QueueEntry
    @State private var waveform: TrackWaveform?
    @State private var lyrics: TrackLyrics?
    @State private var scrub: Double?
    @State private var canLookup = false
    @State private var lookupAttempt = 0
    @State private var lyricError: String?

    private var player: PlaybackCoordinator { model.playback }
    private var position: Double { scrub ?? player.position }

    var body: some View {
        VStack(spacing: 14) {
            TrackCover(model: model, reference: entry.reference, points: 150, loadIfNeeded: true, offersOnlineLookup: true)
            VStack(spacing: 3) {
                Text(entry.display.title).font(.title2).bold().multilineTextAlignment(.center)
                if !entry.display.artists.isEmpty {
                    Text(entry.display.artists.joined(separator: ", ")).foregroundStyle(.secondary)
                }
            }
            if player.duration > 0 {
                if let waveform {
                    WaveformStrip(values: waveform.barHeights, progress: position / player.duration)
                }
                Slider(value: Binding(get: { min(player.duration, max(0, position)) }, set: { scrub = $0 }),
                       in: 0...player.duration) { editing in
                    if !editing, let scrub {
                        player.seek(scrub)
                        self.scrub = nil
                    }
                }
                .accessibilityLabel("Playback Position")
            }
            HStack(spacing: 24) {
                Button("Previous", systemImage: "backward.end.fill", action: player.previous)
                Button(player.intent == .play ? "Pause" : "Play",
                       systemImage: player.intent == .play ? "pause.fill" : "play.fill", action: player.toggle)
                Button("Next", systemImage: "forward.end.fill", action: player.next)
            }
            .labelStyle(.iconOnly)
            Divider()
            lyricBody.frame(maxHeight: .infinity)
        }
        .padding()
        .task(id: model.downloaded.contains(entry.reference), priority: .utility) {
            let result = try? await model.waveform(for: entry)
            if !Task.isCancelled { waveform = result }
        }
        .task(id: lookupAttempt) {
            lyrics = nil
            lyricError = nil
            do {
                let result = try await model.lyrics(for: entry, online: lookupAttempt > 0)
                guard !Task.isCancelled else { return }
                lyrics = result
                canLookup = await model.canLookupLyrics(for: entry)
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { lyricError = (error as? LyricsService.LookupError)?.errorDescription ?? "Lyrics could not be loaded." }
            }
        }
    }

    @ViewBuilder private var lyricBody: some View {
        if let lyricError {
            Text(lyricError).foregroundStyle(.secondary)
            Button("Retry") { lookupAttempt += 1 }
        } else {
            switch lyrics {
            case let .synchronized(lines): TimedLyrics(lines: lines, time: player.position, seek: player.seek)
            case let .plain(text):
                ScrollView { Text(text).frame(maxWidth: .infinity, alignment: .leading) }
            case .instrumental:
                Text("Instrumental").foregroundStyle(.secondary)
            case .notFound:
                Text(lookupAttempt > 0 ? "No Matching Lyrics" : "No Lyrics Available").foregroundStyle(.secondary)
                if lookupAttempt == 0, canLookup { Button("Look Up on LRCLIB") { lookupAttempt += 1 } }
            case nil:
                ProgressView().accessibilityLabel("Loading Lyrics")
            }
        }
    }
}

private struct TimedLyrics: View {
    let lines: [TrackLyrics.Line]
    let time: Double
    let seek: (Double) -> Void

    private var current: Int? { lines.lastIndex { $0.time <= time } }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(lines.indices, id: \.self) { index in
                        Button { seek(lines[index].time) } label: {
                            Text(lines[index].text.isEmpty ? "♪" : lines[index].text)
                                .fontWeight(current == index ? .semibold : .regular)
                                .foregroundStyle(current == index ? .primary : .secondary)
                                .multilineTextAlignment(.leading)
                        }
                        .buttonStyle(.plain)
                        .id(index)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: current, initial: true) {
                if let current { proxy.scrollTo(current, anchor: .center) }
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
            let step = size.width / Double(values.count)
            var played = Path()
            var remaining = Path()
            for (index, value) in values.enumerated() {
                let height = max(1, Double(value) * size.height)
                let bar = CGRect(x: Double(index) * step, y: (size.height - height) / 2,
                                 width: max(0.5, step * 0.68), height: height)
                if Double(index) / Double(values.count) < progress { played.addRect(bar) }
                else { remaining.addRect(bar) }
            }
            context.fill(played, with: .color(.accentColor))
            context.fill(remaining, with: .color(.secondary.opacity(0.45)))
        }
        .frame(height: 34)
        .accessibilityHidden(true)
    }
}
