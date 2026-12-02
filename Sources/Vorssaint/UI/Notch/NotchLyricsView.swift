// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import SwiftUI

struct NotchLyricsView: View {
    let playback: NotchPlayback
    /// The card fills what the island gives it, so the verses take every
    /// line of that room instead of leaving a band below the timing row.
    let height: CGFloat
    @ObservedObject private var store = NotchLyricsStore.shared
    @ObservedObject private var music = NotchMusicService.shared
    @ObservedObject private var l10n = L10n.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var text: NotchMusicExtrasStrings { FeatureStrings.notchMusicExtras(l10n.language) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let lyrics = store.lyrics {
                if lyrics.instrumental {
                    message(text.instrumental)
                } else if !lyrics.lines.isEmpty, playback.hasPosition {
                    synced(lyrics)
                    HStack(spacing: 10) {
                        Text(text.offset).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Button { store.adjustOffset(by: -0.25) } label: { Image(systemName: "minus") }
                            .help(text.earlier).accessibilityLabel(text.earlier)
                        Button { store.resetOffset() } label: {
                            Text(store.offset, format: .number.sign(strategy: .always()).precision(.fractionLength(2)))
                                .monospacedDigit().frame(minWidth: 44)
                        }.help(text.reset).accessibilityLabel(text.reset)
                        Button { store.adjustOffset(by: 0.25) } label: { Image(systemName: "plus") }
                            .help(text.later).accessibilityLabel(text.later)
                    }
                    .font(.caption).buttonStyle(.borderless)
                } else {
                    if !playback.hasPosition { Text(text.noPosition).font(.caption).foregroundStyle(.secondary) }
                    ScrollView {
                        Text(lyrics.plain.isEmpty ? lyrics.lines.map(\.text).joined(separator: "\n") : lyrics.plain)
                            .font(.system(size: 15, weight: .medium)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .notchScrollEdgeFade()
                    .frame(height: max(40, readingHeight - (playback.hasPosition ? 0 : 24)))
                }
            } else if store.state == .loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(text.loading)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 60)
            } else {
                VStack(spacing: 8) {
                    message(text.unavailable)
                    Button(text.retry) { store.retry() }.buttonStyle(.borderless).font(.caption)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14))
        .onAppear { store.update(playback: playback, visible: true) }
        .onChange(of: NotchMusicIdentity(playback)) { _, _ in
            store.update(playback: playback, visible: true)
        }
        .onDisappear { store.hide() }
    }

    private var readingHeight: CGFloat { height - 24 - 10 - 18 }

    private func message(_ value: String) -> some View {
        Text(value).font(.callout).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .center)
    }

    private func synced(_ lyrics: NotchLyrics) -> some View {
        TimelineView(.explicit(lyrics.changeDates(for: playback, offset: store.offset, from: .now))) { context in
            let active = lyrics.activeIndex(at: playback.position(at: context.date), offset: store.offset)
            NotchLyricsLayerView(
                lines: lyrics.lines,
                activeIndex: active,
                fontSize: 16,
                lineSpacing: 13,
                horizontalInset: 4,
                activeAnchorRatio: 0.44,
                canSeek: music.canSeek,
                reduceMotion: reduceMotion,
                onSeek: { time in
                    guard music.canSeek else { return }
                    music.seek(to: max(0, time + store.offset),
                               in: playback.track, context: playback.commandContext)
                }
            )
            .frame(height: max(40, readingHeight))
        }
    }
}
