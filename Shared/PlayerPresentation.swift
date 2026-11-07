import BatonShareKit
import BatonSubsonicKit
import ImageIO
import SwiftUI

/// Presentation shared by the library player and incoming, isolated share players.
struct PlayerArtworkStyle: ViewModifier {
    let side: CGFloat
    let accent: Color
    func body(content: Content) -> some View {
        content.frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .shadow(color: Color.playingGlowTint(accent), radius: 24, y: 8)
    }
}

struct PlayerTrackHeading: View {
    let title: String
    var artist: String?
    var album: String? = nil
    var body: some View {
        VStack(spacing: 4) {
            Text(DisplayName.title(title)).font(.title3.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            if let artist = DisplayName.artist(artist) {
                Text(artist).font(.subheadline).foregroundStyle(.secondary)
            }
            if let album = DisplayName.artist(album) {
                Text(album).font(.caption).foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center).frame(maxWidth: .infinity)
    }
}

struct PlayerPlayPauseIcon: View {
    let isPlaying: Bool
    var busy = false
    var body: some View {
        ZStack {
            Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                .font(.system(size: 66)).opacity(busy ? 0.25 : 1)
            if busy { ProgressView().controlSize(.regular) }
        }
        .frame(width: 76, height: 76)
        .accessibilityHidden(true)
    }
}

enum PlayerClock {
    static func text(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let bounded = Int(min(seconds, 31_536_000))
        if bounded >= 3600 { return String(format: "%d:%02d:%02d", bounded / 3600, bounded / 60 % 60, bounded % 60) }
        return String(format: "%d:%02d", bounded / 60, bounded % 60)
    }
}

struct IncomingPlayerTimeline: View {
    let position: Double
    let duration: Double
    let canSeek: Bool
    let identifier: String
    let seek: (Double) -> Void
    @State private var scrub: Double?
    var body: some View {
        VStack(spacing: 2) {
            Slider(value: Binding(get: { scrub ?? min(max(0, position), max(1, duration)) },
                                  set: { scrub = $0 }), in: 0...max(1, duration), onEditingChanged: { editing in
                if !editing { if let scrub { seek(scrub) }; scrub = nil }
            })
            .disabled(!canSeek).accessibilityLabel("Playback position")
            .accessibilityIdentifier(identifier + ".seek")
            HStack {
                Text(PlayerClock.text(scrub ?? position)).accessibilityIdentifier(identifier + ".elapsed")
                Spacer()
                Text(PlayerClock.text(duration))
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }
}

struct IncomingPlayerTransport: View {
    let isPlaying: Bool
    let busy: Bool
    let disabled: Bool
    let identifier: String
    var previous: (() -> Void)? = nil
    var next: (() -> Void)? = nil
    var canPrevious = false
    var canNext = false
    let play: () -> Void
    var body: some View {
        HStack(spacing: 38) {
            if let previous {
                Button(action: previous) { Image(systemName: "backward.fill").font(.title).frame(width: 48, height: 48) }
                    .disabled(!canPrevious || busy).accessibilityLabel("Previous track")
                    .accessibilityIdentifier(identifier + ".previous")
            }
            Button(action: play) { PlayerPlayPauseIcon(isPlaying: isPlaying, busy: busy) }
                .disabled(disabled || busy).accessibilityLabel(busy ? "Loading audio" : (isPlaying ? "Pause" : "Play"))
                .accessibilityIdentifier(identifier + ".play")
            if let next {
                Button(action: next) { Image(systemName: "forward.fill").font(.title).frame(width: 48, height: 48) }
                    .disabled(!canNext || busy).accessibilityLabel("Next track")
                    .accessibilityIdentifier(identifier + ".next")
            }
        }
        .buttonStyle(.plain).frame(maxWidth: .infinity)
    }
}

/// No library model or transport is owned here. Closing still stops the share session.
struct IncomingPlayerLayout<Playback: View, Details: View, Queue: View>: View {
    let context: String
    let title: String
    let artist: String?
    let album: String?
    var artwork: Data? = nil
    var accentHex: String? = nil
    var hasQueue = false
    let close: () -> Void
    @ViewBuilder let playback: () -> Playback
    @ViewBuilder let details: () -> Details
    @ViewBuilder let queue: () -> Queue
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var colorScheme
    private var tone: ArtworkPalette.BackdropTone {
        #if os(iOS)
        .dark
        #else
        .resolved(for: colorScheme)
        #endif
    }
    private var backdropPalette: ArtworkPalette {
        #if os(macOS)
        FullScreenNowPlaying.backdropPalette(palette, for: colorScheme)
        #else
        palette
        #endif
    }
    private var accent: Color {
        let candidate = palette.uiAccent(for: tone)
        #if os(macOS)
        guard colorScheme == .dark else { return candidate }
        return Contrast.ensureContrast(of: candidate,
            against: backdropPalette.backdropWorstCase(for: .dark), min: 4.5)
        #else
        return candidate
        #endif
    }
    @State private var cover: CGImage?
    @State private var palette = ArtworkPalette.neutral
    @State private var showsDetails = false
    @State private var showsQueue = false
    var body: some View {
        NavigationStack {
            ZStack {
                AdaptiveBackdrop(palette: backdropPalette, tone: tone)
                GeometryReader { viewport in
                    ScrollView {
                        let wide = viewport.size.width >= 800 && hasQueue && !typeSize.isAccessibilitySize
                        HStack(alignment: .top, spacing: 40) {
                            VStack(spacing: 22) {
                                coverView(width: wide ? 500 : viewport.size.width)
                                PlayerTrackHeading(title: title, artist: artist, album: album)
                                playback()
                                if hasQueue && !wide {
                                    DisclosureGroup(isExpanded: $showsQueue) {
                                        queue().padding(.top, 12)
                                    } label: { Label("Up Next", systemImage: "list.bullet") }
                                }
                                DisclosureGroup(isExpanded: $showsDetails) {
                                    details().padding(.top, 12)
                                } label: { Label("Sharing details", systemImage: "person.wave.2") }
                            }
                            .frame(maxWidth: 500)
                            if wide { VStack(alignment: .leading, spacing: 16) { Text("Up Next").font(.headline); queue() }.frame(width: 300) }
                        }
                        .padding(.horizontal, 28).padding(.top, 12).padding(.bottom, 36)
                        .frame(maxWidth: .infinity, minHeight: viewport.size.height, alignment: .center)
                    }.scrollBounceBehavior(.basedOnSize)
                }
            }
            .navigationTitle(context)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: close) { Image(systemName: "chevron.down").font(.title2.weight(.semibold)).frame(width: 44, height: 44) }
                        .accessibilityLabel("Close shared player").accessibilityHint("Stops shared playback")
                        .accessibilityIdentifier("incomingPlayer.close")
                }
            }
        }
        #if os(iOS)
        .preferredColorScheme(.dark)
        // The separate incoming UIKit host forwards the app's scheme explicitly.
        // Keep this player dark like FullPlayerView even when the app is light.
        .environment(\.colorScheme, .dark)
        #endif
        .tint(accent)
        .task(id: artwork) { updateArtwork() }
        .onChange(of: accentHex) { _, _ in updateArtwork() }
    }
    private func coverView(width: CGFloat) -> some View {
        let side = min(typeSize.isAccessibilitySize ? 180.0 : 272.0, max(100, width - 56))
        return ZStack {
            if let cover { Image(decorative: cover, scale: 1).resizable().scaledToFill() }
            else {
                LinearGradient(colors: [palette.accent.opacity(0.65), palette.primary], startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: hasQueue ? "music.note.list" : "music.note").font(.system(size: side * 0.3, weight: .light)).foregroundStyle(.white.opacity(0.8))
            }
        }
        .modifier(PlayerArtworkStyle(side: side, accent: accent))
        .accessibilityHidden(true).frame(maxWidth: .infinity)
    }
    private func updateArtwork() {
        cover = nil; palette = .neutral
        if let artwork, let source = CGImageSourceCreateWithData(artwork as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
           let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceThumbnailMaxPixelSize: 1024, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) {
            cover = image; palette = ArtworkColorExtractor.palette(from: image)
        } else if let hex = accentHex, hex.count == 7, hex.first == "#", let rgb = UInt32(hex.dropFirst(), radix: 16) {
            let accent = Color(red: Double(rgb >> 16) / 255, green: Double(rgb >> 8 & 255) / 255, blue: Double(rgb & 255) / 255)
            palette.accent = accent
        }
    }
}

struct IncomingReactionForm: View {
    @Binding var emoji: String
    @Binding var name: String
    @Binding var reply: String
    let busy: Bool
    let send: () -> Void
    @State private var composing = false
    var body: some View {
        if composing {
            VStack(alignment: .leading, spacing: 12) {
                Picker("Reaction", selection: $emoji) { ForEach(BatonShareKit.ShareLimits.reactions, id: \.self) { Text($0).tag($0) } }
                TextField("Your name (optional)", text: $name)
                TextField("Say something (optional)", text: $reply, axis: .vertical)
                Button("Send", action: send).disabled(busy)
            }.textFieldStyle(.roundedBorder)
        } else {
            Button { composing = true } label: { Label("Send a reaction", systemImage: "heart") }
        }
    }
}
