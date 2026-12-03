// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import SwiftUI

struct QuickToolsSettings: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var features = FeatureRuntime.shared
    @ObservedObject private var permissions = Permissions.shared
    @ObservedObject private var launcher = QuickLauncherService.shared
    @ObservedObject private var cameraPreview = CameraPreviewService.shared
    @ObservedObject private var scratchpad = ScratchpadService.shared
    @ObservedObject private var brightness = BrightnessService.shared
    @AppStorage(DefaultsKey.quickLauncherShortcutEnabled) private var launcherShortcutEnabled = true
    @AppStorage(DefaultsKey.cameraPreviewShortcutEnabled) private var cameraShortcutEnabled = false
    @AppStorage(DefaultsKey.scratchpadShortcutEnabled) private var scratchpadShortcutEnabled = false
    @AppStorage(DefaultsKey.scratchpadRetention) private var scratchpadRetention = ScratchpadRetention.never.rawValue
    @AppStorage(DefaultsKey.scratchpadCloseOnClickOutside) private var scratchpadCloseOnClickOutside = true
    @AppStorage(DefaultsKey.scratchpadBackgroundOpacity) private var scratchpadBackgroundOpacity = 0.0
    @AppStorage(DefaultsKey.scratchpadTextSize) private var scratchpadTextSize = ScratchpadSupport.defaultTextSize
    @AppStorage(DefaultsKey.cleaningModeKeepScreenVisible) private var cleaningModeKeepScreenVisible = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if AppFeature.quickLauncher.isAvailable {
                    quickLauncherCard
                        .settingsSectionAnchor(.quickLauncher, cornerRadius: 16)
                }

                if AppFeature.quickToggles.isAvailable {
                    quickTogglesCard
                        .settingsSectionAnchor(.quickToggles, cornerRadius: 16)
                }

                if AppFeature.scratchpad.isAvailable {
                    scratchpadCard
                        .settingsSectionAnchor(.scratchpad, cornerRadius: 16)
                }

                if AppFeature.cameraPreview.isAvailable {
                    cameraPreviewCard
                        .settingsSectionAnchor(.cameraPreview, cornerRadius: 16)
                }

                if AppFeature.wallpaper.isAvailable {
                    wallpaperCard
                        .settingsSectionAnchor(.wallpaper, cornerRadius: 16)
                }

                if AppFeature.cleaningMode.isAvailable {
                    cleaningModeCard
                        .settingsSectionAnchor(.cleaningMode, cornerRadius: 16)
                }
            }
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
            .padding(22)
        }
        .toggleStyle(.switch)
    }

    private var quickLauncherCard: some View {
        SettingsCard(title: l10n.s.launcherName) {
            SettingsRow(symbol: "square.grid.2x2", title: l10n.s.launcherOpenNow,
                        caption: l10n.s.launcherCaption) {
                Button("Open") {
                    QuickLauncherService.shared.show()
                }
                .controlSize(.small)
            }
            Divider()
            SettingsRow(symbol: "keyboard", title: l10n.s.quickToolShortcutToggle,
                        caption: l10n.s.launcherEditHint) {
                Toggle(l10n.s.quickToolShortcutToggle, isOn: $launcherShortcutEnabled)
                    .labelsHidden()
                    .onChange(of: launcherShortcutEnabled) { _, _ in
                        QuickLauncherService.shared.syncWithPreferences()
                    }
            }
            if launcherShortcutEnabled {
                ShortcutPreferenceRow(role: .quickLauncher,
                                      isEnabled: launcherShortcutEnabled) {
                    QuickLauncherService.shared.syncWithPreferences()
                }
                .padding(.leading, settingsRowTextInset)
                if launcher.shortcutRegistrationFailed {
                    Text(l10n.s.shortcutUnavailable)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .padding(.leading, settingsRowTextInset)
                }
            }
        }
    }

    private var quickTogglesCard: some View {
        let strings = FeatureStrings.quickToggles(l10n.language)
        return SettingsCard(title: strings.pageTitle) {
            SettingsRow(symbol: colorScheme == .dark ? "sun.max.fill" : "moon.fill",
                        title: colorScheme == .dark ? strings.darkModeToLight : strings.darkModeToDark,
                        caption: strings.panelCaption) {
                Button("Toggle") {
                    QuickTogglesService.shared.toggleDarkMode()
                }
                .controlSize(.small)
            }
            if brightness.keyboardLightEnabled != nil {
                Divider()
                SettingsRow(symbol: "keyboard",
                            title: FeatureStrings.brightness(l10n.language).keyboardLight) {
                    Toggle(FeatureStrings.brightness(l10n.language).keyboardLight, isOn: Binding(
                        get: { brightness.keyboardLightEnabled ?? false },
                        set: { brightness.setKeyboardLightEnabled($0) }
                    ))
                    .labelsHidden()
                }
                HStack(spacing: 8) {
                    Slider(value: Binding(
                        get: { Double(brightness.keyboardLightLevel ?? 0) },
                        set: { brightness.setKeyboardLightLevel(Float($0)) }
                    ), in: 0...1, onEditingChanged: brightness.keyboardLightDragChanged)
                    .accessibilityLabel(FeatureStrings.brightness(l10n.language).keyboardLight)
                    Text("\(Int(((brightness.keyboardLightLevel ?? 0) * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 34, alignment: .trailing)
                }
                .padding(.leading, settingsRowTextInset)
            }
            Divider()
            DiskExclusionsList()
        }
        .onAppear { brightness.refreshKeyboardLight() }
    }

    private var cameraPreviewCard: some View {
        let strings = FeatureStrings.cameraPreview(l10n.language)
        return SettingsCard(title: strings.pageTitle) {
            SettingsRow(symbol: "web.camera", title: strings.openButton, caption: strings.panelCaption) {
                Button("Open") {
                    CameraPreviewService.shared.show()
                }
                .controlSize(.small)
            }
            Divider()
            SettingsRow(symbol: "keyboard", title: l10n.s.quickToolShortcutToggle) {
                Toggle(l10n.s.quickToolShortcutToggle, isOn: $cameraShortcutEnabled)
                    .labelsHidden()
                    .onChange(of: cameraShortcutEnabled) { _, _ in
                        CameraPreviewService.shared.syncWithPreferences()
                    }
            }
            if cameraShortcutEnabled {
                ShortcutPreferenceRow(role: .cameraPreview,
                                      isEnabled: cameraShortcutEnabled) {
                    CameraPreviewService.shared.syncWithPreferences()
                }
                .padding(.leading, settingsRowTextInset)
                if cameraPreview.shortcutRegistrationFailed {
                    Text(l10n.s.shortcutUnavailable)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .padding(.leading, settingsRowTextInset)
                }
            }
            if permissions.camera == .denied {
                Divider()
                CameraPermissionRow()
            }
        }
    }

    private var wallpaperCard: some View {
        let strings = FeatureStrings.wallpaper(l10n.language)
        return SettingsCard(title: strings.pageTitle) {
            SettingsRow(symbol: "photo.on.rectangle.angled", title: strings.applyAllDisplays) {
                Toggle(strings.applyAllDisplays, isOn: Binding(
                    get: { WallpaperService.shared.applyAllDisplays },
                    set: { WallpaperService.shared.applyAllDisplays = $0 }
                ))
                .labelsHidden()
            }
            Divider()
            SettingsRow(symbol: "gearshape", title: strings.openSystemSettings) {
                Button("Open") {
                    WallpaperService.shared.openSystemWallpaperSettings()
                }
                .controlSize(.small)
            }
        }
    }

    private var scratchpadCard: some View {
        let strings = FeatureStrings.scratchpad(l10n.language)
        return SettingsCard(title: strings.pageTitle) {
            SettingsRow(symbol: "note.text", title: strings.openButton, caption: strings.panelCaption) {
                Button("Open") {
                    ScratchpadService.shared.show()
                }
                .controlSize(.small)
            }
            Divider()
            SettingsRow(symbol: "clock.arrow.circlepath", title: strings.retentionTitle,
                        caption: strings.retentionCaption) {
                Picker(strings.retentionTitle, selection: $scratchpadRetention) {
                    Text(strings.retentionNever).tag(ScratchpadRetention.never.rawValue)
                    Text(strings.retentionDay).tag(ScratchpadRetention.day.rawValue)
                    Text(strings.retentionWeek).tag(ScratchpadRetention.week.rawValue)
                    Text(strings.retentionMonth).tag(ScratchpadRetention.month.rawValue)
                }
                .labelsHidden()
                .frame(width: 150)
            }
            Divider()
            SettingsRow(symbol: "cursorarrow.click", title: strings.closeOnClickOutside) {
                Toggle(strings.closeOnClickOutside, isOn: $scratchpadCloseOnClickOutside)
                    .labelsHidden()
                    .onChange(of: scratchpadCloseOnClickOutside) { _, _ in
                        ScratchpadService.shared.outsideClickPreferenceDidChange()
                    }
            }
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Text(strings.textSize)
                        .frame(minWidth: 110, alignment: .leading)
                    Slider(value: scratchpadTextSizeBinding,
                           in: ScratchpadSupport.textSizeRange,
                           step: 1)
                    Text("\(Int(ScratchpadSupport.sanitizedTextSize(scratchpadTextSize))) pt")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .trailing)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 12) {
                        Text(strings.backgroundOpacity)
                            .frame(minWidth: 110, alignment: .leading)
                        Slider(value: scratchpadBackgroundOpacityBinding,
                               in: ScratchpadSupport.backgroundOpacityRange,
                               step: 0.05)
                    }
                    HStack {
                        Text(strings.backgroundTranslucent)
                        Spacer()
                        Text(strings.backgroundOpaque)
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 122)
                }
            }
            Divider()
            SettingsRow(symbol: "keyboard", title: l10n.s.quickToolShortcutToggle) {
                Toggle(l10n.s.quickToolShortcutToggle, isOn: $scratchpadShortcutEnabled)
                    .labelsHidden()
                    .onChange(of: scratchpadShortcutEnabled) { _, _ in
                        ScratchpadService.shared.syncWithPreferences()
                    }
            }
            if scratchpadShortcutEnabled {
                ShortcutPreferenceRow(role: .scratchpad,
                                      isEnabled: scratchpadShortcutEnabled) {
                    ScratchpadService.shared.syncWithPreferences()
                }
                .padding(.leading, settingsRowTextInset)
                if scratchpad.shortcutRegistrationFailed {
                    Text(l10n.s.shortcutUnavailable)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .padding(.leading, settingsRowTextInset)
                }
            }
        }
    }

    private var cleaningModeCard: some View {
        SettingsCard(title: l10n.s.cleaningMenuItem) {
            SettingsRow(symbol: "bubbles.and.sparkles", title: l10n.s.cleaningStartNow,
                        caption: l10n.s.cleaningPanelCaption) {
                Button("Start") {
                    CleaningModeManager.shared.activate()
                }
                .controlSize(.small)
            }
            Divider()
            SettingsRow(symbol: "display", title: l10n.s.cleaningKeepScreenVisibleToggle,
                        caption: l10n.s.cleaningKeepScreenVisibleCaption) {
                Toggle(l10n.s.cleaningKeepScreenVisibleToggle, isOn: $cleaningModeKeepScreenVisible)
                    .labelsHidden()
            }
        }
    }

    private var scratchpadBackgroundOpacityBinding: Binding<Double> {
        Binding(
            get: { ScratchpadSupport.sanitizedBackgroundOpacity(scratchpadBackgroundOpacity) },
            set: { scratchpadBackgroundOpacity = ScratchpadSupport.sanitizedBackgroundOpacity($0) }
        )
    }

    private var scratchpadTextSizeBinding: Binding<Double> {
        Binding(
            get: { ScratchpadSupport.sanitizedTextSize(scratchpadTextSize) },
            set: { scratchpadTextSize = ScratchpadSupport.sanitizedTextSize($0) }
        )
    }
}

/// The camera state has no re-prompt once denied, so the row goes straight
/// to System Settings instead of offering a dead request button.
private struct CameraPermissionRow: View {
    @ObservedObject private var l10n = L10n.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
                Text(FeatureStrings.cameraPreview(l10n.language).permName)
                Spacer()
                Text(l10n.s.permissionMissing)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Button(l10n.s.permissionOpenSettings) {
                Permissions.shared.openCameraSettings()
            }
            .controlSize(.small)
        }
    }
}
