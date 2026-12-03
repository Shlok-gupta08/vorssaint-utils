// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import SwiftUI

/// Dedicated first-class Lock Screen & Face ID settings workspace.
/// Elevates Lock Screen music/lyrics/activities and convenience Face ID Unlock
/// out of nested Dynamic Island menus into a clear, focused surface.
struct LockScreenFaceIDSettingsView: View {
    @ObservedObject private var l10n = L10n.shared
    @AppStorage(DefaultsKey.notchEnabled) private var notchEnabled = false
    @AppStorage(DefaultsKey.notchLockScreen) private var lockScreen = false
    @AppStorage(DefaultsKey.notchLockSounds) private var lockSounds = false
    @AppStorage(DefaultsKey.notchFaceUnlockEnabled) private var faceUnlockEnabled = false

    private var locked: NotchLockScreenStrings { FeatureStrings.notchLockScreen(l10n.language) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header

                // Card 1: Lock Screen & Screen Saver experience
                SettingsCard(title: "Lock Screen & Screen Saver") {
                    SettingsRow(
                        symbol: "lock.display",
                        title: locked.show,
                        caption: locked.showHint
                    ) {
                        Toggle(locked.show, isOn: Binding(
                            get: { lockScreen },
                            set: { newValue in
                                lockScreen = newValue
                                if newValue && !notchEnabled {
                                    notchEnabled = true
                                    NotchService.shared.syncWithPreferences()
                                }
                            }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                    }

                    Divider()

                    SettingsRow(
                        symbol: "speaker.wave.2",
                        title: locked.sounds,
                        caption: locked.soundsHint
                    ) {
                        Toggle(locked.sounds, isOn: $lockSounds)
                            .labelsHidden()
                            .toggleStyle(.switch)
                    }

                    if lockScreen {
                        Divider()
                        HStack(spacing: 8) {
                            featureBadge("music.note", "Music & Synced Lyrics")
                            featureBadge("livephoto", "Live Activities")
                            featureBadge("speaker.wave.3", "Volume & Brightness HUD")
                        }
                    }
                }

                // Card 2: Convenience Face ID Unlock (hero feature)
                NotchFaceUnlockSettingsCard()

                // Card 3: Clear activation trigger summary
                if faceUnlockEnabled {
                    SettingsCard(title: "How Activation Works") {
                        HStack(alignment: .top, spacing: 12) {
                            triggerTile(
                                icon: "laptopcomputer.and.arrow.down",
                                tint: Color(red: 0.24, green: 0.84, blue: 0.52),
                                title: "Wake or Lid Open",
                                detail: "Face ID drops out of the notch and unlocks automatically the moment your screen wakes."
                            )
                            triggerTile(
                                icon: "cursorarrow.motionlines",
                                tint: Color.accentColor,
                                title: "After Deliberate Lock",
                                detail: "Holds off while you walk away. Move your cursor to the top notch or floating island to scan instantly."
                            )
                        }
                        triggerTile(
                            icon: "sparkles.tv",
                            tint: .purple,
                            title: "Screen Saver",
                            detail: "Recognizes your face over the screen saver with the same Face ID animation. A match dismisses the saver and unlocks if needed. Uses the auto-scan preference above; after a deliberate lock, hover over the notch or floating island."
                        )
                    }
                }
            }
            .frame(maxWidth: 780)
            .frame(maxWidth: .infinity)
            .padding(24)
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            SettingsSidebarIconTile(
                symbol: "faceid",
                tint: Color(red: 0.16, green: 0.78, blue: 0.48),
                size: 40,
                symbolSize: 19,
                selected: true
            )
            VStack(alignment: .leading, spacing: 3) {
                Text("Lock Screen & Face ID")
                    .font(.title2.bold())
                Text("Convenience Face ID unlock, Lock Screen music & synced lyrics, and screen saver mirroring.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private func featureBadge(_ symbol: String, _ title: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(.quaternary.opacity(0.45), in: Capsule())
    }

    private func triggerTile(icon: String, tint: Color, title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.subheadline.weight(.semibold))
            }
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
