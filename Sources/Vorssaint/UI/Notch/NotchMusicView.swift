// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import SwiftUI

struct NotchMusicView: View {
    let size: CGSize
    /// Room lyrics or the queue may add below the player.
    let extrasHeight: CGFloat
    @ObservedObject private var service = NotchMusicService.shared
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var features = FeatureRuntime.shared
    @AppStorage(DefaultsKey.notchLyricsEnabled) private var lyricsEnabled = true
    @AppStorage(DefaultsKey.notchQueueEnabled) private var queueEnabled = true
    @State private var extra: MusicExtra?
    private enum MusicExtra { case lyrics, queue }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.notchSettingsPreview) private var preview
    private var text: RadialMenuFeatureStrings { FeatureStrings.radialMenu(l10n.language) }
    /// The cover's own colour, used for its halo and for the moving parts that
    /// belong to this track. Neutral covers keep the panel white.
    private var accent: Color { service.artworkTint?.color ?? .white }
    private var halo: Color { service.artworkTint?.color ?? .clear }
    private var showsLyrics: Bool { lyricsEnabled && AppFeature.notchLyrics.isAvailable }
    private var showsQueue: Bool { queueEnabled && AppFeature.notchQueue.isAvailable }
    private var hasControlsRow: Bool { AppFeature.mixer.isAvailable || showsLyrics || showsQueue }
    private var openExtra: MusicExtra? {
        guard service.playback != nil else { return nil }
        switch extra {
        case .lyrics: return showsLyrics ? .lyrics : nil
        case .queue: return showsQueue ? .queue : nil
        case nil: return nil
        }
    }

    var body: some View {
        let controlsRow = hasControlsRow ? NotchLayout.musicControlsRowHeight + NotchLayout.rowSpacing : 0
        let extraHeight = openExtra == nil ? 0 : min(extrasHeight, max(0, size.height - controlsRow))
        let showsSourcePager = service.playback != nil && service.sources.count > 1
        let sourcePagerHeight: CGFloat = showsSourcePager ? NotchLayout.musicSourcePagerExtent : 0
        // The player yields to lyrics or the queue only where the island is
        // too short to hold both.
        let showsPlayer = openExtra == nil || size.height - controlsRow - extraHeight - NotchLayout.rowSpacing
            >= NotchLayout.musicMinimumPlayerHeight + sourcePagerHeight
        let playerHeight = max(0, size.height - controlsRow - (openExtra == nil ? 0 : extraHeight + NotchLayout.rowSpacing))
        // Tabs have their own reserved row; they must never take the space
        // needed by the elapsed/remaining timeline beneath the track title.
        let visiblePlayerHeight = max(0, playerHeight - sourcePagerHeight)
        VStack(spacing: NotchLayout.rowSpacing) {
            if showsPlayer {
                if showsSourcePager {
                    NotchMediaSourcePager(compact: false).frame(height: NotchLayout.musicSourcePagerHeight)
                }
                if let playback = service.playback {
                    player(playback, height: visiblePlayerHeight)
                } else if !service.awaitingPlayback {
                    idle(height: visiblePlayerHeight)
                } else {
                    Color.clear.frame(height: visiblePlayerHeight)
                }
            }
            if let openExtra, let playback = service.playback {
                Group {
                    switch openExtra {
                    case .lyrics: NotchLyricsView(playback: playback, height: extraHeight)
                    case .queue: NotchQueueView(playback: playback, height: extraHeight)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .top)
                .frame(height: extraHeight, alignment: .top)
                .clipped()
            }
            if hasControlsRow {
                HStack(spacing: 8) {
                    if AppFeature.mixer.isAvailable { NotchAudioControls(style: .inline) }
                    Spacer(minLength: 0)
                    if showsLyrics {
                        extraButton(.lyrics, title: FeatureStrings.notchMusicExtras(l10n.language).lyrics, symbol: "quote.bubble")
                    }
                    if showsQueue {
                        extraButton(.queue, title: FeatureStrings.notchMusicExtras(l10n.language).queue, symbol: "list.bullet")
                    }
                }
                .frame(height: NotchLayout.musicControlsRowHeight)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            // A preview in Settings leaves the island's size and extras alone.
            guard !preview else { return }
            syncExtras()
            service.refreshAutomation()
            service.refreshTrackState(allowPrompt: true)
        }
        .onChange(of: extra) { syncExtras() }
        .onChange(of: service.playback.map(NotchMusicIdentity.init)) { syncExtras() }
        .onChange(of: features.revision) { syncExtras() }
        .onChange(of: lyricsEnabled) { syncExtras() }
        .onChange(of: queueEnabled) { syncExtras() }
        .onDisappear {
            guard !preview else { return }
            NotchService.shared.setMusicDetailsVisible(false)
            NotchService.shared.setPageLayer(.music, close: nil)
            NotchLyricsService.shared.hide()
            service.setQueueVisible(false)
            service.endSourceBrowsing()
        }
    }

    private func syncExtras() {
        guard !preview else { return }
        NotchService.shared.setMusicDetailsVisible(openExtra != nil)
        // Escape closes lyrics or the queue before the island.
        NotchService.shared.setPageLayer(.music, close: openExtra == nil ? nil : { extra = nil })
        NotchLyricsService.shared.update(playback: service.playback, visible: extra == .lyrics)
        service.setQueueVisible(extra == .queue)
    }

    private func idle(height: CGFloat) -> some View {
        HStack(spacing: 20) {
            Image(systemName: "music.note")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.white.opacity(0.75))
                .frame(width: 76, height: 76)
                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            VStack(alignment: .leading, spacing: 6) {
                Text(text.mediaNothingPlaying).font(.system(size: 17, weight: .semibold))
                Text(FeatureStrings.notch(l10n.language).musicHint)
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: height)
        .accessibilityElement(children: .contain)
    }

    private func extraButton(_ target: MusicExtra, title: String, symbol: String) -> some View {
        Button { extra = extra == target ? nil : target } label: {
            Label(title, systemImage: symbol)
                .font(.caption.weight(.medium)).padding(.horizontal, 10).padding(.vertical, 7)
                .background(.white.opacity(extra == target ? 0.14 : 0.05), in: Capsule())
        }
        .buttonStyle(NotchButtonStyle(cornerRadius: 16))
        .accessibilityAddTraits(extra == target ? [.isSelected] : [])
    }

    /// Short players can drop their artist line. The timeline stays visible;
    /// the containing page scrolls if the display cannot hold the full player.
    private func player(_ playback: NotchPlayback, height: CGFloat) -> some View {
        let roomy = height >= 140
        return HStack(spacing: roomy ? 20 : 16) {
            Button { RadialNowPlayingApplication.open(playback.track) } label: {
                NotchArtwork(image: service.artwork, size: height)
                    .scaleEffect(playback.isPlaying || reduceMotion ? 1 : 0.94)
                    .shadow(color: halo.opacity(0.42), radius: 20, y: 7)
                    .shadow(color: halo.opacity(0.2), radius: 42, y: 14)
                    .animation(VorssaintMotion.spring(VorssaintMotion.expandSpring, reduced: reduceMotion), value: playback.isPlaying)
                    .animation(VorssaintMotion.spring(VorssaintMotion.openSpring, reduced: reduceMotion), value: halo)
            }
            .buttonStyle(NotchButtonStyle(cornerRadius: 24))
            .help(text.mediaNowPlaying)
            .accessibilityLabel(text.mediaNowPlaying)
            ViewThatFits(in: .vertical) {
                if roomy { details(playback, titleLines: 2, artist: true, roomy: roomy) }
                details(playback, titleLines: 1, artist: true, roomy: roomy)
                details(playback, titleLines: 1, artist: false, roomy: roomy)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(height: height)
        .modifier(NotchMusicSwipeFeedback())
    }

    private func details(_ playback: NotchPlayback, titleLines: Int, artist: Bool, roomy: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(playback.track.title ?? text.mediaNowPlaying)
                        .font(.system(size: roomy ? 20 : 16, weight: .semibold))
                        .lineLimit(titleLines).help(playback.track.title ?? text.mediaNowPlaying)
                    Spacer(minLength: 0)
                    if playback.isPlaying {
                        NotchLiveEqualizerBars(bars: 3, barWidth: 2.5, height: 12, tint: accent)
                            .transition(.opacity)
                    }
                }
                if artist {
                    Text(service.commandFailed ? FeatureStrings.notchMusicExtras(l10n.language).playbackFailed
                         : playback.track.artist ?? playback.track.album ?? text.mediaNowPlaying)
                        .font(.system(size: roomy ? 13 : 12))
                        .foregroundStyle(service.commandFailed ? .orange : .secondary)
                        .lineLimit(1)
                }
            }
            NotchMusicTimeline(playback: playback, service: service, tint: accent)
            NotchMusicTransport(playback: playback, compact: !roomy).frame(maxWidth: .infinity)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

}

/// A compact, horizontally scrollable session switcher. It uses the same
/// session-only choice as macOS Now Playing, so swiping through media never
/// changes a saved preference.
private struct NotchMediaSourcePager: View {
    var compact: Bool
    @ObservedObject private var service = NotchMusicService.shared
    @ObservedObject private var l10n = L10n.shared
    @State private var focusedPID: Int32?

    private var sources: [NotchPlaybackSource] { service.orderedSources }
    private var label: String { FeatureStrings.notchMusicExtras(l10n.language).playbackSource }
    private var height: CGFloat { compact ? 24 : 32 }

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: compact ? 6 : 8) {
                ForEach(sources, id: \.pid) { source in
                    sourceTab(source)
                }
            }
            .padding(.horizontal, 1)
        }
        .scrollIndicators(.never)
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: height)
        .clipped()
        .onAppear { reconcileSelection() }
        .onChange(of: service.sources) { reconcileSelection() }
        .onChange(of: service.playback?.track.appPID) { _, _ in
            if !service.isBrowsingSources { reconcileSelection() }
        }
        .onDisappear { service.endSourceBrowsing() }
        .accessibilityLabel(label)
    }

    private func sourceTab(_ source: NotchPlaybackSource) -> some View {
        let active = focusedPID == source.pid
        let runningApp = NSRunningApplication(processIdentifier: source.pid)
        let title = source.displayName ?? runningApp?.localizedName ?? source.bundleIdentifier
        return Button {
            focusedPID = source.pid
            service.browseSource(source.selection)
        } label: {
            HStack(spacing: compact ? 5 : 7) {
                if let icon = runningApp?.icon {
                    Image(nsImage: icon).resizable().interpolation(.high).frame(width: height - 8, height: height - 8)
                } else {
                    Image(systemName: "play.square.fill").font(.system(size: compact ? 10 : 12, weight: .medium))
                }
                if !compact || active {
                    Text(title).lineLimit(1).truncationMode(.tail)
                }
                if source.isPlaying {
                    Circle().fill(active ? .black.opacity(0.5) : .white.opacity(0.9)).frame(width: 4, height: 4)
                }
            }
            .font(.system(size: compact ? 10 : 11, weight: active ? .semibold : .medium))
            .foregroundStyle(active ? .black : .white.opacity(0.78))
            .padding(.horizontal, compact ? 7 : 9)
            .frame(height: height)
            .background(active ? .white : .white.opacity(0.08), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(NotchButtonStyle(cornerRadius: height / 2, lifts: false))
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? [.isSelected] : [])
        .help(title)
    }

    private func reconcileSelection() {
        guard sources.contains(where: { $0.pid == focusedPID }) else {
            focusedPID = service.playback?.track.appPID ?? service.selectedSourcePID ?? sources.first?.pid
            return
        }
        if !service.isBrowsingSources {
            focusedPID = service.playback?.track.appPID ?? service.selectedSourcePID ?? focusedPID
        }
    }
}

private struct NotchMusicTransport: View {
    let playback: NotchPlayback
    /// The home card and a short player use the smaller buttons.
    var compact = false
    // Automation discovery and consent finish after the first render while the
    // track stays the same, so this row must observe the service itself.
    @ObservedObject private var service = NotchMusicService.shared
    @ObservedObject private var l10n = L10n.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.notchSettingsPreview) private var preview
    /// What a tap on play or pause asked for, shown at once while the player
    /// takes its round trip to say so. It gives way to the player's word.
    @State private var requestedPlaying: Bool?
    private var text: RadialMenuFeatureStrings { FeatureStrings.radialMenu(l10n.language) }
    private var height: CGFloat { compact ? 36 : 44 }
    private var showsPlaying: Bool { requestedPlaying ?? playback.isPlaying }

    var body: some View {
        if !playback.canSendCommandsDirectly, service.automationAvailability?.access != .granted {
            HStack(spacing: 10) {
                toggleButton
                if service.automationAvailability?.access == .consent {
                    Button(FeatureStrings.notchMusicExtras(l10n.language).allowPlayback) { service.requestAutomationAccess() }
                        .disabled(service.requestingAutomation)
                    if service.requestingAutomation { ProgressView().controlSize(.small) }
                } else if service.automationAvailability?.access == .denied {
                    Button(l10n.s.permissionOpenSettings) { Permissions.shared.openAutomationSettings() }
                    Button { service.refreshAutomation() } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel(FeatureStrings.notchMusicExtras(l10n.language).refresh)
                } else {
                    Button(FeatureStrings.notchMusicExtras(l10n.language).openPlayer) { RadialNowPlayingApplication.open(playback.track) }
                }
            }
            .buttonStyle(.borderless).font(.caption).frame(height: height)
        } else {
            transportButtons
        }
    }

    private var transportButtons: some View {
        HStack(spacing: compact ? 10 : 16) {
            if service.supportsLike {
                likeButton
            }
            if !service.lacksTrackSkipping(.previous) {
                playbackButton("backward.end.fill", title: text.mediaPrevious, command: .previous)
            }
            toggleButton
            if !service.lacksTrackSkipping(.next) {
                playbackButton("forward.end.fill", title: text.mediaNext, command: .next)
            }
            if service.supportsRepeat {
                repeatButton
            }
        }
        .frame(height: height)
        .animation(VorssaintMotion.spring(VorssaintMotion.microSpring, reduced: reduceMotion), value: service.supportsLike)
        .animation(VorssaintMotion.spring(VorssaintMotion.microSpring, reduced: reduceMotion), value: service.supportsRepeat)
    }

    private var likeButton: some View {
        let liked = service.isLiked == true
        return Button {
            service.toggleLike(allowPrompt: !preview)
        } label: {
            Image(systemName: liked ? "heart.fill" : "heart")
                .font(.system(size: compact ? 13 : 15, weight: .semibold))
                .foregroundStyle(liked ? Color(red: 1.0, green: 0.25, blue: 0.45) : .white.opacity(0.62))
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.bounce, value: reduceMotion ? false : liked)
                .animation(VorssaintMotion.spring(VorssaintMotion.microSpring, reduced: reduceMotion), value: liked)
                .frame(width: compact ? 26 : 30, height: height - 8)
                .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(NotchButtonStyle())
        .accessibilityLabel(liked ? "Unlike" : "Like")
        .accessibilityAddTraits(liked ? [.isSelected] : [])
        .help(liked ? "Remove Like" : "Like Track")
    }

    private var repeatButton: some View {
        let mode = service.repeatMode
        let active = mode.isActive
        let accent = service.artworkTint?.color ?? .white
        let label = mode == .one ? "Repeat One" : mode == .all ? "Repeat All" : "Repeat Off"
        return Button {
            service.cycleRepeat(allowPrompt: !preview)
        } label: {
            VStack(spacing: 2) {
                Image(systemName: mode.symbol)
                    .font(.system(size: compact ? 13 : 15, weight: .semibold))
                    .foregroundStyle(active ? accent : .white.opacity(0.62))
                    .contentTransition(.symbolEffect(.replace))
                Circle()
                    .fill(accent)
                    .frame(width: 3.5, height: 3.5)
                    .opacity(active ? 1 : 0)
                    .scaleEffect(active ? 1 : 0.2)
            }
            .animation(VorssaintMotion.spring(VorssaintMotion.microSpring, reduced: reduceMotion), value: mode)
            .frame(width: compact ? 26 : 30, height: height - 8)
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(NotchButtonStyle())
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? [.isSelected] : [])
        .help(label)
    }

    private var toggleButton: some View {
        Button {
            if service.canPerform(.toggle) {
                // Only a player the island writes to directly answers fast enough
                // to show its word early; a slower path waits for the player.
                let direct = playback.canSendCommandsDirectly
                if service.send(.toggle, context: playback.commandContext), direct { requestedPlaying = !showsPlaying }
            } else { service.requestAutomationAccess() }
        } label: {
            Image(systemName: showsPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: compact ? 14 : 17, weight: .semibold))
                .foregroundStyle(.black)
                .contentTransition(.symbolEffect(.replace))
                .animation(VorssaintMotion.spring(VorssaintMotion.microSpring, reduced: reduceMotion), value: showsPlaying)
                .frame(width: height, height: height)
                .background(.white, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(NotchButtonStyle(cornerRadius: height / 2))
        // A second tap before the player answers asks for the state after it,
        // so only the player reaching what was asked ends the early word.
        .onChange(of: playback.isPlaying) { if playback.isPlaying == requestedPlaying { requestedPlaying = nil } }
        .onChange(of: playback.track) { requestedPlaying = nil }
        // A player that never answers leaves the button as it was.
        .task(id: requestedPlaying) {
            guard requestedPlaying != nil else { return }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if !Task.isCancelled { requestedPlaying = nil }
        }
        .disabled(!service.canPerform(.toggle)
                  && (service.automationAvailability?.access != .consent || service.requestingAutomation))
        // A preview in Settings must not take Space from the window it sits in.
        .keyboardShortcut(preview ? nil : KeyboardShortcut(.space, modifiers: []))
        .accessibilityLabel(text.mediaPlayPause)
        .help(service.automationAvailability?.access == .consent
              ? FeatureStrings.notchMusicExtras(l10n.language).allowPlayback : text.mediaPlayPause)
    }

    private func playbackButton(_ symbol: String, title: String, command: NotchMusicService.Command) -> some View {
        Button { service.send(command, context: playback.commandContext) } label: {
            Image(systemName: symbol)
                .font(.system(size: compact ? 15 : 18, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: compact ? 28 : 32, height: height - 8)
                .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(NotchButtonStyle())
        .disabled(!service.canPerform(command))
        .accessibilityLabel(title)
        .help(title)
    }
}

struct NotchMusicTimeline: View {
    let playback: NotchPlayback
    @ObservedObject var service: NotchMusicService
    var tint: Color = .white
    @ObservedObject private var l10n = L10n.shared
    @State private var scrubPosition: Double?
    @State private var scrubTrack: RadialNowPlayingSnapshot?
    @State private var scrubContext: NotchPlaybackContext?
    @State private var pendingSeek: UUID?

    var body: some View {
        if playback.duration > 0 {
            TimelineView(.animation(minimumInterval: 1, paused: !playback.isPlaying)) { context in
                let position = scrubPosition ?? playback.position(at: context.date)
                VStack(spacing: 3) {
                    if service.canSeek {
                        NotchLevelSlider(
                            value: Binding(get: { position }, set: {
                                if scrubTrack == nil {
                                    scrubTrack = playback.track
                                    scrubContext = playback.commandContext
                                }
                                scrubPosition = $0
                            }),
                            label: FeatureStrings.notch(l10n.language).playbackPosition,
                            range: 0...playback.duration,
                            tint: tint,
                            valueLabel: timestamp(position),
                            onEditingChanged: { editing in
                                if editing {
                                    pendingSeek = nil
                                } else if let scrubPosition, let scrubTrack {
                                    service.seek(to: scrubPosition, in: scrubTrack, context: scrubContext)
                                    pendingSeek = UUID()
                                }
                            }, scrollEnabled: false)
                            .frame(height: 10)
                            .disabled(service.commandPending)
                    } else {
                        NotchMeter(value: position / playback.duration, height: 6, tint: tint)
                    }
                    HStack {
                        Text(timestamp(position))
                        Spacer()
                        Text("−" + timestamp(playback.duration - position))
                    }
                    .font(.system(size: 10, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                }
            }
            .frame(height: NotchLayout.musicTimelineHeight)
            .accessibilityIdentifier("notch.music.timeline")
            .onChange(of: playback.track) { clearScrub() }
            .onChange(of: playback.commandContext) { clearScrub() }
            .onChange(of: playback.sampledAt) {
                if pendingSeek != nil, let scrubPosition,
                   abs(playback.position(at: Date()) - scrubPosition) <= 2 { clearScrub() }
            }
            .task(id: pendingSeek) {
                guard pendingSeek != nil else { return }
                // Keep the released thumb still while the player responds,
                // but always return to observed playback if it ignores seeking.
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                clearScrub()
            }
        }
    }

    private func clearScrub() {
        pendingSeek = nil
        scrubPosition = nil
        scrubTrack = nil
        scrubContext = nil
    }

    private func timestamp(_ interval: TimeInterval) -> String {
        let seconds = Int(min(604_800, max(0, interval)))
        return seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// The home surface shares playback actions without opening lyrics or queue readers.
struct NotchMusicControlsView: View {
    @ObservedObject var notch: NotchService
    var height: CGFloat = NotchLayout.cardHeight
    @ObservedObject private var music = NotchMusicService.shared
    @ObservedObject private var l10n = L10n.shared
    @Environment(\.notchSettingsPreview) private var preview
    private var text: RadialMenuFeatureStrings { FeatureStrings.radialMenu(l10n.language) }

    var body: some View {
        let layout = NotchMusicCardLayout(height: height, hasTabs: music.sources.count > 1,
                                          hasTimeline: music.hasPlaybackTimeline)
        VStack(spacing: NotchMusicCardLayout.tabsSpacing) {
            HStack(spacing: 12) {
                Button { notch.select(.music) } label: {
                    NotchArtwork(image: music.artwork, size: layout.artworkSide)
                }
                .buttonStyle(NotchButtonStyle(cornerRadius: 16))
                .accessibilityLabel(text.mediaNowPlaying)
                .help(text.mediaNowPlaying)
                VStack(alignment: .leading, spacing: 4) {
                    Button { notch.select(.music) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(music.playback?.track.title ?? (music.awaitingPlayback ? text.mediaNowPlaying : text.mediaNothingPlaying))
                                .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                            if layout.showsArtist {
                                Text(music.commandFailed ? FeatureStrings.notchMusicExtras(l10n.language).playbackFailed
                                     : music.playback?.track.artist ?? music.playback?.track.album
                                        ?? (music.awaitingPlayback ? "" : FeatureStrings.notch(l10n.language).musicHint))
                                    .font(.system(size: 11))
                                    .foregroundStyle(music.commandFailed ? .orange : .secondary)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if let playback = music.playback {
                        NotchMusicTransport(playback: playback, compact: true).frame(maxWidth: .infinity)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: layout.mainHeight)
            if layout.showsTimeline, let playback = music.playback {
                NotchMusicTimeline(playback: playback, service: music, tint: music.artworkTint?.color ?? .white)
                    .frame(height: NotchLayout.musicTimelineHeight)
            }
            if layout.showsTabs {
                NotchMediaSourcePager(compact: true).frame(height: NotchMusicCardLayout.tabsHeight)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, layout.verticalInset)
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .modifier(NotchControlSurface(cornerRadius: 18))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onAppear {
            if !preview {
                music.refreshAutomation()
                music.refreshTrackState(allowPrompt: true)
            }
        }
    }
}
