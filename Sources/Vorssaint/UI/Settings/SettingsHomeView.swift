// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import AVFoundation
import EventKit
import SwiftUI

/// Redesigned Home Command Center for Vorssaint Settings.
///
/// Surfaces active feature counts, system permission health, quick toggles &
/// jump cards for flagship workflows (Dynamic Island, Face ID Lock Screen,
/// AI Agents, Dictation, Screen Capture, Command Bar), and instant ⌘F search
/// so users never have to hunt through nested menus.
struct SettingsHomeView: View {
    let onFocusSearch: () -> Void

    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var router = SettingsRouter.shared
    @ObservedObject private var features = FeatureRuntime.shared
    @ObservedObject private var permissions = Permissions.shared
    @ObservedObject private var faceUnlock = NotchFaceUnlockService.shared

    @AppStorage(DefaultsKey.notchEnabled) private var notchEnabled = false
    @AppStorage(DefaultsKey.notchLockScreen) private var lockScreenEnabled = false
    @AppStorage(DefaultsKey.notchFaceUnlockEnabled) private var faceUnlockEnabled = false
    @AppStorage(DefaultsKey.notchAgentsEnabled) private var agentsEnabled = true

    private var activeFeatureCount: Int {
        AppFeature.allCases.filter(\.isAvailable).count
    }

    private var totalFeatureCount: Int {
        AppFeature.allCases.count
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                heroCard
                permissionsCard
                flagshipSection
                workspacesSection
                quickLinksBar
            }
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
            .padding(24)
        }
        .onAppear {
            permissions.refresh()
            faceUnlock.reloadStatus()
        }
    }

    // MARK: - Hero Banner

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.24, green: 0.34, blue: 0.96),
                                    Color(red: 0.56, green: 0.30, blue: 0.94),
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 48, height: 48)
                        .shadow(color: Color.accentColor.opacity(0.28), radius: 8, y: 3)
                    MenuBarGlyph()
                        .frame(width: 26, height: 20)
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(AppInfo.name)
                            .font(.title2.bold())
                        Text("v\(AppInfo.version)")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(.quaternary.opacity(0.6), in: Capsule())
                        if AppInfo.isDeveloperBuild {
                            Text("Dev")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange, in: Capsule())
                        }
                    }
                    Text("\(activeFeatureCount) of \(totalFeatureCount) features installed · Cleanly organized into workspaces")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 10)

                Button {
                    router.request(.init(.features))
                } label: {
                    Label("Manage Features", systemImage: "square.grid.2x2")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
            }

            // Prominent universal search trigger
            Button(action: onFocusSearch) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("Jump to any setting, feature, or shortcut…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("⌘F")
                        .font(.caption.weight(.semibold).monospaced())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.quaternary.opacity(0.75), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 9)
                .background(.quaternary.opacity(0.42), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.75)
                }
            }
            .buttonStyle(.plain)
        }
        .padding(18)
        .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 0.75)
        }
    }

    // MARK: - Permissions Health Strip

    private var permissionsCard: some View {
        let cameraOK = permissions.camera == .granted || AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        let micOK = permissions.microphone == .granted
        let calendarOK = permissions.calendarAccess == .fullAccess
        let coreHealthy = permissions.accessibility && permissions.screenRecording

        return SettingsCard {
            HStack {
                Label("System Permissions", systemImage: coreHealthy ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                    .font(.headline)
                    .foregroundStyle(coreHealthy ? Color.green : Color.orange)
                Spacer()
                Button("All Permissions →") {
                    router.request(.init(.features))
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.accentColor)
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 136), spacing: 8)], spacing: 8) {
                permissionPill("Accessibility", icon: "accessibility", granted: permissions.accessibility) {
                    permissions.requestAccessibility()
                }
                permissionPill("Screen Recording", icon: "record.circle", granted: permissions.screenRecording) {
                    permissions.requestScreenRecording()
                }
                permissionPill("Camera", icon: "camera.fill", granted: cameraOK) {
                    permissions.requestCamera()
                }
                permissionPill("Microphone", icon: "mic.fill", granted: micOK) {
                    permissions.requestMicrophone()
                }
                permissionPill("Calendar", icon: "calendar", granted: calendarOK) {
                    permissions.requestCalendar()
                }
            }
        }
    }

    private func permissionPill(_ title: String, icon: String, granted: Bool, action: @escaping () -> Void) -> some View {
        Button {
            if !granted { action() }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: granted ? "checkmark.circle.fill" : icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(granted ? Color.green : Color.orange)
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if !granted {
                    Text("Grant")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                (granted ? Color.green : Color.orange).opacity(0.09),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder((granted ? Color.green : Color.orange).opacity(0.22), lineWidth: 0.7)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Flagship Experiences Grid

    private var flagshipSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Core Experiences")
                .font(.headline)
                .padding(.leading, 2)

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                flagshipCard(
                    title: FeatureStrings.notch(l10n.language).title,
                    subtitle: "Live activities, music, lyrics, volume HUD, and notch modules.",
                    icon: "macbook",
                    tint: SettingsWorkspace.dynamicIsland.tint,
                    status: notchEnabled ? "On" : "Off",
                    statusActive: notchEnabled
                ) {
                    router.request(.init(.notch))
                }

                flagshipCard(
                    title: "Face ID & Lock Screen",
                    subtitle: "Sub-1s convenience Face Unlock, lock music player, and screen saver.",
                    icon: "faceid",
                    tint: Color(red: 0.16, green: 0.78, blue: 0.48),
                    status: faceUnlockEnabled
                        ? (faceUnlock.isReadyToUnlock ? "Ready" : "Setup")
                        : (lockScreenEnabled ? "Lock UI On" : "Off"),
                    statusActive: faceUnlockEnabled || lockScreenEnabled
                ) {
                    router.notchTabHint = "privacy"
                    router.request(.init(.notch))
                }

                if AppFeature.notchAgents.isAvailable {
                    flagshipCard(
                        title: FeatureStrings.notchAgents(l10n.language).title,
                        subtitle: "Track Claude, Codex, Antigravity CLI, T3 live runs, and quotas.",
                        icon: "sparkles",
                        tint: SettingsWorkspace.aiVoice.tint,
                        status: agentsEnabled ? "Active" : "Off",
                        statusActive: agentsEnabled
                    ) {
                        router.request(.init(.agents), sidebarFeature: .notchAgents)
                    }
                }

                if AppFeature.dictation.isAvailable {
                    flagshipCard(
                        title: DictationStrings.localized(l10n.language).title,
                        subtitle: "Local on-device Whisper & Parakeet speech-to-text anywhere.",
                        icon: "waveform",
                        tint: Color(red: 0.78, green: 0.34, blue: 0.92),
                        status: "Installed",
                        statusActive: true
                    ) {
                        router.request(.init(.dictation), sidebarFeature: .dictation)
                    }
                }

                if FeatureVisibilitySupport.isPageVisible(.screenshot, isAvailable: { $0.isAvailable }) {
                    flagshipCard(
                        title: FeatureStrings.screenshot(l10n.language).screenCaptureTitle,
                        subtitle: "Screenshots, video recorder, screen OCR, and color picker.",
                        icon: "camera.viewfinder",
                        tint: SettingsWorkspace.captureTools.tint,
                        status: "Installed",
                        statusActive: true
                    ) {
                        router.request(.init(.screenshot))
                    }
                }

                if AppFeature.commandBar.isAvailable || AppFeature.radialMenu.isAvailable {
                    let target: SettingsPage = AppFeature.commandBar.isAvailable ? .commandBar : .radialMenu
                    flagshipCard(
                        title: "Command Bar & Radial",
                        subtitle: "Instant keyboard launcher and pointer-triggered gesture wheel.",
                        icon: "command",
                        tint: Color(red: 0.95, green: 0.46, blue: 0.24),
                        status: "Installed",
                        statusActive: true
                    ) {
                        router.request(.init(target))
                    }
                }
            }
        }
    }

    private func flagshipCard(
        title: String,
        subtitle: String,
        icon: String,
        tint: Color,
        status: String,
        statusActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    SettingsSidebarIconTile(symbol: icon, tint: tint, size: 30, symbolSize: 14, selected: true)
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(statusActive ? Color.green : Color.secondary.opacity(0.45))
                            .frame(width: 6, height: 6)
                        Text(status)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(statusActive ? Color.primary : Color.secondary)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.quaternary.opacity(0.55), in: Capsule())
                }

                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(.primary.opacity(0.06), lineWidth: 0.75)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - All Workspaces Directory

    private var workspacesSection: some View {
        let browseable: [SettingsWorkspace] = [
            .sound, .displayEnergy, .windowsDock, .inputShortcuts, .filesClipboard, .appsSystem,
        ].filter { $0.isVisible(strings: l10n.s, language: l10n.language, isAvailable: { features.isAvailable($0) }) }

        return Group {
            if !browseable.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Workspaces")
                        .font(.headline)
                        .padding(.leading, 2)

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 10)], spacing: 10) {
                        ForEach(browseable) { workspace in
                            let tabs = workspace.tabs(strings: l10n.s, language: l10n.language,
                                                      isAvailable: { features.isAvailable($0) })
                            Button {
                                router.request(workspace.defaultDestination(
                                    strings: l10n.s, language: l10n.language,
                                    isAvailable: { features.isAvailable($0) }))
                            } label: {
                                HStack(spacing: 10) {
                                    SettingsSidebarIconTile(symbol: workspace.icon, tint: workspace.tint, size: 26, symbolSize: 12.5)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(workspace.title(strings: l10n.s, language: l10n.language))
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(tabs.map(\.title).prefix(3).joined(separator: " · "))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 4)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .background(.quaternary.opacity(0.28), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(.primary.opacity(0.05), lineWidth: 0.65)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Quick Links Bar

    private var quickLinksBar: some View {
        HStack(spacing: 10) {
            quickPill("Menu Bar", icon: "menubar.rectangle") {
                router.request(.init(.general, sectionAnchor: .panelConfiguration))
            }
            quickPill("Shortcuts", icon: "command") {
                router.request(.init(.shortcuts))
            }
            quickPill("Backup & Reset", icon: "externaldrive.badge.timemachine") {
                router.request(.init(.advanced))
            }
            quickPill("What's New", icon: "sparkles") {
                router.request(.init(.releaseNotes))
            }
            Spacer()
        }
        .padding(.top, 2)
    }

    private func quickPill(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.quaternary.opacity(0.38), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}
