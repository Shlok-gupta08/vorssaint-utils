// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import SwiftUI

/// Backup, cross-version migration, permission reset, and self-uninstall.
/// Automatically snapshots preferences on version upgrades and reinstalls so
/// moving between versions or Release/Developer builds never loses settings.
struct AdvancedSettings: View {
    @ObservedObject private var l10n = L10n.shared
    @State private var showClearConfirm = false
    @State private var showUninstallConfirm = false
    @State private var uninstallFailed = false
    @State private var uninstallFailedBody = ""
    @State private var working = false
    @State private var cleared: Bool?
    @State private var exported: Bool?
    @State private var snapshotSaved = false
    @State private var importFailed = false
    @State private var pendingImport: [String: Any]?
    @State private var pendingImportLabel = ""
    @State private var showImportConfirm = false
    @State private var snapshots: [SettingsBackup.Snapshot] = []
    @State private var hasSiblingSettings = false

    private var backup: BackupFeatureStrings {
        FeatureStrings.backup(l10n.language)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                automaticBackupsCard
                manualBackupCard
                maintenanceCard
            }
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
            .padding(22)
        }
        .onAppear { refreshBackups() }
        .alert(l10n.s.advancedClearConfirmTitle, isPresented: $showClearConfirm) {
            Button(l10n.s.uninstallerCancel, role: .cancel) {}
            Button(l10n.s.advancedClearButton, role: .destructive) {
                working = true
                cleared = nil
                SelfUninstall.clearPermissions { succeeded in
                    working = false
                    cleared = succeeded
                }
            }
        } message: {
            Text(l10n.s.advancedClearConfirmBody)
        }
        .alert(l10n.s.advancedUninstallConfirmTitle, isPresented: $showUninstallConfirm) {
            Button(l10n.s.uninstallerCancel, role: .cancel) {}
            Button(l10n.s.advancedUninstallButton, role: .destructive) {
                working = true
                SelfUninstall.uninstallCompletely { body in
                    working = false
                    uninstallFailedBody = body
                    uninstallFailed = true
                }
            }
        } message: {
            Text(l10n.s.advancedUninstallConfirmBody)
        }
        .alert(l10n.s.advancedUninstallFailedTitle, isPresented: $uninstallFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(uninstallFailedBody)
        }
        .alert(backup.importConfirmTitle, isPresented: $showImportConfirm) {
            Button(l10n.s.uninstallerCancel, role: .cancel) {
                pendingImport = nil
                pendingImportLabel = ""
            }
            Button(backup.importAction) {
                if let settings = pendingImport {
                    pendingImport = nil
                    pendingImportLabel = ""
                    SettingsBackup.applyAndRelaunch(settings: settings)
                }
            }
        } message: {
            let note = SettingsBackupSupport.omitsDynamicIslandSettings(pendingImport ?? [:])
                ? backup.importMissingIslandBody
                : backup.importConfirmBody
            Text(pendingImportLabel.isEmpty ? note : "\(pendingImportLabel)\n\n\(note)")
        }
    }

    private var automaticBackupsCard: some View {
        SettingsCard(title: "Automatic Backups & Cross-Version Migration") {
            Text("Vorssaint automatically snapshots your settings before every upgrade or reinstall and supports restoring backups from any version (older, newer, or raw preference files).")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Button {
                    snapshotSaved = SettingsBackup.saveAutomaticSnapshot(tag: "manual")
                    refreshBackups()
                } label: {
                    Label("Save Snapshot Now", systemImage: "clock.arrow.circlepath")
                }
                .buttonStyle(.borderedProminent)

                if hasSiblingSettings {
                    let siblingName = AppInfo.isDeveloperBuild ? "Release Vorssaint" : "Vorssaint (Developer)"
                    Button {
                        if let settings = SettingsBackup.readSiblingBuildSettings() {
                            pendingImport = settings
                            pendingImportLabel = "Importing settings from \(siblingName)."
                            showImportConfirm = true
                        }
                    } label: {
                        Label("Import from \(siblingName)", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(.bordered)
                }
            }

            if snapshotSaved {
                Label("Snapshot saved to ~/Library/Application Support/Vorssaint/Backups", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }

            if !snapshots.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("Saved Snapshots")
                        .font(.subheadline.weight(.medium))
                    ForEach(snapshots.prefix(5)) { snapshot in
                        HStack(spacing: 10) {
                            Image(systemName: "doc.badge.clock")
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 18)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(snapshot.name)
                                    .font(.callout.weight(.medium))
                                Text(snapshot.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Restore…") {
                                importFailed = false
                                if let settings = SettingsBackup.readSettings(at: snapshot.url) {
                                    pendingImport = settings
                                    pendingImportLabel = "Restoring \(snapshot.name)."
                                    showImportConfirm = true
                                } else {
                                    importFailed = true
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    private var manualBackupCard: some View {
        SettingsCard(title: backup.title) {
            Text(backup.description)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button {
                    importFailed = false
                    exported = SettingsBackup.runExportPanel()
                } label: {
                    Label(backup.exportButton, systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)

                Button {
                    exported = nil
                    importFailed = false
                    guard let url = SettingsBackup.runImportPanel() else { return }
                    if let settings = SettingsBackup.readSettings(at: url) {
                        pendingImport = settings
                        pendingImportLabel = "Importing from \(url.lastPathComponent)."
                        showImportConfirm = true
                    } else {
                        importFailed = true
                    }
                } label: {
                    Label(backup.importButton, systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
            }
            if exported == true {
                Label(backup.exported, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            } else if exported == false {
                Text(backup.exportFailed)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if importFailed {
                Text(backup.invalidFile)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var maintenanceCard: some View {
        SettingsCard(title: "Reset & Uninstall") {
            SettingsRow(
                symbol: "lock.slash",
                title: l10n.s.advancedResetSection,
                caption: l10n.s.advancedResetDescription
            ) {
                Button(role: .destructive) {
                    showClearConfirm = true
                } label: {
                    Text(l10n.s.advancedClearButton)
                }
                .buttonStyle(.bordered)
                .disabled(working)
            }
            if cleared == true {
                Label(l10n.s.advancedCleared, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            } else if cleared == false {
                Text(l10n.s.advancedClearFailed)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Divider()

            SettingsRow(
                symbol: "trash",
                title: l10n.s.advancedUninstallSection,
                caption: l10n.s.advancedUninstallDescription
            ) {
                Button(role: .destructive) {
                    showUninstallConfirm = true
                } label: {
                    Text(l10n.s.advancedUninstallButton)
                }
                .buttonStyle(.bordered)
                .disabled(working)
            }
        }
    }

    private func refreshBackups() {
        snapshots = SettingsBackup.availableSnapshots()
        hasSiblingSettings = SettingsBackup.hasSiblingBuildSettings()
    }
}
