import OvertoneCore
import SwiftUI

enum OvertoneTheme {
    static let accent = Color("AccentColor")
    static let localBadge = Color(red: 0.38, green: 0.44, blue: 0.92)
    static let webDAVBadge = Color(red: 0.14, green: 0.65, blue: 0.72)
    static let plexBadge = Color(red: 0.90, green: 0.63, blue: 0.05)
    static let appleMusicBadge = Color(red: 0.98, green: 0.24, blue: 0.36)

    static let palettes: [[Color]] = [
        [Color(red: 0.16, green: 0.28, blue: 0.44), Color(red: 0.56, green: 0.36, blue: 0.28)],
        [Color(red: 0.38, green: 0.20, blue: 0.24), Color(red: 0.14, green: 0.12, blue: 0.18)],
        [Color(red: 0.15, green: 0.18, blue: 0.24), Color(red: 0.42, green: 0.48, blue: 0.54)],
        [Color(red: 0.22, green: 0.36, blue: 0.32), Color(red: 0.12, green: 0.18, blue: 0.20)],
        [Color(red: 0.48, green: 0.24, blue: 0.34), Color(red: 0.22, green: 0.14, blue: 0.24)],
        [Color(red: 0.36, green: 0.24, blue: 0.48), Color(red: 0.16, green: 0.12, blue: 0.26)],
        [Color(red: 0.50, green: 0.30, blue: 0.18), Color(red: 0.22, green: 0.14, blue: 0.12)],
        [Color(red: 0.18, green: 0.34, blue: 0.52), Color(red: 0.12, green: 0.18, blue: 0.30)]
    ]

    static func palette(for seed: String) -> [Color] {
        var hash: UInt64 = 14695981039346656037
        for byte in seed.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return palettes[Int(hash % UInt64(palettes.count))]
    }

    static func initials(for name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "?" }
        let parts = trimmed.split(whereSeparator: { $0.isWhitespace })
        if parts.count >= 2, let first = parts[0].first, let second = parts[1].first {
            return String([first, second]).uppercased()
        }
        return String(trimmed.prefix(2)).uppercased()
    }
}

extension SourceKind {
    var displayName: String {
        switch self {
        case .local: "Local"
        case .webDAV: "WebDAV"
        case .plex: "Plex"
        case .appleMusic: "Apple Music"
        }
    }

    var symbolName: String {
        switch self {
        case .local: "folder"
        case .webDAV: "network"
        case .plex: "server.rack"
        case .appleMusic: "music.note"
        }
    }

    var badgeColor: Color {
        switch self {
        case .local: OvertoneTheme.localBadge
        case .webDAV: OvertoneTheme.webDAVBadge
        case .plex: OvertoneTheme.plexBadge
        case .appleMusic: OvertoneTheme.appleMusicBadge
        }
    }
}

extension View {
    @ViewBuilder
    func overtoneGlass<S: InsettableShape>(in shape: S, interactive: Bool = true) -> some View {
        if #available(macOS 26.0, iOS 26.0, *) {
            if interactive {
                self.glassEffect(.regular.interactive(), in: shape)
            } else {
                self.glassEffect(.regular, in: shape)
            }
        } else {
            self
                .background(.ultraThinMaterial, in: shape)
                .overlay {
                    shape.strokeBorder(.white.opacity(0.18), lineWidth: 0.5)
                }
        }
    }
}

struct SourceBadgePill: View {
    let kind: SourceKind?
    let text: String

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(kind?.badgeColor ?? .secondary)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(.quaternary.opacity(0.65), in: Capsule())
    }
}

struct SignalPathPopover: View {
    let sourceName: String?
    let sourceKind: SourceKind?
    let format: String?

    private var steps: [String] {
        guard let format, !format.isEmpty else { return [] }
        return format
            .components(separatedBy: " · ")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Audio Signal Path", systemImage: "waveform.path.ecg")
                .font(.headline)
            Divider()
            if let sourceName {
                HStack(alignment: .top, spacing: 8) {
                    Circle()
                        .fill(sourceKind?.badgeColor ?? OvertoneTheme.accent)
                        .frame(width: 7, height: 7)
                        .padding(.top, 4)
                    Text("Source: \(sourceName)")
                        .font(.caption)
                }
            }
            ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                HStack(alignment: .top, spacing: 8) {
                    Circle()
                        .fill(OvertoneTheme.accent)
                        .frame(width: 7, height: 7)
                        .padding(.top, 4)
                    Text(step)
                        .font(.caption)
                }
            }
            if sourceName == nil && steps.isEmpty {
                Text("No active audio chain details.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .frame(width: 280, alignment: .leading)
    }
}
