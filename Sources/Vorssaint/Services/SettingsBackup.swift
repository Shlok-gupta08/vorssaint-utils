// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import UniformTypeIdentifiers

/// Settings backup & cross-version migration:
/// - Writes portable XML plist backups (manual or automatic pre-upgrade snapshots).
/// - Automatically backs up settings whenever the app version changes or on clean quit.
/// - Automatically restores backed-up settings (or migrates from a sibling Release/Dev
///   Vorssaint build) on a fresh reinstall so upgrades never lose configuration.
/// - Supports cross-version imports from older backups, newer backups, and raw macOS plists.
enum SettingsBackup {
    struct Snapshot: Identifiable, Equatable {
        let url: URL
        let appVersion: String
        let date: Date
        let name: String
        var id: URL { url }
    }

    static var autoBackupDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support
            .appendingPathComponent("Vorssaint", isDirectory: true)
            .appendingPathComponent("Backups", isDirectory: true)
    }

    static var latestAutoBackupURL: URL {
        autoBackupDirectory.appendingPathComponent("latest-auto-backup.plist")
    }

    static var siblingBundleIdentifier: String {
        AppInfo.isDeveloperBuild ? "com.vorssaint.utils" : "com.vorssaint.utils.dev"
    }

    /// Runs synchronously on startup (right after `Defaults.register()`) BEFORE
    /// services spin up:
    /// 1. On a fresh reinstall / empty preferences, automatically restores the
    ///    latest auto-backup snapshot (or migrates from the sibling build).
    /// 2. On any version change (upgrade or downgrade), writes a version-stamped
    ///    automatic backup before the new version modifies preferences.
    static func performLaunchMigrationAndAutoBackup() {
        let defaults = UserDefaults.standard
        let currentVersion = AppInfo.version
        let previousVersion = defaults.string(forKey: DefaultsKey.lastLaunchedAppVersion)
        let hasExistingSetup = defaults.bool(forKey: DefaultsKey.hasOnboarded) || previousVersion != nil

        if !hasExistingSetup {
            // Fresh install or cleared defaults: automatically re-import prior settings.
            if let restored = readSettings(at: latestAutoBackupURL) ?? readSiblingBuildSettings() {
                applyWithoutRelaunch(settings: restored)
            }
        } else if let previousVersion, previousVersion != currentVersion {
            // Version changed (reinstall / upgrade): preserve a timestamped snapshot
            // labeled with the previous version before the new build touches defaults.
            saveAutomaticSnapshot(appVersion: previousVersion, tag: "pre-upgrade-\(previousVersion)")
        }

        defaults.set(currentVersion, forKey: DefaultsKey.lastLaunchedAppVersion)
        if defaults.bool(forKey: DefaultsKey.hasOnboarded) {
            saveLatestSnapshot(appVersion: currentVersion)
        }
    }

    /// Keeps `latest-auto-backup.plist` fresh on clean app termination so any
    /// reinstall or version jump immediately has the user's latest configuration.
    static func saveLatestSnapshotOnQuit() {
        guard UserDefaults.standard.bool(forKey: DefaultsKey.hasOnboarded) else { return }
        saveLatestSnapshot(appVersion: AppInfo.version)
    }

    @discardableResult
    static func saveAutomaticSnapshot(appVersion: String = AppInfo.version, tag: String = "snapshot") -> Bool {
        let defaults = UserDefaults.standard
        let payload = SettingsBackupSupport.payload(appVersion: appVersion) {
            defaults.object(forKey: $0)
        }
        guard let data = try? PropertyListSerialization.data(fromPropertyList: payload, format: .xml, options: 0) else {
            return false
        }
        let fm = FileManager.default
        let dir = autoBackupDirectory
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let safeTag = tag.replacingOccurrences(of: "/", with: "-")
        let stampedURL = dir.appendingPathComponent("vorssaint-\(safeTag)-\(formatter.string(from: Date())).plist")
        do {
            try data.write(to: stampedURL, options: .atomic)
            try data.write(to: latestAutoBackupURL, options: .atomic)
            pruneOldSnapshots(keeping: 12)
            return true
        } catch {
            return false
        }
    }

    private static func saveLatestSnapshot(appVersion: String) {
        let defaults = UserDefaults.standard
        let payload = SettingsBackupSupport.payload(appVersion: appVersion) {
            defaults.object(forKey: $0)
        }
        guard let data = try? PropertyListSerialization.data(fromPropertyList: payload, format: .xml, options: 0) else {
            return
        }
        let fm = FileManager.default
        try? fm.createDirectory(at: autoBackupDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? data.write(to: latestAutoBackupURL, options: .atomic)
    }

    private static func pruneOldSnapshots(keeping limit: Int) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: autoBackupDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let stamped = urls.filter { $0.lastPathComponent != latestAutoBackupURL.lastPathComponent && $0.pathExtension == "plist" }
            .sorted {
                let d0 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let d1 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return d0 > d1
            }
        guard stamped.count > limit else { return }
        for old in stamped.dropFirst(limit) {
            try? fm.removeItem(at: old)
        }
    }

    static func availableSnapshots() -> [Snapshot] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: autoBackupDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return urls.filter { $0.pathExtension == "plist" }
            .compactMap { url -> Snapshot? in
                guard let data = try? Data(contentsOf: url),
                      let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
                    return nil
                }
                let version = SettingsBackupSupport.backupAppVersion(from: dict) ?? "Legacy"
                let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
                let isLatest = url.lastPathComponent == latestAutoBackupURL.lastPathComponent
                let name = isLatest ? "Latest Auto-Backup (v\(version))" : "Snapshot v\(version)"
                return Snapshot(url: url, appVersion: version, date: date, name: name)
            }
            .sorted { $0.date > $1.date }
    }

    static func readSiblingBuildSettings() -> [String: Any]? {
        guard let sibling = UserDefaults(suiteName: siblingBundleIdentifier) else { return nil }
        let raw = sibling.dictionaryRepresentation()
        return SettingsBackupSupport.sanitizedRawDefaults(raw)
    }

    static func hasSiblingBuildSettings() -> Bool {
        readSiblingBuildSettings() != nil
    }

    /// Shows the save panel and writes the file. nil = user cancelled.
    @discardableResult
    static func runExportPanel() -> Bool? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Vorssaint-v\(AppInfo.version)-Settings.plist"
        panel.allowedContentTypes = [.propertyList]
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        ScratchpadService.shared.prepareForSettingsBackup()
        let defaults = UserDefaults.standard
        let payload = SettingsBackupSupport.payload(appVersion: AppInfo.version) {
            defaults.object(forKey: $0)
        }
        do {
            let data = try PropertyListSerialization.data(fromPropertyList: payload,
                                                          format: .xml,
                                                          options: 0)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Shows the open panel; nil = user cancelled.
    static func runImportPanel() -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.propertyList, .xml]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    /// Reads and validates a backup from ANY Vorssaint version (including
    /// versioned backup envelopes and raw macOS `com.vorssaint.utils*.plist`).
    static func readSettings(at url: URL) -> [String: Any]? {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing {
                url.stopAccessingSecurityScopedResource()
            }
        }
        var coordinatedData: Data?
        let coordinator = NSFileCoordinator()
        var error: NSError?
        coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &error) { readURL in
            coordinatedData = try? Data(contentsOf: readURL)
        }
        guard let data = coordinatedData ?? (try? Data(contentsOf: url)),
              let payload = try? PropertyListSerialization.propertyList(from: data,
                                                                        options: [],
                                                                        format: nil) as? [String: Any]
        else { return nil }
        return SettingsBackupSupport.sanitizedSettings(from: payload)
            ?? SettingsBackupSupport.sanitizedRawDefaults(payload)
    }

    /// Applies portable settings in-place before services launch (used during
    /// automatic fresh-reinstall migration).
    private static func applyWithoutRelaunch(settings: [String: Any]) {
        let defaults = UserDefaults.standard
        for (key, value) in settings {
            defaults.set(value, forKey: key)
        }
    }

    /// Saves a safety snapshot of current settings, clears exportable keys,
    /// writes the imported values (preserving machine-local paths), and relaunches.
    static func applyAndRelaunch(settings: [String: Any]) {
        saveAutomaticSnapshot(appVersion: AppInfo.version, tag: "before-import")
        ScratchpadService.shared.prepareForSettingsRestore()
        let defaults = UserDefaults.standard
        let localRecorderPresets = defaults.data(forKey: DefaultsKey.recorderEditorPresets)
        let localWatermark = defaults.string(forKey: DefaultsKey.screenshotWatermarkStyle)
        let localWatermarkPresets = defaults.string(forKey: DefaultsKey.screenshotWatermarkPresets)
        let carried = MouseExceptionScope.allCases.reduce(into: [String: [String]]()) { out, scope in
            out[scope.defaultsKey] = SettingsBackupSupport.pathIdentities(
                in: defaults.stringArray(forKey: scope.defaultsKey) ?? [])
        }
        let windowLayoutPaths = SettingsBackupSupport.pathIdentities(
            in: defaults.stringArray(forKey: DefaultsKey.windowLayoutIgnoredApps) ?? [])
        for key in SettingsBackupSupport.keysToClear(whenImporting: settings) {
            defaults.removeObject(forKey: key)
        }
        for (key, value) in settings {
            defaults.set(value, forKey: key)
        }
        if let restored = settings[DefaultsKey.recorderEditorPresets] as? Data {
            defaults.set(SettingsBackupSupport.preservingLocalPresetImages(
                restored: restored, local: localRecorderPresets), forKey: DefaultsKey.recorderEditorPresets)
        }
        defaults.set(SettingsBackupSupport.restoredScreenshotWatermark(
            restored: settings[DefaultsKey.screenshotWatermarkStyle] as? String,
            local: localWatermark), forKey: DefaultsKey.screenshotWatermarkStyle)
        defaults.set(SettingsBackupSupport.restoredScreenshotWatermarkPresets(
            restored: settings[DefaultsKey.screenshotWatermarkPresets] as? String,
            local: localWatermarkPresets), forKey: DefaultsKey.screenshotWatermarkPresets)
        for (key, paths) in carried where !paths.isEmpty {
            defaults.set(SettingsBackupSupport.restoredExceptionList(
                restored: defaults.stringArray(forKey: key) ?? [],
                carried: paths), forKey: key)
        }
        if !windowLayoutPaths.isEmpty {
            defaults.set(SettingsBackupSupport.restoredExceptionList(
                restored: defaults.stringArray(forKey: DefaultsKey.windowLayoutIgnoredApps) ?? [],
                carried: windowLayoutPaths), forKey: DefaultsKey.windowLayoutIgnoredApps)
        }
        defaults.set(AppInfo.version, forKey: DefaultsKey.lastLaunchedAppVersion)
        FeatureRuntime.shared.relaunchApp()
    }
}
