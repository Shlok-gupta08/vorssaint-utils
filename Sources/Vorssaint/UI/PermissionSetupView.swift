// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import SwiftUI

struct PermissionSetupCard: View {
    var requestedPermissions: [AppPermission]? = nil
    @State private var showingSetup = false

    private var requested: [AppPermission] {
        if let requestedPermissions { return requestedPermissions }
        var needed = Set(AppFeature.allCases.filter(\.isAvailable).flatMap(\.permissions))
        if UserDefaults.standard.bool(forKey: DefaultsKey.notchFaceUnlockEnabled) { needed.insert(.camera) }
        return AppPermission.allCases.filter { needed.contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Guided Permission Setup", systemImage: "checklist")
                .font(.headline)
            Text("Configure access for your installed features in one place. Existing grants are skipped and unfinished setup can resume after a relaunch.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Set Up Permissions…") { showingSetup = true }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(isPresented: $showingSetup) { PermissionSetupSheet(requested: requested) }
    }
}

private struct PermissionSetupSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var permissions = Permissions.shared
    @ObservedObject private var l10n = L10n.shared
    @StateObject private var setup = PermissionSetupCoordinator()
    @State private var selected: Set<AppPermission>
    private var hub: FeatureHubStrings { FeatureStrings.hub(l10n.language) }

    init(requested: [AppPermission]) { _selected = State(initialValue: Set(requested)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Permission Setup", systemImage: "lock.shield")
                .font(.title2.bold())
            Text("macOS requires separate approvals for protected access. This guide handles the requests in order and takes you directly to settings when a system toggle is required. An administrator password cannot grant every privacy permission.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if setup.phase == .idle {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(AppPermission.allCases, id: \.self) { permission in
                            Toggle(isOn: Binding(get: { selected.contains(permission) }, set: { value in
                                if value { selected.insert(permission) } else { selected.remove(permission) }
                            })) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Label(permission.name(hub), systemImage: permission.symbolName)
                                    Text(permission.explainer(hub)).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .toggleStyle(.checkbox)
                        }
                    }.padding(2)
                }
                Text("Only the checked permissions will be requested. Folder access and music-player automation remain specific to the folder or app you use.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if setup.phase == .finished {
                Spacer()
                Label("Setup finished", systemImage: "checkmark.circle")
                    .font(.headline)
                Text(setup.plan.skipped.isEmpty
                     ? "The requested grants have been verified. You can manage them anytime in Features & Permissions."
                     : "\(setup.plan.skipped.count) permissions were skipped or left for first use. They have not been marked as granted. Everything else is ready.")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
            } else if let permission = setup.current {
                Spacer()
                Label(permission.name(hub), systemImage: permission.symbolName)
                    .font(.title3.weight(.semibold))
                Text(permission.explainer(hub)).font(.callout).foregroundStyle(.secondary)
                Text("\(setup.plan.pending.count) permissions remaining")
                    .font(.caption).foregroundStyle(.secondary)
                if setup.phase == .requesting {
                    ProgressView("Waiting for the macOS permission response…")
                } else {
                    Text(setup.message).font(.callout).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button(permission == .filesAndFolders ? "Choose Folder…" : "Open System Settings") { setup.openSettings() }
                            .buttonStyle(.borderedProminent)
                        Button("Check Again") { permissions.refresh(); setup.recheck() }
                        Button("Skip for Now") { setup.skip() }
                    }
                }
                Spacer()
            }
            Divider()
            HStack {
                Button(setup.phase == .finished ? "Done" : "Close & Resume Later") { dismiss() }
                Spacer()
                if setup.phase == .idle {
                    if setup.canResume {
                        Button("Resume Unfinished Setup") { setup.start(Array(selected), resume: true) }
                    }
                    Button("Set Up Selected") { setup.start(Array(selected)) }
                        .buttonStyle(.borderedProminent).disabled(selected.isEmpty)
                }
            }
        }
        .padding(24)
        .frame(width: 580, height: 590)
        .onAppear { permissions.refresh() }
        .onDisappear { setup.pause() }
    }
}
