// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import OpenDirectory
import SwiftUI

/// What the lock screen may show, settled when it appears: preferences cannot
/// change while the Mac is locked, so the views never read them again.
final class NotchLockScreenModel: ObservableObject {
    struct Gates: Equatable {
        var music = false
        var timer = false
        var agents = false
        var downloads = false
        var countdown = false
        var timeLeft = false
    }

    @Published var gates = Gates()
    /// Kept for the whole time the Mac stays locked, across the display
    /// sleeping and waking, and cleared once it unlocks.
    @Published var playedWhileLocked = false
    @Published var padlockOpen = false
    @Published var islandRetracted = false
    @Published var artworkExpanded = false
    @Published var lyricsExpanded = false
    @Published var unlockingDissolve = false
    @Published var playerDismissed = false
    @Published var musicPersistenceExpired = false
    @Published var levelNotice: NotchNotice?
    @Published var faceUnlockStage: NotchFaceUnlockStage = .idle
    /// Invoked by `NotchLockScreenService` to present or dismiss the full-screen artwork panel.
    var onArtworkExpandChanged: ((Bool) -> Void)?

    /// Shows the music widget on the lock screen & screen saver while actively
    /// playing, or while paused within the iOS-style timed persistence window
    /// after active playback (unless explicitly dismissed with the hover `×`).
    func showsMusic(_ playback: NotchPlayback?) -> Bool {
        guard gates.music, !playerDismissed, !musicPersistenceExpired, let playback else { return false }
        return NotchLockScreenSupport.showsMusic(
            isPlaying: playback.isPlaying,
            lastActivePlaybackAt: NotchMusicService.shared.lastActivePlaybackAt,
            dismissed: playerDismissed
        )
    }

    func expandArtwork() {
        guard !artworkExpanded else { return }
        unlockingDissolve = false
        artworkExpanded = true
        onArtworkExpandChanged?(true)
    }

    func collapseArtwork() {
        guard artworkExpanded || lyricsExpanded else { return }
        unlockingDissolve = false
        lyricsExpanded = false
        artworkExpanded = false
        onArtworkExpandChanged?(false)
    }

    func resetPresentation(resetDismissal: Bool = false) {
        artworkExpanded = false
        lyricsExpanded = false
        unlockingDissolve = false
        levelNotice = nil
        faceUnlockStage = .idle
        if resetDismissal {
            playerDismissed = false
            musicPersistenceExpired = false
        }
    }
}

/// The island shape hanging from the top of the display, with an optional top bleed
/// extending into the hardware bezel to prevent any wallpaper seam.
struct NotchLockScreenIslandShape: Shape {
    var radius: CGFloat
    var bleed: CGFloat = NotchLockScreenLayout.islandTopBleed

    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let visibleHeight = max(0, rect.height - bleed)
        let shoulder = NotchLayout.shoulder(height: visibleHeight)
        let bottom = min(radius, visibleHeight / 2, (rect.width - shoulder * 2) / 2)
        let tangent: CGFloat = 0.55228475
        var path = Path()

        path.move(to: CGPoint(x: 0, y: 0))
        path.addLine(to: CGPoint(x: rect.width, y: 0))
        path.addLine(to: CGPoint(x: rect.width, y: bleed))
        path.addCurve(to: CGPoint(x: rect.width - shoulder, y: bleed + shoulder),
                      control1: CGPoint(x: rect.width - shoulder * tangent, y: bleed),
                      control2: CGPoint(x: rect.width - shoulder, y: bleed + shoulder * (1 - tangent)))
        path.addLine(to: CGPoint(x: rect.width - shoulder, y: rect.height - bottom))
        path.addCurve(to: CGPoint(x: rect.width - shoulder - bottom, y: rect.height),
                      control1: CGPoint(x: rect.width - shoulder, y: rect.height - bottom * (1 - tangent)),
                      control2: CGPoint(x: rect.width - shoulder - bottom * (1 - tangent), y: rect.height))
        path.addLine(to: CGPoint(x: shoulder + bottom, y: rect.height))
        path.addCurve(to: CGPoint(x: shoulder, y: rect.height - bottom),
                      control1: CGPoint(x: shoulder + bottom * (1 - tangent), y: rect.height),
                      control2: CGPoint(x: shoulder, y: rect.height - bottom * (1 - tangent)))
        path.addLine(to: CGPoint(x: shoulder, y: bleed + shoulder))
        path.addCurve(to: CGPoint(x: 0, y: bleed),
                      control1: CGPoint(x: shoulder, y: bleed + shoulder * (1 - tangent)),
                      control2: CGPoint(x: shoulder * tangent, y: bleed))
        path.addLine(to: CGPoint(x: 0, y: 0))
        path.closeSubpath()
        return path
    }
}

/// The island at rest with a padlock beside the camera, and the music's bars
/// on the other side while a song plays. The padlock closes as the Mac locks
/// and opens as it unlocks, before the island returns underneath.
struct NotchLockScreenIsland: View {
    @ObservedObject var model: NotchLockScreenModel
    let size: CGSize
    let cameraWidth: CGFloat
    var floating = false
    @ObservedObject private var music = NotchMusicService.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder var body: some View {
        if floating { floatingCapsule }
        else { attachedIsland }
    }

    private var floatingCapsule: some View {
        let playing = model.showsMusic(music.playback) && music.playback?.isPlaying == true
        return HStack(spacing: 12) {
            Image(systemName: model.padlockOpen ? "lock.open.fill" : "lock.fill")
                .font(.system(size: min(13, size.height * 0.42), weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.bounce, options: .speed(1.4), value: reduceMotion ? false : model.padlockOpen)
            if playing {
                NotchEqualizerBars(isPlaying: true, bars: 3, barWidth: 2,
                                   height: min(11, size.height * 0.38),
                                   tint: music.artworkTint?.color ?? .white)
                    .transition(.opacity.combined(with: .scale))
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 13)
        .frame(width: max(52, size.width), height: size.height)
        .background(.black, in: Capsule())
        .scaleEffect(model.islandRetracted ? 0.72 : 1)
        .opacity(model.islandRetracted ? 0 : 1)
        .animation(VorssaintMotion.spring(VorssaintMotion.openSpring, reduced: reduceMotion), value: model.islandRetracted)
        .animation(VorssaintMotion.spring(VorssaintMotion.microSpring, reduced: reduceMotion), value: model.padlockOpen)
        .accessibilityHidden(true)
    }

    private var attachedIsland: some View {
        let width = size.width
        let cameraHeight = size.height
        let visibleHeight = cameraHeight
        let bleed = NotchLockScreenLayout.islandTopBleed
        let radius = NotchLayout.surfaceRadius(height: cameraHeight)
        let shoulder = NotchLayout.shoulder(height: visibleHeight)
        let wing = max(0, (width - cameraWidth) / 2 - shoulder)
        let playing = model.showsMusic(music.playback) && music.playback?.isPlaying == true
        let activeWidth = model.islandRetracted ? cameraWidth : width

        return VStack(spacing: 0) {
            Color.clear.frame(height: bleed)

            HStack(spacing: 0) {
                Image(systemName: model.padlockOpen ? "lock.open.fill" : "lock.fill")
                    .font(.system(size: min(13, cameraHeight * 0.42), weight: .semibold))
                    .foregroundStyle(.white)
                    .contentTransition(.symbolEffect(.replace))
                    .symbolEffect(.bounce, options: .speed(1.4), value: reduceMotion ? false : model.padlockOpen)
                    .animation(VorssaintMotion.spring(VorssaintMotion.microSpring, reduced: reduceMotion), value: model.padlockOpen)
                    .frame(width: wing, height: cameraHeight)
                    .opacity(model.islandRetracted ? 0 : 1)
                    .scaleEffect(model.islandRetracted ? 0.7 : 1.0)
                    .animation(VorssaintMotion.spring(VorssaintMotion.openSpring, reduced: reduceMotion), value: model.islandRetracted)
                    .allowsHitTesting(false)

                Spacer(minLength: 0)

                NotchEqualizerBars(isPlaying: playing, bars: 4, barWidth: 2.5,
                                   height: min(12, cameraHeight * 0.38),
                                   tint: music.artworkTint?.color ?? .white)
                    .opacity(playing && !model.islandRetracted ? 1 : 0)
                    .scaleEffect(model.islandRetracted ? 0.7 : 1.0)
                    .animation(VorssaintMotion.spring(VorssaintMotion.openSpring, reduced: reduceMotion), value: model.islandRetracted)
                    .frame(width: wing, height: cameraHeight)
                    .allowsHitTesting(false)
            }
            .padding(.horizontal, shoulder)
            .frame(width: width, height: cameraHeight)
        }
        .frame(width: activeWidth, height: visibleHeight + bleed, alignment: .top)
        .background {
            NotchLockScreenIslandShape(radius: radius, bleed: bleed)
                .fill(.black)
        }
        .clipShape(NotchLockScreenIslandShape(radius: radius, bleed: bleed))
        .frame(width: width, height: visibleHeight + bleed, alignment: .top)
        .accessibilityHidden(true)
    }
}

/// The player's own Liquid Glass, clear so the wallpaper still reads through
/// it and bends at its edges, and smoked just enough for white type over any
/// photo: the glass the island itself takes when it is set to glass. Before
/// macOS 26 the frosted panel of the app's floating surfaces stands in, and
/// Reduce Transparency makes it solid.
private struct NotchLockScreenGlass: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                if reduceTransparency {
                    shape.fill(Color(white: 0.12))
                } else {
                    ZStack {
                        // Soft behind-window frosted blur so busy wallpaper highlights
                        // never cut through the track title, artist, or timeline text,
                        // topped with Liquid Glass edge refraction and neutral dark smoke.
                        NotchLockScreenMaterial(cornerRadius: cornerRadius)
                            .opacity(0.72)
                        glass(shape)
                        shape.fill(.black.opacity(contrast == .increased ? 0.5 : 0.24))
                    }
                }
            }
            .overlay {
                shape.strokeBorder(.white.opacity(contrast == .increased ? 0.45 : 0), lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
    }

    @ViewBuilder private func glass(_ shape: RoundedRectangle) -> some View {
#if compiler(>=6.2)
        if #available(macOS 26, *) {
            Color.clear
                .glassEffect(.clear, in: shape)
                .environment(\.appearsActive, true)
                .materialActiveAppearance(.active)
        } else {
            NotchLockScreenMaterial(cornerRadius: cornerRadius)
        }
#else
        NotchLockScreenMaterial(cornerRadius: cornerRadius)
#endif
    }
}

/// Luminous Apple-native shiny Liquid Glass container for the expanded lock
/// screen controls card and corner action capsule, combining native `.glassEffect`
/// edge refraction with a directional specular rim catchlight.
private struct NotchLockScreenShinyGlass: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                if reduceTransparency {
                    shape.fill(Color(white: 0.14))
                } else {
                    ZStack {
                        glass(shape)
                        shape.fill(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(0.065),
                                    Color.white.opacity(0.015),
                                    Color.black.opacity(contrast == .increased ? 0.42 : 0.14),
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    }
                }
            }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(contrast == .increased ? 0.55 : 0.34),
                            Color.white.opacity(contrast == .increased ? 0.25 : 0.10),
                            Color.white.opacity(contrast == .increased ? 0.40 : 0.22),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.85
                )
                .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.24), radius: 18, y: 8)
    }

    @ViewBuilder private func glass(_ shape: RoundedRectangle) -> some View {
#if compiler(>=6.2)
        if #available(macOS 26, *) {
            Color.clear
                .glassEffect(.clear, in: shape)
                .environment(\.appearsActive, true)
                .materialActiveAppearance(.active)
        } else {
            NotchLockScreenMaterial(cornerRadius: cornerRadius)
        }
#else
        NotchLockScreenMaterial(cornerRadius: cornerRadius)
#endif
    }
}

/// The frosted material has to round its own layer: SwiftUI clips what it
/// draws, not a material blurring what lies behind the window.
private struct NotchLockScreenMaterial: NSViewRepresentable {
    let cornerRadius: CGFloat

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.layer?.cornerRadius = cornerRadius
        view.layer?.cornerCurve = .continuous
        view.layer?.masksToBounds = true
    }
}

/// The song on the lock screen (seated at Vorssaint's lower position above the
/// login controls), styled as a sleek horizontal translucent Liquid Glass card
/// with clickable album art on the left, title/artist + live equalizer bars,
/// inline seekable timeline, and full Repeat + Like transport controls.
struct NotchLockScreenPlayer: View {
    @ObservedObject var model: NotchLockScreenModel
    let size: CGSize
    @ObservedObject private var music = NotchMusicService.shared
    @ObservedObject private var l10n = L10n.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var cardHovered = false
    private var text: RadialMenuFeatureStrings { FeatureStrings.radialMenu(l10n.language) }
    private var accent: Color { music.artworkTint?.color ?? .white }

    var body: some View {
        let shown = model.showsMusic(music.playback)
        ZStack(alignment: .bottom) {
            if shown, let playback = music.playback {
                card(playback)
                    .padding(.bottom, 22)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.94)))
            }
        }
        .frame(width: size.width, height: size.height, alignment: .bottom)
        .animation(VorssaintMotion.spring(VorssaintMotion.expandSpring, reduced: reduceMotion), value: shown)
        .onAppear { music.refreshTrackState(allowPrompt: false) }
    }

    private func card(_ playback: NotchPlayback) -> some View {
        VStack(spacing: 14) {
            HStack(spacing: 14) {
                Button {
                    model.expandArtwork()
                } label: {
                    NotchArtwork(image: music.artwork, size: 54)
                        .shadow(color: Color.black.opacity(0.35), radius: 10, y: 4)
                        .scaleEffect(playback.isPlaying || reduceMotion ? 1 : 0.94)
                        .animation(VorssaintMotion.spring(VorssaintMotion.expandSpring, reduced: reduceMotion), value: playback.isPlaying)
                }
                .buttonStyle(NotchButtonStyle(cornerRadius: 12, lifts: true, highlights: false))
                .accessibilityLabel(text.mediaNowPlaying)
                .accessibilityHint("Expand album artwork")

                VStack(alignment: .leading, spacing: 2) {
                    Text(playback.track.title ?? text.mediaNowPlaying)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let artist = playback.track.artist ?? playback.track.album {
                        Text(artist)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.70))
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                NotchEqualizerBars(
                    isPlaying: playback.isPlaying,
                    bars: 5,
                    barWidth: 2,
                    height: 14,
                    tint: .white.opacity(0.82)
                )
                .frame(width: 24, height: 18)
                .allowsHitTesting(false)
            }

            NotchLockScreenInlineTimeline(playback: playback, service: music, tint: accent)

            NotchLockScreenTransportRow(playback: playback, accent: accent, compact: true)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(width: NotchLockScreenLayout.paneWidth)
        .modifier(NotchLockScreenGlass(cornerRadius: 28))
        .overlay {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(.white.opacity(0.18), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .topTrailing) {
            Button {
                cardHovered = false
                withAnimation(VorssaintMotion.spring(VorssaintMotion.collapseSpring, reduced: reduceMotion)) {
                    model.playerDismissed = true
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 24, height: 24)
                    .modifier(NotchLockScreenGlass(cornerRadius: 12))
                    .overlay {
                        Circle()
                            .strokeBorder(.white.opacity(0.24), lineWidth: 0.65)
                            .allowsHitTesting(false)
                    }
                    .shadow(color: .black.opacity(0.28), radius: 6, y: 2)
                    .contentShape(Circle())
            }
            .buttonStyle(NotchButtonStyle(cornerRadius: 12, lifts: true, highlights: false))
            .offset(x: 7, y: -7)
            .opacity(cardHovered ? 1 : 0)
            .scaleEffect(cardHovered || reduceMotion ? 1 : 0.72)
            .allowsHitTesting(cardHovered)
            .animation(VorssaintMotion.spring(VorssaintMotion.hoverSpring, reduced: reduceMotion), value: cardHovered)
            .accessibilityLabel("Dismiss lock screen player")
        }
        .padding(10)
        .contentShape(Rectangle())
        .onHover { cardHovered = $0 }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Sleek Apple-native lock screen timeline (`1:21  [======------]  -2:16`):
/// slim 4.5pt rounded pill track that subtly thickens to 7pt on hover/drag.
private struct NotchLockScreenInlineTimeline: View {
    let playback: NotchPlayback
    @ObservedObject var service: NotchMusicService
    var tint: Color = .white
    @ObservedObject private var l10n = L10n.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scrubPosition: Double?
    @State private var scrubTrack: RadialNowPlayingSnapshot?
    @State private var scrubContext: NotchPlaybackContext?
    @State private var pendingSeek: UUID?
    @State private var trackHovered = false
    @State private var dragging = false

    var body: some View {
        if playback.duration > 0 {
            TimelineView(.animation(minimumInterval: 1, paused: !playback.isPlaying)) { context in
                let position = scrubPosition ?? playback.position(at: context.date)
                let fraction = min(1, max(0, position / playback.duration))
                HStack(spacing: 11) {
                    Text(NotchLockScreenSupport.timestamp(position))
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.68))
                        .frame(minWidth: 32, alignment: .leading)

                    GeometryReader { geo in
                        let barHeight: CGFloat = (dragging || trackHovered) && service.canSeek ? 7 : 4.5
                        ZStack(alignment: .leading) {
                            Capsule(style: .continuous)
                                .fill(.white.opacity(0.22))
                                .frame(height: barHeight)
                            Capsule(style: .continuous)
                                .fill(.white.opacity(dragging ? 0.98 : 0.88))
                                .frame(width: max(barHeight, geo.size.width * fraction), height: barHeight)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                        .contentShape(Rectangle())
                        .animation(VorssaintMotion.spring(VorssaintMotion.microSpring, reduced: reduceMotion), value: dragging || trackHovered)
                        .onHover { trackHovered = $0 }
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    guard service.canSeek, !service.commandPending, geo.size.width > 1 else { return }
                                    if !dragging {
                                        dragging = true
                                        pendingSeek = nil
                                        scrubTrack = playback.track
                                        scrubContext = playback.commandContext
                                    }
                                    let ratio = min(1, max(0, value.location.x / geo.size.width))
                                    scrubPosition = Double(ratio) * playback.duration
                                }
                                .onEnded { _ in
                                    guard dragging else { return }
                                    dragging = false
                                    if let scrubPosition, let scrubTrack {
                                        service.seek(to: scrubPosition, in: scrubTrack, context: scrubContext)
                                        pendingSeek = UUID()
                                    }
                                }
                        )
                    }
                    .frame(height: 16)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(FeatureStrings.notch(l10n.language).playbackPosition)
                    .accessibilityValue(NotchLockScreenSupport.timestamp(position))

                    Text("−" + NotchLockScreenSupport.timestamp(playback.duration - position))
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.68))
                        .frame(minWidth: 36, alignment: .trailing)
                }
            }
            .frame(height: 18)
            .onChange(of: playback.track) { clearScrub() }
            .onChange(of: playback.commandContext) { clearScrub() }
            .onChange(of: playback.sampledAt) {
                if pendingSeek != nil, let scrubPosition,
                   abs(playback.position(at: Date()) - scrubPosition) <= 2 { clearScrub() }
            }
            .task(id: pendingSeek) {
                guard pendingSeek != nil else { return }
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                clearScrub()
            }
        }
    }

    private func clearScrub() {
        dragging = false
        pendingSeek = nil
        scrubPosition = nil
        scrubTrack = nil
        scrubContext = nil
    }
}

/// Shared 5-control lock screen transport row: Repeat, Previous, Play/Pause, Next, Like.
private struct NotchLockScreenTransportRow: View {
    let playback: NotchPlayback
    let accent: Color
    var compact: Bool = true
    @ObservedObject private var music = NotchMusicService.shared
    @ObservedObject private var l10n = L10n.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var text: RadialMenuFeatureStrings { FeatureStrings.radialMenu(l10n.language) }

    var body: some View {
        HStack(spacing: 0) {
            repeatButton
                .frame(maxWidth: .infinity)
            if !music.lacksTrackSkipping(.previous) {
                transportButton("backward.fill", size: compact ? 20 : 22, title: text.mediaPrevious, command: .previous)
                    .frame(maxWidth: .infinity)
            }
            transportButton(playback.isPlaying ? "pause.fill" : "play.fill", size: compact ? 26 : 29,
                            title: text.mediaPlayPause, command: .toggle)
                .frame(maxWidth: .infinity)
            if !music.lacksTrackSkipping(.next) {
                transportButton("forward.fill", size: compact ? 20 : 22, title: text.mediaNext, command: .next)
                    .frame(maxWidth: .infinity)
            }
            likeButton
                .frame(maxWidth: .infinity)
        }
        .frame(height: compact ? 38 : 44)
    }

    private var repeatButton: some View {
        let mode = music.repeatMode
        let active = mode.isActive
        return Button {
            music.cycleRepeat(allowPrompt: false)
        } label: {
            VStack(spacing: 3) {
                Image(systemName: mode.symbol)
                    .font(.system(size: compact ? 17 : 19, weight: .medium))
                    .foregroundStyle(active ? accent : .white.opacity(music.supportsRepeat ? 0.86 : 0.28))
                    .contentTransition(.symbolEffect(.replace))
                Circle()
                    .fill(accent)
                    .frame(width: 4, height: 4)
                    .opacity(active ? 1 : 0)
                    .scaleEffect(active ? 1 : 0.2)
            }
            .animation(VorssaintMotion.spring(VorssaintMotion.microSpring, reduced: reduceMotion), value: mode)
            .frame(width: 44, height: 40)
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(NotchButtonStyle(cornerRadius: 12))
        .disabled(!music.supportsRepeat)
        .accessibilityLabel(mode == .one ? "Repeat One" : mode == .all ? "Repeat All" : "Repeat Off")
    }

    private var likeButton: some View {
        let liked = music.isLiked == true
        return Button {
            music.toggleLike(allowPrompt: false)
        } label: {
            Image(systemName: liked ? "heart.fill" : "heart")
                .font(.system(size: compact ? 17 : 19, weight: .medium))
                .foregroundStyle(liked ? Color(red: 1.0, green: 0.24, blue: 0.44) : .white.opacity(music.supportsLike ? 0.86 : 0.28))
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.bounce, value: reduceMotion ? false : liked)
                .animation(VorssaintMotion.spring(VorssaintMotion.microSpring, reduced: reduceMotion), value: liked)
                .frame(width: 44, height: 40)
                .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(NotchButtonStyle(cornerRadius: 12))
        .disabled(!music.supportsLike)
        .accessibilityLabel(liked ? "Unlike" : "Like")
    }

    private func transportButton(_ symbol: String, size: CGFloat, title: String, command: NotchMusicService.Command) -> some View {
        Button { music.send(command, context: playback.commandContext) } label: {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.white.opacity(0.96))
                .contentTransition(.symbolEffect(.replace))
                .animation(VorssaintMotion.spring(VorssaintMotion.microSpring, reduced: reduceMotion), value: symbol)
                .frame(width: 48, height: 42)
                .contentShape(RoundedRectangle(cornerRadius: 13))
        }
        .buttonStyle(NotchButtonStyle(cornerRadius: 13))
        .disabled(!music.canPerform(command))
        .accessibilityLabel(title)
    }
}

/// Full-screen lock screen artwork expansion matching the iPhone / Canopy
/// presentation:
/// - Soft matte deeply-blurred backdrop with macOS's real native LoginUIKit
///   lock screen clock untouched at its exact system position
/// - Hero album artwork centered (or smoothly glided left when lyrics open)
/// - Whisper-thin translucent glass controls card right beneath the artwork
/// - 120fps GPU Core Animation floating synced lyrics sliding in on the right
/// - Bottom-right translucent glass capsule `[ ✕ | quote.bubble ]`
struct NotchLockScreenArtExpandView: View {
    @ObservedObject var model: NotchLockScreenModel
    let size: CGSize
    @ObservedObject private var music = NotchMusicService.shared
    @ObservedObject private var lyricsStore = NotchLyricsStore.shared
    @ObservedObject private var l10n = L10n.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var presented = false
    @State private var artworkHovered = false

    private var text: RadialMenuFeatureStrings { FeatureStrings.radialMenu(l10n.language) }
    private var extrasText: NotchMusicExtrasStrings { FeatureStrings.notchMusicExtras(l10n.language) }
    private var accent: Color { music.artworkTint?.color ?? .white }
    private var lyricsShown: Bool { model.lyricsExpanded && presented }
    private var lyricsAvailable: Bool { AppFeature.notchLyrics.isAvailable }

    var body: some View {
        ZStack {
            matteBackdrop
                .opacity(presented ? 1 : 0)
                .onTapGesture { collapse() }

            // Real macOS LoginUIKit lock screen clock pinned at macOS's exact
            // native baseline coordinates so expanding never shifts or redesigns it.
            NotchNativeLockScreenClock(size: size)
                .frame(width: size.width, height: size.height)
                .allowsHitTesting(false)
                .opacity(presented ? 1 : 0)

            VStack(spacing: 0) {
                // Clear the native lock screen clock band cleanly on any resolution.
                Color.clear
                    .frame(height: size.height * 0.275)

                Spacer(minLength: 8)

                if let playback = music.playback, model.showsMusic(playback) {
                    let dismissScale: CGFloat = model.unlockingDissolve ? 0.94 : 0.86
                    let dismissOffsetY: CGFloat = model.unlockingDissolve ? -14 : 64
                    mainStage(playback)
                        .scaleEffect(presented || reduceMotion ? 1 : dismissScale)
                        .offset(y: presented || reduceMotion ? 0 : dismissOffsetY)
                        .opacity(presented ? 1 : 0)
                }

                Spacer(minLength: max(28, size.height * 0.06))
            }

            if music.playback != nil {
                bottomRightCapsule
                    .opacity(presented ? 1 : 0)
                    .scaleEffect(presented || reduceMotion ? 1 : 0.88)
            }
        }
        .frame(width: size.width, height: size.height)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .onAppear {
            music.refreshTrackState(allowPrompt: false)
            lyricsStore.prefetch(for: music.playback)
            if reduceMotion {
                presented = true
            } else {
                withAnimation(VorssaintMotion.expandSpring) {
                    presented = true
                }
            }
        }
        .onChange(of: model.artworkExpanded) { _, expanded in
            guard !expanded, presented else { return }
            if reduceMotion {
                presented = false
            } else if model.unlockingDissolve {
                withAnimation(.easeOut(duration: 0.30)) {
                    presented = false
                }
            } else {
                withAnimation(VorssaintMotion.collapseSpring) {
                    presented = false
                }
            }
        }
        .onChange(of: model.lyricsExpanded) { _, showLyrics in
            lyricsStore.update(playback: music.playback, visible: showLyrics)
        }
        .onChange(of: music.playback.map(NotchMusicIdentity.init)) { _, _ in
            if model.lyricsExpanded {
                lyricsStore.update(playback: music.playback, visible: true)
            } else {
                lyricsStore.prefetch(for: music.playback)
            }
            if !model.showsMusic(music.playback) {
                collapse()
            }
        }
        .onDisappear {
            if model.lyricsExpanded {
                lyricsStore.hide()
            }
        }
    }

    /// Calm, serene matte deeply-blurred backdrop (matching Screenshots 2 & 3).
    private var matteBackdrop: some View {
        ZStack {
            Color(white: 0.08)

            if let image = music.artwork {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .scaleEffect(1.36)
                    .saturation(1.06)
                    .blur(radius: 115)
                    .opacity(0.48)
                    .id(music.playback.map(NotchMusicIdentity.init))
                    .transition(.opacity.animation(VorssaintMotion.spring(VorssaintMotion.expandSpring, reduced: reduceMotion)))
            }

            Color.black.opacity(0.42)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .drawingGroup()
    }

    private func mainStage(_ playback: NotchPlayback) -> some View {
        let wide = size.width >= 940
        // Scale proportionally with display size (matches Canopy's commanding
        // ~42% height album art on both 14"/16" and 2048x1332 / 5K displays).
        let heroSide: CGFloat = lyricsShown
            ? max(260, min(size.height * 0.42, size.width * 0.285))
            : max(280, min(size.height * 0.425, size.width * 0.36))
        let controlsWidth: CGFloat = max(320, min(420, heroSide * 0.72))
        let lyricsWidth = max(340, min(820, size.width * 0.40))
        // Symmetrically center the lyrics viewport on the album artwork's exact
        // vertical midpoint (`heroSide / 2`), extending equally above and below
        // by `symOverflow` so the active line always sits dead-level with the
        // middle of the album art and an identical number of lines appear above
        // and below across every language and screen size.
        let symOverflow = min(40, size.height * 0.036)
        let lyricsHeight = heroSide + symOverflow * 2
        let columnGap: CGFloat = lyricsShown && wide ? max(64, min(210, size.width * 0.095)) : 0
        let fontSize = max(26, min(44, size.height * 0.032))
        let lineSpacing = max(24, min(42, size.height * 0.029))

        return HStack(alignment: .top, spacing: columnGap) {
            playerColumn(playback, artworkSide: heroSide, controlsWidth: controlsWidth)

            if lyricsShown {
                Color.clear
                    .frame(width: lyricsWidth, height: heroSide)
                    .overlay(alignment: .center) {
                        NotchLockScreenLyricsPane(
                            playback: playback,
                            accent: accent,
                            width: lyricsWidth,
                            height: lyricsHeight,
                            fontSize: fontSize,
                            lineSpacing: lineSpacing
                        )
                    }
                    .transition(
                        reduceMotion
                        ? .opacity
                        : .asymmetric(
                            insertion: .opacity
                                .combined(with: .offset(x: 64))
                                .combined(with: .scale(scale: 0.96, anchor: .leading)),
                            removal: .opacity
                                .combined(with: .offset(x: 44))
                                .combined(with: .scale(scale: 0.97, anchor: .leading))
                        )
                    )
            }
        }
        .padding(.horizontal, max(36, size.width * 0.04))
        .animation(VorssaintMotion.spring(VorssaintMotion.lyricsSlide, reduced: reduceMotion), value: lyricsShown)
    }

    private func playerColumn(_ playback: NotchPlayback, artworkSide: CGFloat, controlsWidth: CGFloat) -> some View {
        VStack(spacing: max(22, size.height * 0.028)) {
            Button {
                collapse()
            } label: {
                Group {
                    if let image = music.artwork {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Color.black.opacity(0.6).overlay {
                            Image(systemName: "music.note")
                                .font(.system(size: artworkSide * 0.24, weight: .light))
                                .foregroundStyle(.white.opacity(0.45))
                        }
                    }
                }
                .frame(width: artworkSide, height: artworkSide)
                .clipShape(RoundedRectangle(cornerRadius: max(14, artworkSide * 0.032), style: .continuous))
                .shadow(color: Color.black.opacity(0.46), radius: 36, y: 18)
                .scaleEffect(reduceMotion ? 1 : (playback.isPlaying ? (artworkHovered ? 1.015 : 1.0) : 0.94))
                .animation(VorssaintMotion.spring(VorssaintMotion.expandSpring, reduced: reduceMotion), value: playback.isPlaying)
                .animation(VorssaintMotion.spring(VorssaintMotion.hoverSpring, reduced: reduceMotion), value: artworkHovered)
            }
            .buttonStyle(.plain)
            .onHover { artworkHovered = $0 }
            .accessibilityLabel("Collapse album artwork")

            // Shiny Apple-native Liquid Glass controls box (matching Canopy's
            // luminous clear glass rim refraction + airy proportions).
            VStack(spacing: 14) {
                ZStack {
                    VStack(spacing: 3) {
                        Text(playback.track.title ?? text.mediaNowPlaying)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        if let artist = playback.track.artist ?? playback.track.album {
                            Text(artist)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.72))
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 34)

                    HStack {
                        Spacer()
                        NotchEqualizerBars(
                            isPlaying: playback.isPlaying,
                            bars: 6,
                            barWidth: 2,
                            height: 15,
                            tint: .white.opacity(0.76)
                        )
                        .frame(width: 28, height: 18)
                    }
                }

                NotchLockScreenInlineTimeline(playback: playback, service: music, tint: accent)

                NotchLockScreenTransportRow(playback: playback, accent: accent, compact: false)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 19)
            .frame(width: controlsWidth)
            .modifier(NotchLockScreenShinyGlass(cornerRadius: 30))
        }
    }

    /// Translucent Liquid Glass capsule `[ ✕ | quote.bubble ]` anchored at bottom-right.
    private var bottomRightCapsule: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                HStack(spacing: 6) {
                    Button {
                        collapse()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.88))
                            .frame(width: 36, height: 36)
                            .contentShape(Circle())
                    }
                    .buttonStyle(NotchButtonStyle(cornerRadius: 18))
                    .accessibilityLabel("Collapse")

                    if lyricsAvailable {
                        Button {
                            withAnimation(VorssaintMotion.spring(VorssaintMotion.lyricsSlide, reduced: reduceMotion)) {
                                model.lyricsExpanded.toggle()
                            }
                        } label: {
                            Image(systemName: model.lyricsExpanded ? "quote.bubble.fill" : "quote.bubble")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(model.lyricsExpanded ? .black : .white.opacity(0.90))
                                .contentTransition(.symbolEffect(.replace))
                                .frame(width: 36, height: 36)
                                .background {
                                    Circle()
                                        .fill(model.lyricsExpanded ? Color.white : Color.clear)
                                }
                                .animation(VorssaintMotion.spring(VorssaintMotion.microSpring, reduced: reduceMotion), value: model.lyricsExpanded)
                                .contentShape(Circle())
                        }
                        .buttonStyle(NotchButtonStyle(cornerRadius: 18, lifts: true, highlights: false))
                        .accessibilityLabel(extrasText.lyrics)
                        .accessibilityAddTraits(model.lyricsExpanded ? [.isSelected] : [])
                        .help(extrasText.lyrics)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 6)
                .modifier(NotchLockScreenShinyGlass(cornerRadius: 24))
            }
        }
        .padding(.trailing, 32)
        .padding(.bottom, 28)
    }

    private func collapse() {
        if reduceMotion {
            presented = false
            model.collapseArtwork()
        } else {
            withAnimation(VorssaintMotion.collapseSpring) {
                model.lyricsExpanded = false
                presented = false
            }
            model.collapseArtwork()
        }
    }
}

/// Hosts macOS's real native LoginUIKit lock screen clock (`LUI2DateViewController`
/// + `LUI2BigTimeViewController`) at macOS's exact system baseline constraints,
/// preserving the user's configured font, weight, Liquid Glass material, and
/// exact position so expanding album artwork never alters or redesigns the clock.
private struct NotchNativeLockScreenClock: NSViewRepresentable {
    let size: CGSize

    func makeNSView(context: Context) -> NotchNativeLockScreenClockNSView {
        NotchNativeLockScreenClockNSView(screenHeight: size.height)
    }

    func updateNSView(_ view: NotchNativeLockScreenClockNSView, context: Context) {
        view.updateLayout(screenHeight: size.height)
    }
}

private final class NotchNativeLockScreenClockNSView: NSView {
    private static let loginUIKitLoaded: Bool = {
        dlopen("/System/Library/PrivateFrameworks/LoginUIKit.framework/Versions/A/LoginUIKit", RTLD_LAZY) != nil
    }()

    private var dateVC: NSViewController?
    private var bigTimeVC: NSViewController?
    private var dateTopConstraint: NSLayoutConstraint?
    private var timeGapConstraint: NSLayoutConstraint?
    private var updateTimer: Timer?
    private var currentScreenHeight: CGFloat

    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init(screenHeight: CGFloat) {
        currentScreenHeight = screenHeight
        super.init(frame: .zero)
        wantsLayer = true
        installNativeClock(screenHeight: screenHeight)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        updateTimer?.invalidate()
    }

    private func installNativeClock(screenHeight: CGFloat) {
        guard Self.loginUIKitLoaded,
              let dateCls = NSClassFromString("LUI2DateViewController") as? NSViewController.Type,
              let bigCls = NSClassFromString("LUI2BigTimeViewController") as? NSViewController.Type else {
            return
        }

        let dateController = dateCls.init()
        let timeController = bigCls.init()
        let dateView = dateController.view
        let timeView = timeController.view
        dateView.translatesAutoresizingMaskIntoConstraints = false
        timeView.translatesAutoresizingMaskIntoConstraints = false

        // Patch the controllers' internal `_clockSettings` dictionary with the
        // user's exact saved macOS Lock Screen clock settings (e.g. `rounded`
        // at weight `860`) and let LoginUIKit's own `_updateGlassTextViewFont`
        // rebuild the Liquid Glass digits pixel-for-pixel identically to macOS.
        if let userClockSettings = Self.loadUserClockSettings() {
            let fontID = userClockSettings.value(forKey: "bigClockFontIdentifier") as? String
            let weight = (userClockSettings.value(forKey: "bigClockFontWeight") as? NSNumber)?.doubleValue
            let shows24 = (userClockSettings.value(forKey: "shows24HourTime") as? NSNumber)?.boolValue
            let numbering = userClockSettings.value(forKey: "numberingSystem") as? String

            for controller in [timeController, dateController] {
                if let cs = controller.value(forKey: "clockSettings") as? NSObject,
                   let dict = cs.value(forKey: "_clockSettings") as? NSMutableDictionary {
                    if let fontID { dict["FontIdentifier"] = fontID }
                    if let weight { dict["FontWeight"] = weight }
                    if let shows24 { dict["shows24HourTime"] = shows24 }
                    if let numbering { dict["NumberingSystem"] = numbering }
                }
            }
            let updateFontSel = NSSelectorFromString("_updateGlassTextViewFont")
            if timeController.responds(to: updateFontSel) {
                _ = timeController.perform(updateFontSel)
            }
        }

        addSubview(dateView)
        addSubview(timeView)

        let dateBaselineTarget = (dateController.value(forKey: "dateTextField") as? NSView) ?? dateView
        let timeBaselineTarget = (timeController.value(forKey: "glassTextView") as? NSView)
            ?? (timeController.value(forKey: "timeTextField") as? NSView)
            ?? timeView

        // Exact native LUI2UIController baseline constraints (0.090 * H and +0.1204 * H).
        let dateTop = dateView.firstBaselineAnchor.constraint(equalTo: topAnchor, constant: screenHeight * 0.090)
        let timeGap = timeBaselineTarget.firstBaselineAnchor.constraint(
            equalTo: dateBaselineTarget.firstBaselineAnchor,
            constant: screenHeight * 0.1204
        )
        NSLayoutConstraint.activate([
            dateView.centerXAnchor.constraint(equalTo: centerXAnchor),
            dateTop,
            timeView.centerXAnchor.constraint(equalTo: centerXAnchor),
            timeGap,
        ])

        self.dateVC = dateController
        self.bigTimeVC = timeController
        self.dateTopConstraint = dateTop
        self.timeGapConstraint = timeGap

        refreshClock()
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            self?.refreshClock()
        }
        timer.tolerance = 3
        RunLoop.main.add(timer, forMode: .common)
        updateTimer = timer
    }

    func updateLayout(screenHeight: CGFloat) {
        guard abs(screenHeight - currentScreenHeight) > 0.5 else { return }
        currentScreenHeight = screenHeight
        dateTopConstraint?.constant = screenHeight * 0.090
        timeGapConstraint?.constant = screenHeight * 0.1204
    }

    private func refreshClock() {
        let updateTimeSel = NSSelectorFromString("_updateTime")
        if let bigTimeVC, bigTimeVC.responds(to: updateTimeSel) {
            _ = bigTimeVC.perform(updateTimeSel)
        }
        let timerFiredSel = NSSelectorFromString("_timerFired")
        if let dateVC, dateVC.responds(to: timerFiredSel) {
            _ = dateVC.perform(timerFiredSel)
        }
    }

    private static let cachedUserGUID: String? = {
        guard let node = try? ODNode(session: .default(), type: ODNodeType(kODNodeTypeLocalNodes)),
              let record = try? node.record(
                withRecordType: kODRecordTypeUsers,
                name: NSUserName(),
                attributes: [kODAttributeTypeGUID]
              ),
              let guid = (try? record.values(forAttribute: kODAttributeTypeGUID))?.first as? String else {
            return nil
        }
        return guid
    }()

    private static func loadUserClockSettings() -> NSObject? {
        guard let cls = NSClassFromString("LUIClockSettings") as? NSObject.Type else { return nil }
        if let guid = cachedUserGUID {
            let initSel = NSSelectorFromString("initWithUserGUID:")
            let allocSel = NSSelectorFromString("alloc")
            if let allocated = cls.perform(allocSel)?.takeUnretainedValue(),
               allocated.responds(to: initSel),
               let settings = allocated.perform(initSel, with: guid)?.takeRetainedValue() as? NSObject {
                return settings
            }
        }
        return cls.init()
    }
}

/// Volume, brightness, and keyboard-backlight HUD presented inside the lock
/// screen's level-400 overlay Space as one unified, continuous notch silhouette
/// matching the padlock island's exact width (no stepped double-notch corners).
struct NotchLockScreenLevelHUD: View {
    @ObservedObject var model: NotchLockScreenModel
    let geometry: NotchGeometry
    let floating: Bool
    let restingSize: CGSize
    let width: CGFloat
    let cameraWidth: CGFloat
    let bleed: CGFloat
    @ObservedObject private var music = NotchMusicService.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let notice = model.levelNotice
        let visible = notice != nil
        return ZStack(alignment: .top) {
            if !floating {
                let cameraHeight = geometry.bareCutout.height
                let expandedHeight = geometry.underNotchLevelSize.height
                let activeHeight = visible ? expandedHeight : cameraHeight
                let radius = NotchLayout.surfaceRadius(height: activeHeight)
                let activeShoulder = NotchLayout.shoulder(height: activeHeight)
                let expandedShoulder = NotchLayout.shoulder(height: expandedHeight)
                let bodyWidth = max(cameraWidth, width - expandedShoulder * 2)
                let activeWidth = bodyWidth + activeShoulder * 2
                let wing = max(0, (bodyWidth - cameraWidth) / 2)
                let playing = model.showsMusic(music.playback) && music.playback?.isPlaying == true
                let rowHeight = max(0, expandedHeight - cameraHeight)

                VStack(spacing: 0) {
                    Color.clear.frame(height: bleed)

                    // Mirror the padlock + equalizer wings at their exact
                    // coordinates so the island expands as one unified shape.
                    HStack(spacing: 0) {
                        Image(systemName: model.padlockOpen ? "lock.open.fill" : "lock.fill")
                            .font(.system(size: min(13, cameraHeight * 0.42), weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: wing, height: cameraHeight)
                        Spacer(minLength: 0)
                        NotchEqualizerBars(isPlaying: playing, bars: 4, barWidth: 2.5,
                                           height: min(12, cameraHeight * 0.38),
                                           tint: music.artworkTint?.color ?? .white)
                            .opacity(playing ? 1 : 0)
                            .frame(width: wing, height: cameraHeight)
                    }
                    .frame(width: bodyWidth, height: cameraHeight)

                    if let notice {
                        HStack(spacing: 10) {
                            Image(systemName: notice.symbol)
                                .font(.system(size: 16, weight: .medium))
                                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                                .frame(width: 20)
                            NotchMeter(value: notice.level ?? 0, height: 5, tint: .white.opacity(0.92))
                                .frame(maxWidth: .infinity)
                            Text(notice.detail)
                                .font(.system(size: 13, weight: .medium))
                                .monospacedDigit()
                                .lineLimit(1)
                                .contentTransition(reduceMotion ? .identity : .numericText())
                                .frame(width: 38, alignment: .trailing)
                        }
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 16)
                        .frame(width: bodyWidth, height: rowHeight)
                        .opacity(visible ? 1 : 0)
                        .animation(reduceMotion ? nil : .smooth(duration: 0.16), value: notice.level)
                    }
                }
                .frame(width: activeWidth, height: activeHeight + bleed, alignment: .top)
                .background {
                    NotchLockScreenIslandShape(radius: radius, bleed: bleed)
                        .fill(.black)
                }
                .clipShape(NotchLockScreenIslandShape(radius: radius, bleed: bleed))
                .frame(width: width, height: expandedHeight + bleed, alignment: .top)
                .animation(VorssaintMotion.spring(visible ? VorssaintMotion.openSpring : VorssaintMotion.closeSpring, reduced: reduceMotion), value: visible)
            } else {
                let targetSize = geometry.notice
                let pillWidth = max(56, restingSize.width)
                let pillHeight = max(28, restingSize.height)
                let activeWidth = visible ? targetSize.width : pillWidth
                let activeHeight = visible ? targetSize.height : pillHeight
                ZStack {
                    if let notice {
                        NotchCapsuleNoticeView(notice: notice, geometry: geometry, size: targetSize)
                            .frame(width: targetSize.width, height: targetSize.height)
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.88)))
                    } else {
                        Image(systemName: model.padlockOpen ? "lock.open.fill" : "lock.fill")
                            .font(.system(size: min(13, pillHeight * 0.42), weight: .semibold))
                            .foregroundStyle(.white)
                            .transition(.opacity)
                    }
                }
                .frame(width: activeWidth, height: activeHeight)
                .background(.black, in: Capsule())
                .clipShape(Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(.white.opacity(visible ? 0.14 : 0.08), lineWidth: 0.75)
                }
                .shadow(color: .black.opacity(visible ? 0.42 : 0.24), radius: visible ? 16 : 8, y: visible ? 8 : 3)
                .frame(width: targetSize.width, height: max(targetSize.height, pillHeight), alignment: .top)
                .animation(VorssaintMotion.spring(visible ? VorssaintMotion.openSpring : VorssaintMotion.closeSpring, reduced: reduceMotion), value: visible)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(VorssaintMotion.spring(visible ? VorssaintMotion.openSpring : VorssaintMotion.closeSpring, reduced: reduceMotion), value: visible)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Borderless Apple Music full-screen synced lyrics column backed by 120fps GPU
/// Core Animation `NotchLyricsLayerView` (pure floating typography, zero card box).
private struct NotchLockScreenLyricsPane: View {
    let playback: NotchPlayback
    let accent: Color
    let width: CGFloat
    let height: CGFloat
    let fontSize: CGFloat
    let lineSpacing: CGFloat
    @ObservedObject private var store = NotchLyricsStore.shared
    @ObservedObject private var music = NotchMusicService.shared
    @ObservedObject private var l10n = L10n.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var text: NotchMusicExtrasStrings { FeatureStrings.notchMusicExtras(l10n.language) }

    var body: some View {
        Group {
            if let lyrics = store.lyrics {
                if lyrics.instrumental {
                    statusPlaceholder(symbol: "music.note", message: text.instrumental)
                } else if !lyrics.lines.isEmpty, playback.hasPosition {
                    syncedLyrics(lyrics)
                } else {
                    plainLyrics(lyrics.plain.isEmpty ? lyrics.lines.map(\.text).joined(separator: "\n") : lyrics.plain)
                }
            } else if store.state == .loading {
                skeletonView
            } else {
                statusPlaceholder(symbol: "quote.bubble", message: text.unavailable)
            }
        }
        .frame(width: width, height: height, alignment: .center)
        .onAppear { store.update(playback: playback, visible: true) }
    }

    private func syncedLyrics(_ lyrics: NotchLyrics) -> some View {
        TimelineView(.explicit(lyrics.changeDates(for: playback, offset: store.offset, from: .now))) { context in
            let active = lyrics.activeIndex(at: playback.position(at: context.date), offset: store.offset)
            NotchLyricsLayerView(
                lines: lyrics.lines,
                activeIndex: active,
                fontSize: fontSize,
                lineSpacing: lineSpacing,
                horizontalInset: 14,
                activeAnchorRatio: 0.50,
                canSeek: music.canSeek,
                reduceMotion: reduceMotion,
                onSeek: { time in
                    guard music.canSeek else { return }
                    music.seek(to: max(0, time + store.offset),
                               in: playback.track, context: playback.commandContext)
                }
            )
            .frame(width: width, height: height)
        }
    }

    private func plainLyrics(_ content: String) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            Text(content)
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(.white.opacity(0.84))
                .lineSpacing(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, height * 0.14)
                .padding(.horizontal, 8)
        }
        .mask(edgeFadeMask)
    }

    private var skeletonView: some View {
        VStack(alignment: .leading, spacing: 24) {
            ForEach([0.78, 0.62, 0.88, 0.54, 0.72, 0.46], id: \.self) { ratio in
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.white.opacity(0.12))
                    .frame(width: width * ratio * 0.85, height: 24)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
    }

    private func statusPlaceholder(symbol: String, message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.white.opacity(0.48))
            Text(message)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.white.opacity(0.58))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var edgeFadeMask: some View {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0),
                .init(color: .black, location: 0.16),
                .init(color: .black, location: 0.84),
                .init(color: .clear, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

private extension View {
    /// The player's pane, as wide as the timeline needs and no wider.
    func pane() -> some View {
        foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 26)
            .padding(.vertical, 20)
            .frame(width: NotchLockScreenLayout.paneWidth)
            .modifier(NotchLockScreenGlass(cornerRadius: 34))
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The activities as one line under the clock, where a phone keeps the
/// widgets of its lock screen: a mark and a reading each, with no card. A
/// line too long for the display gives up its last activities first.
struct NotchLockScreenActivities: View {
    @ObservedObject var model: NotchLockScreenModel
    let size: CGSize
    @ObservedObject private var timer = NotchTimerService.shared
    @ObservedObject private var usage = AgentUsageService.shared
    @ObservedObject private var downloads = NotchDownloadService.shared
    @ObservedObject private var calendar = NotchCalendarService.shared
    @ObservedObject private var l10n = L10n.shared
    @AppStorage(DefaultsKey.notchAgentsReadout) private var readout = NotchAgentReadout.elapsed.rawValue
    @AppStorage(DefaultsKey.notchAgentsLimitDisplay) private var display = NotchAgentLimitDisplay.remaining.rawValue
    @AppStorage(DefaultsKey.notchAgentsLimitFocus) private var focus = NotchAgentLimitFocus.mostUsed.rawValue
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let items = available(at: context.date)
            ViewThatFits(in: .horizontal) {
                line(items, at: context.date)
                line(Array(items.prefix(3)), at: context.date)
                line(Array(items.prefix(2)), at: context.date)
                line(Array(items.prefix(1)), at: context.date)
            }
            .frame(width: size.width, height: size.height)
            .animation(VorssaintMotion.spring(VorssaintMotion.switchSpring, reduced: reduceMotion), value: items)
        }
        .allowsHitTesting(false)
    }

    private func available(at date: Date) -> [NotchLockScreenActivity] {
        let gates = model.gates
        return NotchLockScreenSupport.activities(
            timer: gates.timer && timer.session.hasSession,
            calendar: calendar.countdown.map {
                ($0.ongoing ? gates.timeLeft : gates.countdown || calendar.isChosen($0.event)) && $0.isShown(at: date)
            } == true,
            agents: gates.agents && !usage.snapshot.live.isEmpty,
            downloads: gates.downloads && downloads.items.contains { $0.active && !$0.completed })
    }

    private func line(_ items: [NotchLockScreenActivity], at date: Date) -> some View {
        HStack(spacing: 26) {
            ForEach(items) { item in
                entry(item, at: date)
                    .transition(.opacity)
            }
        }
        .font(.system(size: 15, weight: .semibold))
        .monospacedDigit()
        .foregroundStyle(.white.opacity(0.92))
        .lineLimit(1)
        .fixedSize()
        .legibleOnWallpaper()
    }

    @ViewBuilder private func entry(_ item: NotchLockScreenActivity, at date: Date) -> some View {
        switch item {
        case .timer:
            let session = timer.session
            let now = timer.now
            let finished = NotchLockScreenSupport.timerFinished(session, at: now)
            let text = FeatureStrings.notchActivities(l10n.language)
            let clock = finished ? text.finished : NotchTimerSupport.clockText(for: session, at: now)
            HStack(spacing: 7) {
                Image(systemName: finished ? "checkmark.circle.fill" : session.isPaused ? "pause.circle.fill"
                      : session.countsUp ? "stopwatch.fill" : "timer")
                    .foregroundStyle(.orange)
                Text(session.mode == .pomodoro && !finished ? text.phase(session.phase) + " " + clock : clock)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(text.phase(session.phase))
            .accessibilityValue(clock)
        case .calendar:
            if let countdown = calendar.countdown {
                let text = FeatureStrings.notchCalendar(l10n.language)
                HStack(spacing: 7) {
                    Image(systemName: "calendar").foregroundStyle(countdown.event.color.color)
                    Text(NotchCalendarStrip.displayTitle(countdown.event, untitled: text.untitled))
                        .frame(maxWidth: 240, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(NotchCalendarSupport.countdownText(until: countdown.target, now: date))
                        .foregroundStyle(.white.opacity(0.7))
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(countdown.ongoing ? text.ongoing : text.next)
            }
        case .agents:
            let working = AgentProvider.allCases.filter { provider in usage.snapshot.live.contains { $0.provider == provider } }
            let reading = NotchAgentSupport.stripReading(usage.snapshot, readout: NotchAgentReadout(rawValue: readout) ?? .elapsed,
                                                         display: NotchAgentLimitDisplay(rawValue: display) ?? .remaining,
                                                         focus: NotchAgentLimitFocus(rawValue: focus) ?? .mostUsed, now: date)
            // The agents and their reading only: a project's name stays off
            // a screen anyone can walk up to.
            HStack(spacing: 7) {
                HStack(spacing: 1) {
                    ForEach(working) { NotchAgentGlyph(provider: $0, size: 13) }
                }
                Text(working.map(\.displayName).joined(separator: " · ") + " " + reading)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(working.map(\.displayName).joined(separator: ", ") + ", "
                                + FeatureStrings.notchLockScreen(l10n.language).working)
            .accessibilityValue(reading)
        case .downloads:
            // Progress without the file's name, which stays off the lock screen.
            let fraction = downloads.items.first(where: { $0.active && !$0.completed })?.fraction
            HStack(spacing: 7) {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(.blue)
                if let fraction {
                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                } else {
                    Text(FeatureStrings.notchFiles(l10n.language).inProgress)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }
}

private extension View {
    /// White type over any wallpaper, the way the lock screen's own clock
    /// stays readable over a bright photo.
    func legibleOnWallpaper() -> some View {
        shadow(color: .black.opacity(0.3), radius: 8, y: 1)
    }
}
