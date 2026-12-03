// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import SwiftUI

/// High-level sidebar groups for Vorssaint's redesigned Settings architecture.
enum SettingsWorkspaceGroup: Int, CaseIterable, Identifiable {
    case overview = 0
    case experience = 1
    case productivity = 2
    case system = 3

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .overview: return "Overview"
        case .experience: return "Experience"
        case .productivity: return "Productivity"
        case .system: return "System"
        }
    }

    var workspaces: [SettingsWorkspace] {
        SettingsWorkspace.allCases.filter { $0.group == self }
    }
}

/// One tab inside a multi-tool Settings workspace. Maps cleanly back to
/// `FeatureSettingsDestination` so Back/Forward history, Command Bar search,
/// and Dynamic Island deep-links stay 100% synchronized.
struct SettingsWorkspaceTab: Identifiable, Hashable {
    let id: String
    let title: String
    let icon: String
    let destination: FeatureSettingsDestination
    let sidebarFeature: AppFeature?

    init(id: String, title: String, icon: String,
         destination: FeatureSettingsDestination,
         sidebarFeature: AppFeature? = nil) {
        self.id = id
        self.title = title
        self.icon = icon
        self.destination = destination
        self.sidebarFeature = sidebarFeature
    }
}

/// Thirteen focused, purpose-driven Settings workspaces replacing the legacy
/// 70-row flat sidebar. Every underlying tool remains 1-click reachable inside
/// its workspace's top pill bar and instantly searchable via ⌘F.
enum SettingsWorkspace: String, CaseIterable, Identifiable {
    case home
    case features

    case dynamicIsland
    case lockScreen
    case aiVoice
    case sound
    case displayEnergy

    case captureTools
    case windowsDock
    case inputShortcuts
    case filesClipboard

    case appsSystem
    case general
    case about

    var id: String { rawValue }

    var group: SettingsWorkspaceGroup {
        switch self {
        case .home, .features:
            return .overview
        case .dynamicIsland, .lockScreen, .aiVoice, .sound, .displayEnergy:
            return .experience
        case .captureTools, .windowsDock, .inputShortcuts, .filesClipboard:
            return .productivity
        case .appsSystem, .general, .about:
            return .system
        }
    }

    var icon: String {
        switch self {
        case .home: return "house.fill"
        case .features: return "square.grid.2x2.fill"
        case .dynamicIsland: return "macbook"
        case .lockScreen: return "faceid"
        case .aiVoice: return "sparkles"
        case .sound: return "speaker.wave.2.fill"
        case .displayEnergy: return "bolt.fill"
        case .captureTools: return "camera.viewfinder"
        case .windowsDock: return "macwindow.on.rectangle"
        case .inputShortcuts: return "computermouse.fill"
        case .filesClipboard: return "folder.fill"
        case .appsSystem: return "shippingbox.fill"
        case .general: return "gearshape.fill"
        case .about: return "info.circle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .home: return Color(red: 0.34, green: 0.45, blue: 0.98)
        case .features: return Color(red: 0.62, green: 0.38, blue: 0.96)
        case .dynamicIsland: return Color(red: 0.24, green: 0.56, blue: 0.98)
        case .lockScreen: return Color(red: 0.16, green: 0.78, blue: 0.48)
        case .aiVoice: return Color(red: 0.58, green: 0.36, blue: 0.96)
        case .sound: return Color(red: 0.95, green: 0.30, blue: 0.52)
        case .displayEnergy: return Color(red: 0.98, green: 0.60, blue: 0.14)
        case .captureTools: return Color(red: 0.12, green: 0.72, blue: 0.68)
        case .windowsDock: return Color(red: 0.22, green: 0.54, blue: 0.96)
        case .inputShortcuts: return Color(red: 0.14, green: 0.68, blue: 0.88)
        case .filesClipboard: return Color(red: 0.36, green: 0.46, blue: 0.92)
        case .appsSystem: return Color(red: 0.20, green: 0.74, blue: 0.44)
        case .general: return Color(red: 0.50, green: 0.52, blue: 0.56)
        case .about: return Color(red: 0.32, green: 0.58, blue: 0.94)
        }
    }

    func title(strings s: Strings, language: AppLanguage) -> String {
        switch self {
        case .home: return "Home"
        case .features: return FeatureStrings.hub(language).pageTitle
        case .dynamicIsland: return FeatureStrings.notch(language).title
        case .lockScreen: return "Lock Screen & Face ID"
        case .aiVoice: return "AI & Voice"
        case .sound: return "Sound & Media"
        case .displayEnergy: return "Display & Energy"
        case .captureTools: return "Capture & Tools"
        case .windowsDock: return "Windows & Dock"
        case .inputShortcuts: return "Input & Shortcuts"
        case .filesClipboard: return "Files & Clipboard"
        case .appsSystem: return "Apps & System"
        case .general: return "General & Menu Bar"
        case .about: return "About"
        }
    }

    func subtitle(strings s: Strings, language: AppLanguage) -> String {
        switch self {
        case .home:
            return "Overview of active features, permissions, and quick shortcuts."
        case .features:
            return "Turn individual features on or off and review system permissions."
        case .dynamicIsland:
            return "Appearance, live activities, HUD alerts, pages, and notch controls."
        case .lockScreen:
            return "Convenience Face ID unlock, Lock Screen music & lyrics, and screen saver."
        case .aiVoice:
            return "AI agent usage & quotas, local speech dictation, and notch teleprompter."
        case .sound:
            return "Per-app volume mixer, audio output routing, microphone mute, and media rules."
        case .displayEnergy:
            return "Keep Awake, brightness & XDR boost, system monitor, fan control, and Bluetooth sleep."
        case .captureTools:
            return "Screenshots, screen recording, Command Bar, Radial Menu, quick utilities, and snippets."
        case .windowsDock:
            return "Window snapping & layouts, App Switcher, Dock previews, and quit protection."
        case .inputShortcuts:
            return "Mouse scrolling & acceleration, Super Key, keyboard debounce, and global hotkeys."
        case .filesClipboard:
            return "Clipboard history, file shelf, Finder enhancements, and Media Studio."
        case .appsSystem:
            return "App updates, Mac cleaner, Homebrew packages, uninstaller, processes, and ports."
        case .general:
            return "Startup, appearance, Liquid Glass, menu bar icon, and settings backup."
        case .about:
            return "Version info, release notes, updates, and community support."
        }
    }

    /// Tabs displayed in the workspace header bar. Single-view workspaces
    /// (Home, Features, Dynamic Island) manage their own internal chrome.
    func tabs(strings s: Strings, language: AppLanguage,
              isAvailable: (AppFeature) -> Bool) -> [SettingsWorkspaceTab] {
        let hub = FeatureStrings.hub(language)
        switch self {
        case .home, .features, .dynamicIsland, .lockScreen:
            return []

        case .aiVoice:
            var list: [SettingsWorkspaceTab] = []
            if isAvailable(.notchAgents) {
                list.append(.init(id: "agents", title: FeatureStrings.notchAgents(language).title,
                                  icon: "sparkles", destination: .init(.agents), sidebarFeature: .notchAgents))
            }
            if isAvailable(.dictation) {
                list.append(.init(id: "dictation", title: DictationStrings.localized(language).title,
                                  icon: "waveform", destination: .init(.dictation), sidebarFeature: .dictation))
            }
            if isAvailable(.teleprompter) {
                list.append(.init(id: "teleprompter", title: "Teleprompter",
                                  icon: "text.alignleft", destination: .init(.teleprompter), sidebarFeature: .teleprompter))
            }
            return list

        case .sound:
            var list: [SettingsWorkspaceTab] = []
            if isAvailable(.mixer) {
                list.append(.init(id: "mixer", title: AppFeature.mixer.hubTitle(s, hub: hub),
                                  icon: "slider.vertical.3",
                                  destination: .init(.general, sectionAnchor: .mixer), sidebarFeature: .mixer))
            }
            if isAvailable(.soundOutputSwitcher) || isAvailable(.audioPriority) {
                let anchor: SettingsSectionAnchor = isAvailable(.soundOutputSwitcher) ? .soundOutputSwitcher : .audioPriority
                let feat: AppFeature = isAvailable(.soundOutputSwitcher) ? .soundOutputSwitcher : .audioPriority
                list.append(.init(id: "audioRouting", title: "Audio Routing",
                                  icon: "airplayaudio",
                                  destination: .init(.general, sectionAnchor: anchor), sidebarFeature: feat))
            }
            if isAvailable(.micMute) {
                list.append(.init(id: "micMute", title: s.micMuteName,
                                  icon: "mic.slash",
                                  destination: .init(.quickTools, sectionAnchor: .micMute), sidebarFeature: .micMute))
            }
            if isAvailable(.musicBlock) {
                list.append(.init(id: "musicBlock", title: s.musicBlockTitle,
                                  icon: "music.note.slash",
                                  destination: .init(.general, sectionAnchor: .musicBlocking), sidebarFeature: .musicBlock))
            }
            return list

        case .displayEnergy:
            var list: [SettingsWorkspaceTab] = []
            if isAvailable(.keepAwake) {
                list.append(.init(id: "keepAwake", title: s.keepAwakeTitle,
                                  icon: "bolt.fill",
                                  destination: .init(.energy, sectionAnchor: .keepAwake), sidebarFeature: .keepAwake))
            }
            if isAvailable(.brightness) || isAvailable(.extraBrightness) {
                let anchor: SettingsSectionAnchor = isAvailable(.brightness) ? .brightness : .extraBrightness
                let feat: AppFeature = isAvailable(.brightness) ? .brightness : .extraBrightness
                list.append(.init(id: "displays", title: "Displays & Brightness",
                                  icon: "sun.max.fill",
                                  destination: .init(.energy, sectionAnchor: anchor), sidebarFeature: feat))
            }
            if FeatureVisibilitySupport.isPageVisible(.monitor, isAvailable: isAvailable) {
                list.append(.init(id: "monitor", title: s.tabMonitor,
                                  icon: "chart.line.uptrend.xyaxis",
                                  destination: .init(.monitor)))
            }
            if isAvailable(.bluetoothSleep) {
                list.append(.init(id: "bluetoothSleep", title: FeatureStrings.bluetoothSleep(language).pageTitle,
                                  icon: "dot.radiowaves.left.and.right",
                                  destination: .init(.energy, sectionAnchor: .bluetoothSleep), sidebarFeature: .bluetoothSleep))
            }
            return list

        case .captureTools:
            var list: [SettingsWorkspaceTab] = []
            if FeatureVisibilitySupport.isPageVisible(.screenshot, isAvailable: isAvailable) {
                list.append(.init(id: "screenshot", title: FeatureStrings.screenshot(language).screenCaptureTitle,
                                  icon: "camera.viewfinder", destination: .init(.screenshot)))
            }
            if isAvailable(.commandBar) {
                list.append(.init(id: "commandBar", title: FeatureStrings.commandBar(language).pageTitle,
                                  icon: "command", destination: .init(.commandBar), sidebarFeature: .commandBar))
            }
            if isAvailable(.radialMenu) {
                list.append(.init(id: "radialMenu", title: FeatureStrings.radialMenu(language).pageTitle,
                                  icon: "circle.grid.cross", destination: .init(.radialMenu), sidebarFeature: .radialMenu))
            }
            let nonMicQuickTools: [AppFeature] = [.quickLauncher, .quickToggles, .cameraPreview, .wallpaper, .scratchpad, .cleaningMode]
            if nonMicQuickTools.contains(where: isAvailable) {
                list.append(.init(id: "quickTools", title: s.quickToolsTab,
                                  icon: "wand.and.rays", destination: .init(.quickTools)))
            }
            if isAvailable(.textSnippets) {
                list.append(.init(id: "textSnippets", title: FeatureStrings.snippets(language).pageTitle,
                                  icon: "text.append", destination: .init(.textSnippets), sidebarFeature: .textSnippets))
            }
            if isAvailable(.urlCleaner) {
                list.append(.init(id: "urlCleaner", title: s.urlCleanerName,
                                  icon: "link", destination: .init(.urlCleaner), sidebarFeature: .urlCleaner))
            }
            return list

        case .windowsDock:
            var list: [SettingsWorkspaceTab] = []
            if FeatureVisibilitySupport.isPageVisible(.windowLayout, isAvailable: isAvailable) {
                list.append(.init(id: "windowLayout", title: FeatureStrings.windowLayout(language).title,
                                  icon: "rectangle.3.group", destination: .init(.windowLayout)))
            }
            if isAvailable(.switcher) {
                list.append(.init(id: "switcher", title: s.tabSwitcher,
                                  icon: "rectangle.on.rectangle",
                                  destination: .init(.switcher, sectionAnchor: .switcher), sidebarFeature: .switcher))
            }
            if FeatureVisibilitySupport.isPageVisible(.dock, isAvailable: isAvailable) {
                list.append(.init(id: "dock", title: FeatureStrings.settingsPages(language).dockTitle,
                                  icon: "dock.rectangle", destination: .init(.dock)))
            }
            if isAvailable(.autoQuit) {
                list.append(.init(id: "autoQuit", title: s.autoQuitName,
                                  icon: "xmark.rectangle", destination: .init(.autoQuit), sidebarFeature: .autoQuit))
            }
            if isAvailable(.quitWindowProtection) {
                list.append(.init(id: "quitProtection", title: FeatureStrings.quitProtection(language).name,
                                  icon: "shield.lefthalf.filled", destination: .init(.quitProtection), sidebarFeature: .quitWindowProtection))
            }
            return list

        case .inputShortcuts:
            var list: [SettingsWorkspaceTab] = []
            if FeatureVisibilitySupport.isPageVisible(.mouse, isAvailable: isAvailable) {
                list.append(.init(id: "mouse", title: s.tabMouse,
                                  icon: "computermouse", destination: .init(.mouse)))
            }
            list.append(.init(id: "shortcuts", title: s.shortcutsPageTitle,
                              icon: "command", destination: .init(.shortcuts)))
            if isAvailable(.superKey) {
                list.append(.init(id: "superKey", title: FeatureStrings.superKey(language).pageTitle,
                                  icon: "capslock.fill", destination: .init(.superKey), sidebarFeature: .superKey))
            }
            if isAvailable(.keyboardDebounce) {
                list.append(.init(id: "keyDebounce", title: s.keyDebounceName,
                                  icon: "keyboard", destination: .init(.keyDebounce), sidebarFeature: .keyboardDebounce))
            }
            return list

        case .filesClipboard:
            var list: [SettingsWorkspaceTab] = []
            if FeatureVisibilitySupport.isPageVisible(.clipboard, isAvailable: isAvailable) {
                list.append(.init(id: "clipboard", title: FeatureStrings.clipboard(language).title,
                                  icon: "doc.on.clipboard", destination: .init(.clipboard)))
            }
            if isAvailable(.shelf) {
                list.append(.init(id: "shelf", title: s.shelfName,
                                  icon: "tray.full", destination: .init(.shelf), sidebarFeature: .shelf))
            }
            if FeatureVisibilitySupport.isPageVisible(.cutPaste, isAvailable: isAvailable) {
                list.append(.init(id: "cutPaste", title: FeatureStrings.finderRename(language).pageTitle,
                                  icon: "filemenu.and.selection", destination: .init(.cutPaste)))
            }
            if isAvailable(.mediaTools) {
                list.append(.init(id: "media", title: s.mediaName,
                                  icon: "photo.on.rectangle.angled", destination: .init(.media), sidebarFeature: .mediaTools))
            }
            return list

        case .appsSystem:
            var list: [SettingsWorkspaceTab] = []
            if isAvailable(.appUpdates) {
                list.append(.init(id: "appUpdates", title: FeatureStrings.appUpdates(language).pageTitle,
                                  icon: "arrow.down.app", destination: .init(.appUpdates), sidebarFeature: .appUpdates))
            }
            if isAvailable(.cleaner) {
                list.append(.init(id: "cleaner", title: s.cleanerName,
                                  icon: "sparkles", destination: .init(.cleaner), sidebarFeature: .cleaner))
            }
            if isAvailable(.homebrew) {
                list.append(.init(id: "homebrew", title: s.homebrewName,
                                  icon: "shippingbox", destination: .init(.homebrew), sidebarFeature: .homebrew))
            }
            if isAvailable(.uninstaller) {
                list.append(.init(id: "uninstaller", title: s.uninstallerName,
                                  icon: "trash", destination: .init(.uninstaller), sidebarFeature: .uninstaller))
            }
            if isAvailable(.killProcess) {
                list.append(.init(id: "killProcess", title: FeatureStrings.killProcess(language).pageTitle,
                                  icon: "xmark.octagon", destination: .init(.killProcess), sidebarFeature: .killProcess))
            }
            if isAvailable(.portManager) {
                list.append(.init(id: "portManager", title: FeatureStrings.portManager(language).title,
                                  icon: "network", destination: .init(.portManager), sidebarFeature: .portManager))
            }
            return list

        case .general:
            return [
                .init(id: "general", title: s.tabGeneral, icon: "gearshape", destination: .init(.general)),
                .init(id: "menuBar", title: s.menuBarSection, icon: "menubar.rectangle",
                      destination: .init(.general, sectionAnchor: .panelConfiguration)),
                .init(id: "advanced", title: "Backup & Reset", icon: "externaldrive.badge.timemachine",
                      destination: .init(.advanced)),
            ]

        case .about:
            return [
                .init(id: "about", title: s.tabAbout, icon: "info.circle", destination: .init(.about)),
                .init(id: "releaseNotes", title: s.tabReleaseNotes, icon: "sparkles", destination: .init(.releaseNotes)),
                .init(id: "support", title: s.tabSupport, icon: "heart.fill", destination: .init(.support)),
            ]
        }
    }

    func isVisible(strings s: Strings, language: AppLanguage,
                   isAvailable: (AppFeature) -> Bool) -> Bool {
        switch self {
        case .home, .features, .lockScreen, .general, .about:
            return true
        case .dynamicIsland:
            return FeatureVisibilitySupport.isPageVisible(.notch, isAvailable: isAvailable)
        default:
            return !tabs(strings: s, language: language, isAvailable: isAvailable).isEmpty
        }
    }

    func defaultDestination(strings s: Strings, language: AppLanguage,
                            isAvailable: (AppFeature) -> Bool) -> FeatureSettingsDestination {
        switch self {
        case .home: return .init(.home)
        case .features: return .init(.features)
        case .dynamicIsland: return .init(.notch)
        case .lockScreen: return .init(.lockScreen)
        default:
            return tabs(strings: s, language: language, isAvailable: isAvailable).first?.destination
                ?? .init(.home)
        }
    }

    /// Maps ANY `FeatureSettingsDestination` (including deep-links from Command Bar,
    /// Search, Dynamic Island, and Menu Bar) to its owning workspace.
    static func workspace(for destination: FeatureSettingsDestination) -> SettingsWorkspace {
        switch destination.page {
        case .home:
            return .home
        case .features:
            return .features
        case .notch:
            return .dynamicIsland
        case .lockScreen:
            return .lockScreen
        case .agents, .dictation, .teleprompter:
            return .aiVoice
        case .general:
            switch destination.sectionAnchor {
            case .mixer, .soundOutputSwitcher, .audioPriority, .musicBlocking:
                return .sound
            default:
                return .general
            }
        case .quickTools:
            return destination.sectionAnchor == .micMute ? .sound : .captureTools
        case .energy, .monitor:
            return .displayEnergy
        case .screenshot, .commandBar, .radialMenu, .textSnippets, .urlCleaner:
            return .captureTools
        case .windowLayout, .switcher, .dock, .autoQuit, .quitProtection:
            return .windowsDock
        case .mouse, .shortcuts, .superKey, .keyDebounce:
            return .inputShortcuts
        case .clipboard, .shelf, .cutPaste, .media:
            return .filesClipboard
        case .appUpdates, .cleaner, .homebrew, .uninstaller, .killProcess, .portManager:
            return .appsSystem
        case .advanced:
            return .general
        case .about, .releaseNotes, .support:
            return .about
        }
    }

    /// Resolves which tab inside this workspace corresponds to `destination`.
    func activeTab(for destination: FeatureSettingsDestination,
                   in availableTabs: [SettingsWorkspaceTab]) -> SettingsWorkspaceTab? {
        guard !availableTabs.isEmpty else { return nil }
        if let exact = availableTabs.first(where: { $0.destination == destination }) {
            return exact
        }
        // Combined tabs (Audio Routing = soundOutputSwitcher + audioPriority;
        // Displays & Brightness = brightness + extraBrightness).
        if self == .sound,
           destination.sectionAnchor == .soundOutputSwitcher || destination.sectionAnchor == .audioPriority,
           let routing = availableTabs.first(where: { $0.id == "audioRouting" }) {
            return routing
        }
        if self == .displayEnergy,
           destination.sectionAnchor == .brightness || destination.sectionAnchor == .extraBrightness,
           let displays = availableTabs.first(where: { $0.id == "displays" }) {
            return displays
        }
        if let pageMatch = availableTabs.first(where: { $0.destination.page == destination.page }) {
            return pageMatch
        }
        return availableTabs.first
    }
}
