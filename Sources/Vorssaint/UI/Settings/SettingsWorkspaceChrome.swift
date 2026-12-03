// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import SwiftUI

/// Crisp macOS System Settings-style colored rounded-square icon badge used in
/// the redesigned Settings sidebar, workspace headers, and Home dashboard.
struct SettingsSidebarIconTile: View {
    let symbol: String
    let tint: Color
    var size: CGFloat = 22
    var symbolSize: CGFloat = 11.5
    var selected: Bool = false

    var body: some View {
        let radius = size * 0.28
        Image(systemName: symbol)
            .font(.system(size: symbolSize, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                LinearGradient(
                    colors: [
                        tint.opacity(selected ? 1.0 : 0.92),
                        tint.opacity(selected ? 0.85 : 0.72),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: radius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(.white.opacity(0.22), lineWidth: 0.6)
            }
            .shadow(color: tint.opacity(selected ? 0.32 : 0.14), radius: 3, y: 1)
    }
}

/// Unified top workspace header + pill tab strip shared across all multi-tool
/// workspaces in Vorssaint Settings. Replaces dozens of scattered sidebar rows
/// with crisp, predictable in-context navigation.
struct SettingsWorkspaceShell<Content: View>: View {
    let workspace: SettingsWorkspace
    let title: String
    let subtitle: String
    let tabs: [SettingsWorkspaceTab]
    let selectedTabID: String?
    let onSelectTab: (SettingsWorkspaceTab) -> Void
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    SettingsSidebarIconTile(
                        symbol: workspace.icon,
                        tint: workspace.tint,
                        size: 34,
                        symbolSize: 16,
                        selected: true
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.title3.weight(.semibold))
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    if tabs.count > 1 {
                        Text("\(tabs.count) tools")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.quaternary.opacity(0.5), in: Capsule())
                    }
                }

                if tabs.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(tabs) { tab in
                                let isSelected = tab.id == selectedTabID
                                Button {
                                    onSelectTab(tab)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: tab.icon)
                                            .font(.system(size: 11.5, weight: .semibold))
                                        Text(tab.title)
                                            .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(isSelected ? .white : .primary.opacity(0.84))
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .background {
                                        if isSelected {
                                            Capsule(style: .continuous)
                                                .fill(workspace.tint)
                                        } else {
                                            Capsule(style: .continuous)
                                                .fill(.quaternary.opacity(0.45))
                                        }
                                    }
                                    .overlay {
                                        Capsule(style: .continuous)
                                            .strokeBorder(
                                                isSelected ? .white.opacity(0.22) : .primary.opacity(0.06),
                                                lineWidth: 0.7
                                            )
                                    }
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(isSelected ? .isSelected : [])
                            }
                        }
                        .padding(.vertical, 1)
                    }
                    .animation(VorssaintMotion.spring(VorssaintMotion.microSpring, reduced: reduceMotion), value: selectedTabID)
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 16)
            .padding(.bottom, 12)
            .background(.bar.opacity(0.55))

            Divider()

            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }
}

/// Combined Audio Routing view uniting Sound Output Switcher and Audio Device
/// Priority into one focused Sound & Media tab.
struct SettingsAudioRoutingView: View {
    @ObservedObject private var l10n = L10n.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if AppFeature.soundOutputSwitcher.isAvailable {
                    SettingsCard(title: l10n.s.soundOutputSwitcherTitle) {
                        SoundOutputSwitcherControls()
                    }
                    .settingsSectionAnchor(.soundOutputSwitcher, cornerRadius: 16)
                }
                if AppFeature.audioPriority.isAvailable {
                    SettingsCard(title: l10n.s.audioPrioritySection) {
                        AudioPriorityDisclosure(initiallyExpanded: true, showsHeader: false)
                    }
                    .settingsSectionAnchor(.audioPriority, cornerRadius: 16)
                }
            }
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
            .padding(22)
        }
    }
}

/// Focused Microphone Mute settings view living inside the Sound & Media
/// workspace (instead of being buried in Quick Tools).
struct SettingsMicMuteView: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var micMute = MicMuteService.shared
    @AppStorage(DefaultsKey.micMuteShortcutEnabled) private var micShortcutEnabled = false
    @AppStorage(DefaultsKey.micMuteMenuBarIndicator) private var micMenuBarIndicator = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                SettingsCard(title: l10n.s.micMuteName) {
                    SettingsRow(
                        symbol: micMute.isMuted ? "mic.slash.fill" : "mic.fill",
                        title: micMute.isMuted ? l10n.s.micMutedHUD : l10n.s.micMuteName,
                        caption: l10n.s.micMuteCaption
                    ) {
                        Button {
                            MicMuteService.shared.toggle()
                        } label: {
                            Label(micMute.isMuted ? l10n.s.micUnmuteName : l10n.s.micMuteName,
                                  systemImage: micMute.isMuted ? "mic" : "mic.slash.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(micMute.isMuted ? .orange : .accentColor)
                    }

                    Divider()

                    SettingsRow(
                        symbol: "menubar.rectangle",
                        title: l10n.s.micMuteMenuBarToggle,
                        caption: l10n.s.micMuteMenuBarCaption
                    ) {
                        Toggle(l10n.s.micMuteMenuBarToggle, isOn: $micMenuBarIndicator)
                            .labelsHidden()
                            .toggleStyle(.switch)
                    }

                    Divider()

                    SettingsRow(
                        symbol: "keyboard",
                        title: l10n.s.quickToolShortcutToggle
                    ) {
                        Toggle(l10n.s.quickToolShortcutToggle, isOn: $micShortcutEnabled)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .onChange(of: micShortcutEnabled) { _, _ in
                                MicMuteService.shared.syncWithPreferences()
                            }
                    }

                    ShortcutPreferenceRow(role: .micMute, isEnabled: micShortcutEnabled) {
                        MicMuteService.shared.syncWithPreferences()
                    }
                    .padding(.leading, settingsRowTextInset)

                    if micShortcutEnabled, micMute.shortcutRegistrationFailed {
                        Text(l10n.s.shortcutUnavailable)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .padding(.leading, settingsRowTextInset)
                    }
                }
                .settingsSectionAnchor(.micMute, cornerRadius: 16)
            }
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
            .padding(22)
        }
    }
}

/// Combined Displays & Brightness view uniting standard display brightness
/// controls and XDR Extra Brightness under one Display & Energy tab.
struct SettingsDisplaysBrightnessView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if AppFeature.brightness.isAvailable {
                    EnergySettings(focus: .brightness)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if AppFeature.extraBrightness.isAvailable {
                    EnergySettings(focus: .extraBrightness)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
