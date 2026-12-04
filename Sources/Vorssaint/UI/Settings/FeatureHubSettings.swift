// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import SwiftUI

/// The Features hub. One switch per feature, grouped in plain language: off
/// means the feature disappears from the whole app (Settings, panel, menu
/// bar, shortcuts) and costs nothing; its configuration is kept for its
/// return. The Permissions tab is the transparency portal: what each system
/// permission does, which features use it right now, and a gentle nudge when
/// one is granted with nothing using it.
struct FeatureHubSettings: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var features = FeatureRuntime.shared
    @ObservedObject private var router = SettingsRouter.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var tab: Tab = .features
    @State private var installFilter: InstallFilter = .all
    @State private var searchQuery = ""
    @FocusState private var searchFocused: Bool
    @State private var confirmingPreset: FeaturePreset?
    /// Tracks the feature-target request currently being revealed, so a
    /// delayed retry from an older request cannot act after a newer one has
    /// already taken over (same convention as `SettingsSectionFocusModifier`).
    @State private var revealID = UUID()
    /// The row briefly tinted after a search or Command Bar selection lands
    /// on it, mirroring the section highlight `SettingsSectionFocusModifier`
    /// gives an ordinary page anchor.
    @State private var highlightedFeature: AppFeature?
    @State private var expandedGroups = Set(FeatureGroup.allCases)
    @State private var islandExtensionsExpanded = true
    /// Installed switches never once turned on, read when the page appears
    /// and after every install change rather than on every redraw.
    @State private var neverUsed: [AppFeature] = []
    /// The batch just uninstalled from that card, kept for its Undo.
    @State private var recentlyUninstalled: [AppFeature] = []

    /// Below this, the offer would be more to read than it saves.
    private static let neverUsedMinimum = 3

    private enum Tab: Hashable { case features, permissions }

    private enum InstallFilter: String, CaseIterable, Identifiable {
        case all
        case installed
        case notInstalled

        var id: String { rawValue }
    }

    private var hub: FeatureHubStrings { FeatureStrings.hub(l10n.language) }

    var body: some View {
        VStack(spacing: 0) {
            hubHeader
            Divider()
            ScrollViewReader { proxy in
                content
                    .onAppear {
                        refreshNeverUsed()
                        revealPendingFeatureTarget(using: proxy)
                    }
                    .onChange(of: router.requestID) { _, _ in revealPendingFeatureTarget(using: proxy) }
                    .onChange(of: features.revision) { _, _ in refreshNeverUsed() }
            }
        }
    }

    private var hubHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                SettingsSidebarIconTile(symbol: "square.grid.2x2.fill", tint: .purple, size: 32, symbolSize: 15)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(hub.pageTitle)
                            .font(.system(size: 18, weight: .bold))
                        Text("\(features.availableCount) / \(features.installableCount) installed")
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                    Text(tab == .features ? hub.intro : hub.permissionsIntro)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                if tab == .features {
                    Menu {
                        Menu(hub.presetsTitle) {
                            ForEach(FeaturePreset.allCases) { preset in
                                Button {
                                    confirmingPreset = preset
                                } label: {
                                    Label(presetName(preset), systemImage: preset.symbolName)
                                }
                            }
                        }
                        Divider()
                        Button(hub.installAllButton) {
                            FeatureRuntime.shared.setAllAvailable(true)
                        }
                        .disabled(features.availableCount == features.installableCount)
                        Button(hub.uninstallAllButton) {
                            FeatureRuntime.shared.setAllAvailable(false)
                        }
                        .disabled(features.availableCount == 0)
                    } label: {
                        Label("Presets & Bulk", systemImage: "slider.horizontal.3")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }

            HStack(spacing: 6) {
                hubTabPill(.features, title: hub.tabFeatures, icon: "square.grid.2x2")
                hubTabPill(.permissions, title: hub.tabPermissions, icon: "hand.raised")
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 18)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }

    private func hubTabPill(_ value: Tab, title: String, icon: String) -> some View {
        let selected = tab == value
        return Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                tab = value
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(selected ? Color.accentColor : Color.primary.opacity(0.75))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor.opacity(0.45) : Color.clear, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var content: some View {
        // The lazy stack has to be the scroll view's own content (issue
        // #2270). Nested in a plain stack, it resized that stack each time a
        // card came into view: scrolling stalled for up to a second, and the
        // layout could keep redoing itself until Settings froze.
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                // The restart notice comes first, whichever tab is open:
                // uninstalling anything makes it impossible to miss.
                if features.needsRestartToUnload {
                    restartCard
                }
                if tab == .features {
                    filterAndSearchToolbar
                    neverUsedCard
                    if isFilteringOrSearching {
                        filteredFeatureResults
                    } else {
                        dynamicIslandCard
                        ForEach(FeatureGroup.allCases.filter { $0 != .dynamicIsland }, id: \.self) { group in
                            groupCard(group)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(hub.footerNote)
                            Text(hub.energyHelp)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    SettingsCard { PermissionSetupCard() }
                    SettingsCard {
                        PermissionsPortalSections(hub: hub)
                    }
                }
            }
            .frame(maxWidth: 780)
            .frame(maxWidth: .infinity)
            .padding(22)
        }
        .alert(confirmingPreset.map { presetName($0) } ?? "",
               isPresented: Binding(get: { confirmingPreset != nil },
                                    set: { if !$0 { confirmingPreset = nil } }),
               presenting: confirmingPreset) { preset in
            Button(hub.presetConfirmApply) {
                withAnimation(.easeOut(duration: 0.22)) {
                    FeatureRuntime.shared.apply(preset)
                }
            }
            Button(hub.presetConfirmCancel, role: .cancel) {}
        } message: { preset in
            Text(String(format: hub.presetConfirmFormat, presetName(preset)))
        }
    }

    /// Consumes a pending Feature Hub target: switches off the Permissions
    /// tab if needed and scrolls the requested row into view. Retried once
    /// after the first run-loop turn, the same allowance
    /// `SettingsSectionFocusModifier` gives a freshly installed Form to
    /// register its row identities.
    private func revealPendingFeatureTarget(using proxy: ScrollViewProxy) {
        guard let request = router.pendingFeatureTarget else { return }
        router.consumeFeatureTarget(id: request.id)
        revealID = request.id
        if tab == .permissions { tab = .features }
        if installFilter != .all { installFilter = .all }
        if !searchQuery.isEmpty { searchQuery = "" }
        if request.feature.group == .dynamicIsland {
            if request.feature != .notch { islandExtensionsExpanded = true }
        } else {
            expandedGroups.insert(request.feature.group)
        }
        DispatchQueue.main.async {
            guard self.revealID == request.id else { return }
            proxy.scrollTo(request.feature.group, anchor: .top)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                guard self.revealID == request.id else { return }
                reveal(request.feature, using: proxy)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    guard self.revealID == request.id else { return }
                    reveal(request.feature, using: proxy)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    guard self.revealID == request.id else { return }
                    clearHighlight()
                }
            }
        }
    }

    private func reveal(_ feature: AppFeature, using proxy: ScrollViewProxy) {
        if reduceMotion {
            proxy.scrollTo(feature, anchor: .center)
            highlightedFeature = feature
        } else {
            withAnimation(.easeInOut(duration: 0.3)) {
                proxy.scrollTo(feature, anchor: .center)
                highlightedFeature = feature
            }
        }
    }

    private func clearHighlight() {
        if reduceMotion {
            highlightedFeature = nil
        } else {
            withAnimation(.easeOut(duration: 0.25)) {
                highlightedFeature = nil
            }
        }
    }

    private var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var searchTokens: [String] {
        trimmedSearchQuery
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
    }

    private var isSearching: Bool { !searchTokens.isEmpty }
    private var isFilteringOrSearching: Bool { isSearching || installFilter != .all }

    private var installedTotalCount: Int {
        AppFeature.allCases.filter(\.isAvailable).count
    }

    private var notInstalledTotalCount: Int {
        AppFeature.allCases.count - installedTotalCount
    }

    private func matchesInstallFilter(_ feature: AppFeature) -> Bool {
        switch installFilter {
        case .all: return true
        case .installed: return feature.isAvailable
        case .notInstalled: return !feature.isAvailable
        }
    }

    private func matchingFeatures(in group: FeatureGroup) -> [AppFeature] {
        let tokens = searchTokens
        let members = AppFeature.features(in: group).filter(matchesInstallFilter)
        guard !tokens.isEmpty else { return members }
        let groupName = groupTitle(group)
        let s = l10n.s
        return members.filter { feature in
            let title = feature.hubTitle(s, hub: hub)
            let desc = feature.hubDescription(hub)
            let raw = feature.rawValue
            return tokens.allSatisfy { token in
                title.localizedStandardContains(token)
                    || desc.localizedStandardContains(token)
                    || groupName.localizedStandardContains(token)
                    || raw.localizedStandardContains(token)
            }
        }
    }

    private var totalMatchingFeatureCount: Int {
        FeatureGroup.allCases.reduce(0) { $0 + matchingFeatures(in: $1).count }
    }

    private var filterAndSearchToolbar: some View {
        VStack(alignment: .leading, spacing: 10) {
            featureSearchBar
            HStack(spacing: 8) {
                filterPill(.all,
                           title: "All",
                           count: AppFeature.allCases.count,
                           dotColor: nil)
                filterPill(.installed,
                           title: "Installed",
                           count: installedTotalCount,
                           dotColor: PanelMetricColor.green(for: colorScheme))
                filterPill(.notInstalled,
                           title: "Not Installed",
                           count: notInstalledTotalCount,
                           dotColor: Color.secondary.opacity(0.55))
                Spacer(minLength: 8)
                InstalledShareBar(installed: features.availableCount, total: features.installableCount)
                    .controlSize(.small)
                    .frame(width: 96)
            }
        }
    }

    private func filterPill(_ filter: InstallFilter, title: String, count: Int, dotColor: Color?) -> some View {
        let selected = installFilter == filter
        return Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                installFilter = filter
            }
        } label: {
            HStack(spacing: 6) {
                if let dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                }
                Text(title)
                    .font(.system(size: 12, weight: selected ? .semibold : .medium))
                Text("\(count)")
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(selected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06),
                                in: Capsule())
            }
            .foregroundStyle(selected ? Color.accentColor : .primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(selected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.05),
                        in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(selected ? Color.accentColor.opacity(0.5) : Color.clear, lineWidth: 1)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var featureSearchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)

            TextField("Search features by name, category, or keyword…", text: $searchQuery)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .accessibilityLabel("Search features")

            if isSearching {
                let count = totalMatchingFeatureCount
                Text(count == 1 ? "1 match" : "\(count) matches")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.12), in: Capsule())

                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                        searchQuery = ""
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.secondary.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(searchFocused ? Color.accentColor.opacity(0.65) : Color.secondary.opacity(0.18), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var filteredFeatureResults: some View {
        let matchedGroups: [(group: FeatureGroup, features: [AppFeature])] = FeatureGroup.allCases.compactMap { group in
            let matches = matchingFeatures(in: group)
            return matches.isEmpty ? nil : (group, matches)
        }

        if matchedGroups.isEmpty {
            SettingsCard {
                VStack(spacing: 10) {
                    Image(systemName: isSearching ? "magnifyingglass" : "checkmark.seal")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.secondary)
                    if isSearching {
                        Text("No features matching \"\(trimmedSearchQuery)\"")
                            .font(.headline)
                        Text("Try a different search term or switch the filter back to All.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 360)
                    } else if installFilter == .installed {
                        Text("No features installed yet")
                            .font(.headline)
                        Text("Switch to Not Installed or choose a preset from Presets & Bulk to enable features.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 360)
                    } else {
                        Text("All available features are installed")
                            .font(.headline)
                        Text("Nothing is left uninstalled right now.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        if isSearching {
                            Button("Clear Search") { searchQuery = "" }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                        if installFilter != .all {
                            Button("Show All Features") { installFilter = .all }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                        }
                    }
                    .padding(.top, 2)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
            }
        } else {
            ForEach(matchedGroups, id: \.group) { entry in
                let installed = entry.features.filter(\.isAvailable).count
                SettingsCard {
                    groupHeader(entry.group, installed: installed, total: entry.features.count)
                    VStack(spacing: 0) {
                        ForEach(entry.features, id: \.self) { feature in
                            FeatureHubRow(
                                feature: feature,
                                hub: hub,
                                isHighlighted: highlightedFeature == feature
                            )
                            .id(feature)
                            if feature != entry.features.last {
                                Divider().padding(.leading, 48)
                            }
                        }
                    }
                }
                .id(entry.group)
            }
        }
    }

    private var restartCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.clockwise.circle.fill")
                .font(.system(size: 22))
                .foregroundStyle(Color.accentColor)
            Text(hub.restartNote)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            Button(hub.restartButton) {
                FeatureRuntime.shared.relaunchApp()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(14)
        .background(Color.accentColor.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    /// Installed switches that were never once turned on, offered as one
    /// compact strip. Keep ends it for these features, and Undo puts back
    /// exactly what left.
    @ViewBuilder
    private var neverUsedCard: some View {
        if !recentlyUninstalled.isEmpty {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
                Text(hub.footerNote)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 12)
                Button(l10n.s.menuUndo, action: undoNeverUsedUninstall)
                    .controlSize(.small)
            }
            .padding(12)
            .background(Color.primary.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else if neverUsed.count >= Self.neverUsedMinimum, !isSearching {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "sparkles")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(neverUsed.count) installed features have never been turned on")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text(neverUsed.prefix(4).map { $0.hubTitle(l10n.s, hub: hub) }.joined(separator: ", ")
                         + (neverUsed.count > 4 ? " +\(neverUsed.count - 4) more" : ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button(hub.neverUsedKeep, action: keepNeverUsed)
                    .controlSize(.small)
                Button(hub.neverUsedUninstall, action: uninstallNeverUsed)
                    .controlSize(.small)
            }
            .padding(12)
            .background(Color.orange.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.22), lineWidth: 1)
            )
        }
    }

    private func refreshNeverUsed() {
        neverUsed = FeatureRuntime.shared.neverSwitchedOnFeatures()
    }

    private func uninstallNeverUsed() {
        // Read again at the click: a switch turned on in the panel since the
        // page appeared takes its feature out of the batch.
        let stillUnused = Set(FeatureRuntime.shared.neverSwitchedOnFeatures())
        let batch = neverUsed.filter(stillUnused.contains)
        guard !batch.isEmpty else {
            refreshNeverUsed()
            return
        }
        recentlyUninstalled = batch
        withAnimation(.easeOut(duration: 0.22)) {
            FeatureRuntime.shared.setAvailable(batch, false)
        }
    }

    /// Changing one's mind is also an answer to the offer, so the features
    /// that come back are kept and never offered again. None of them was
    /// ever on, and the reinstall leaves their switches off too.
    private func undoNeverUsedUninstall() {
        let batch = recentlyUninstalled
        recentlyUninstalled = []
        FeatureRuntime.shared.keep(batch)
        withAnimation(.easeOut(duration: 0.22)) {
            FeatureRuntime.shared.setAvailable(batch, true, enablingFirstInstalls: false)
        }
    }

    private func keepNeverUsed() {
        FeatureRuntime.shared.keep(neverUsed)
        withAnimation(.easeOut(duration: 0.22)) {
            refreshNeverUsed()
        }
    }

    private func presetName(_ preset: FeaturePreset) -> String {
        switch preset {
        case .essential: return hub.presetEssentialName
        case .windows: return hub.presetWindowsName
        case .battery: return hub.presetBatteryName
        }
    }

    /// The island stays near the top, with its additions in a group the user
    /// can close when they want a shorter catalog.
    private var dynamicIslandCard: some View {
        let members = AppFeature.features(in: .dynamicIsland)
        let installed = members.filter(\.isAvailable).count
        return SettingsCard {
            groupHeader(.dynamicIsland, installed: installed, total: members.count)
            FeatureHubRow(feature: .notch, hub: hub,
                          isHighlighted: highlightedFeature == .notch)
                .id(AppFeature.notch)
            DisclosureGroup(
                FeatureStrings.notch(l10n.language).modules,
                isExpanded: $islandExtensionsExpanded
            ) {
                if islandExtensionsExpanded {
                    VStack(spacing: 0) {
                        ForEach(members.filter { $0 != .notch }, id: \.self) { feature in
                            FeatureHubRow(feature: feature, hub: hub,
                                          isHighlighted: highlightedFeature == feature)
                                .id(feature)
                            if feature != members.last {
                                Divider().padding(.leading, 48)
                            }
                        }
                    }
                }
            }
        }
        .id(FeatureGroup.dynamicIsland)
    }

    /// Groups start open; LazyVStack builds distant groups as they enter view.
    /// Closing a group removes its feature rows until the user reopens it.
    private func groupCard(_ group: FeatureGroup) -> some View {
        let members = AppFeature.features(in: group)
        let installed = members.filter(\.isAvailable).count
        return SettingsCard {
            DisclosureGroup(isExpanded: Binding(
                get: { expandedGroups.contains(group) },
                set: { expanded in
                    if expanded { expandedGroups.insert(group) }
                    else { expandedGroups.remove(group) }
                }
            )) {
                if expandedGroups.contains(group) {
                    VStack(spacing: 0) {
                        ForEach(members, id: \.self) { feature in
                            FeatureHubRow(
                                feature: feature,
                                hub: hub,
                                isHighlighted: highlightedFeature == feature
                            )
                            .id(feature)
                            if feature != members.last {
                                Divider().padding(.leading, 48)
                            }
                        }
                    }
                    if group == .monitor,
                       !FeatureVisibilitySupport.monitorFeatures.contains(where: \.isAvailable) {
                        Text(hub.monitorAllOffNote)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } label: {
                groupHeader(group, installed: installed, total: members.count)
            }
        }
        .id(group)
    }

    private func groupHeader(_ group: FeatureGroup, installed: Int, total: Int) -> some View {
        HStack(spacing: 10) {
            Image(systemName: group.symbolName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 26, height: 26)
                .background(Color.accentColor.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            Text(groupTitle(group)).font(.headline)
            Spacer(minLength: 12)
            Text("\(installed)/\(total)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(installed > 0 ? .primary : .secondary)
            InstalledShareBar(installed: installed, total: total)
                .controlSize(.small)
                .frame(width: 60)
        }
    }

    private func groupTitle(_ group: FeatureGroup) -> String {
        switch group {
        case .windowsDock: return hub.groupWindowsDock
        case .mouseKeyboard: return hub.groupMouseKeyboard
        case .clipboardFiles: return hub.groupClipboardFiles
        case .sound: return hub.groupSound
        case .energyDisplay: return hub.groupEnergyDisplay
        case .tools: return hub.groupTools
        case .dynamicIsland: return FeatureStrings.notch(l10n.language).title
        case .monitor: return hub.groupMonitor
        }
    }
}

private extension FeatureGroup {
    var symbolName: String {
        switch self {
        case .windowsDock: return "macwindow.on.rectangle"
        case .mouseKeyboard: return "computermouse"
        case .clipboardFiles: return "doc.on.clipboard"
        case .sound: return "speaker.wave.2.fill"
        case .energyDisplay: return "bolt.fill"
        case .tools: return "wrench.and.screwdriver.fill"
        case .dynamicIsland: return AppFeature.notch.symbolName
        case .monitor: return "chart.line.uptrend.xyaxis"
        }
    }
}

/// The installed share as the system's own bar, the one picture of "how
/// much of this is on" that needs no reading.
private struct InstalledShareBar: View {
    let installed: Int
    let total: Int

    var body: some View {
        ProgressView(value: Double(min(installed, total)), total: Double(max(total, 1)))
            .progressViewStyle(.linear)
            .tint(Color.accentColor)
    }
}

// MARK: - Feature row

/// Icon tile, clear installed vs not-installed status, one-line description,
/// compact info popover for permissions/energy, and the install switch.
/// An installed feature with a page of its own opens it directly from the row.
private struct FeatureHubRow: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var features = FeatureRuntime.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var confirmingExtensions = false
    @State private var hovering = false
    @State private var showingMetadata = false
    let feature: AppFeature
    let hub: FeatureHubStrings
    var isHighlighted: Bool = false

    private var installed: Bool { feature.isAvailable }

    private var opensSettings: Bool { installed && feature.hasNavigableSettingsDestination }

    /// Extensions still installed under this row's feature; only the Dynamic
    /// Island has any. They do nothing without it, so its uninstall asks
    /// whether they leave too.
    private var installedExtensions: [AppFeature] {
        feature == .notch ? AppFeature.dynamicIslandExtensions.filter(\.isAvailable) : []
    }

    /// Set only while this Mac cannot run the feature and it is not yet
    /// installed, so an install that predates the check keeps an ordinary
    /// row with its settings and the switch reachable.
    private var unsupportedReason: String? { feature.installBlockedReason }

    private var accessibilityTitle: String {
        let title = feature.hubTitle(l10n.s, hub: hub)
        if feature == .notch { return "\(title). \(hub.experimentalBadge)" }
        return feature.isBeta ? "\(title). \(l10n.s.betaFeatureWarning)" : title
    }

    private var energyLabel: String {
        switch feature.energyProfile {
        case .idle: return hub.energyIdle
        case .mouse: return hub.energyMouse
        case .pointer: return hub.energyPointer
        case .keyboard: return hub.energyKeyboard
        case .inputs: return hub.energyInputs
        case .periodic: return hub.energyPeriodic
        }
    }

    private var energySymbols: [String] {
        switch feature.energyProfile {
        case .idle: return ["leaf"]
        case .mouse: return ["computermouse"]
        case .pointer: return ["hand.point.up.left"]
        case .keyboard: return ["keyboard"]
        case .inputs: return ["computermouse", "keyboard"]
        case .periodic: return ["clock.arrow.circlepath"]
        }
    }

    /// The switch reads availability itself, so it only moves once the
    /// runtime has flipped; the Dynamic Island asks about its extensions
    /// before leaving, and the switch springs back if that is cancelled.
    private var installBinding: Binding<Bool> {
        Binding(get: { installed }, set: { wanted in
            if !wanted, !installedExtensions.isEmpty {
                confirmingExtensions = true
            } else {
                flip(to: wanted)
            }
        })
    }

    var body: some View {
        HStack(spacing: 12) {
            if opensSettings {
                Button {
                    SettingsRouter.shared.request(feature.settingsDestination,
                                                  sidebarFeature: feature)
                } label: {
                    rowContent(showsConfigure: true)
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(accessibilityTitle). \(feature.hubDescription(hub))")
                .accessibilityAddTraits(.isLink)
                .accessibilityRemoveTraits(.isButton)
            } else {
                rowContent(showsConfigure: false)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(accessibilityTitle). \(feature.hubDescription(hub))")
                    .opacity(unsupportedReason == nil ? 1 : 0.4)
                    .saturation(unsupportedReason == nil ? 1 : 0)
            }
            metadataButton
            installSwitch
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 8)
        .background(rowFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onHover { hovering = $0 }
        .alert(hub.notchUninstallTitle, isPresented: $confirmingExtensions) {
            Button(hub.notchUninstallWithExtensions) { flip(to: false, alongside: installedExtensions) }
            Button(hub.notchUninstallKeepExtensions) { flip(to: false) }
            Button(hub.presetConfirmCancel, role: .cancel) {}
        } message: {
            Text(String(format: hub.notchUninstallMessageFormat,
                        installedExtensions.map { $0.hubTitle(l10n.s, hub: hub) }
                            .joined(separator: ", ")))
        }
    }

    private var rowFill: Color {
        if isHighlighted { return Color.accentColor.opacity(0.12) }
        return hovering && opensSettings ? Color.primary.opacity(0.04) : Color.clear
    }

    private func rowContent(showsConfigure: Bool) -> some View {
        let green = PanelMetricColor.green(for: colorScheme)
        return HStack(spacing: 11) {
            Image(systemName: feature.symbolName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(installed ? Color.accentColor : Color.secondary.opacity(0.65))
                .frame(width: 28, height: 28)
                .background(
                    (installed ? Color.accentColor.opacity(0.13) : Color.primary.opacity(0.05)),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(feature.hubTitle(l10n.s, hub: hub))
                        .font(.system(size: 13, weight: installed ? .semibold : .regular))
                        .foregroundStyle(installed ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    if installed {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(green)
                                .frame(width: 5, height: 5)
                            Text("Installed")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(green)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(green.opacity(0.12), in: Capsule())
                        .accessibilityHidden(true)
                    }
                    if feature.isBeta {
                        Text(l10n.s.betaBadge)
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.accentColor))
                            .accessibilityHidden(true)
                    }
                }
                Text(feature.hubDescription(hub))
                    .font(.caption)
                    .foregroundStyle(installed ? Color.secondary : Color.secondary.opacity(0.65))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if showsConfigure {
                HStack(spacing: 3) {
                    Text("Configure")
                        .font(.system(size: 11, weight: .medium))
                    Image(systemName: "chevron.forward")
                        .font(.system(size: 9, weight: .semibold))
                }
                .foregroundStyle(hovering ? Color.accentColor : Color.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    (hovering ? Color.accentColor.opacity(0.10) : Color.primary.opacity(0.04)),
                    in: Capsule()
                )
                .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    /// Compact info button revealing permissions & energy impact on demand.
    private var metadataButton: some View {
        let explanation = (feature.permissions.map { $0.name(hub) } + [energyLabel])
            .joined(separator: "\n")
        return Button {
            showingMetadata.toggle()
        } label: {
            Image(systemName: feature.permissions.isEmpty ? "info.circle" : "lock.shield")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary.opacity(0.75))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(explanation)
        .accessibilityLabel(explanation)
        .popover(isPresented: $showingMetadata) {
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                ForEach(feature.permissions, id: \.self) { permission in
                    GridRow {
                        Image(systemName: permission.symbolName)
                            .gridColumnAlignment(.center)
                            .accessibilityHidden(true)
                        Text(permission.name(hub))
                    }
                }
                GridRow {
                    HStack(spacing: 2) {
                        ForEach(energySymbols, id: \.self) { Image(systemName: $0) }
                    }
                    .accessibilityHidden(true)
                    Text(energyLabel)
                }
            }
            .padding(14)
        }
    }

    @ViewBuilder
    private var installSwitch: some View {
        let toggle = Toggle(accessibilityTitle, isOn: installBinding)
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
        if let reason = unsupportedReason {
            // .help() never fires on a disabled control, so the tooltip
            // has to sit on this wrapper. Flattening it loses the only
            // place the reason is shown.
            HStack(spacing: 0) {
                toggle.disabled(true)
            }
            .help(reason)
            .accessibilityLabel("\(accessibilityTitle). \(reason)")
        } else {
            toggle
        }
    }

    private func flip(to install: Bool, alongside companions: [AppFeature] = []) {
        withAnimation(.easeOut(duration: 0.22)) {
            FeatureRuntime.shared.setAvailable([feature] + companions, install)
        }
    }
}

// MARK: - Permissions portal

struct PermissionsPortalSections: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var features = FeatureRuntime.shared
    @ObservedObject private var permissions = Permissions.shared
    let hub: FeatureHubStrings
    let visiblePermissions: [AppPermission]
    @State private var automation: [Permissions.AutomationTarget: Permissions.AutomationStatus] = [:]
    @State private var pollingDemandID = UUID()

    init(hub: FeatureHubStrings,
         visiblePermissions: [AppPermission] = AppPermission.allCases) {
        self.hub = hub
        self.visiblePermissions = visiblePermissions
    }

    var body: some View {
        ForEach(visiblePermissions, id: \.self) { permission in
            PermissionPortalRow(permission: permission,
                                hub: hub,
                                status: status(for: permission))
            if permission != visiblePermissions.last {
                Divider().padding(.leading, 42)
            }
        }
        .onAppear {
            // Statuses that only refresh at launch/activation get a fresh
            // read the moment the portal shows; automation is checked off the
            // main thread because the AE round trip can block briefly.
            permissions.refresh()
            if visiblePermissions.contains(.accessibility)
                || visiblePermissions.contains(.screenRecording) {
                permissions.setActivePermissionSurface(pollingDemandID, visible: true)
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let finder = Permissions.automationStatus(for: .finder)
                let terminal = Permissions.automationStatus(for: .terminal)
                DispatchQueue.main.async {
                    automation = [.finder: finder, .terminal: terminal]
                }
            }
        }
        .onDisappear {
            permissions.setActivePermissionSurface(pollingDemandID, visible: false)
        }
    }

    private func status(for permission: AppPermission) -> PermissionPortalRow.Status {
        switch permission {
        case .accessibility: return permissions.accessibility ? .granted : .missing
        case .screenRecording: return permissions.screenRecording ? .granted : .missing
        case .fullDiskAccess: return permissions.fullDiskAccess ? .granted : .missing
        case .filesAndFolders:
            guard AppFeature.cleaner.isAvailable,
                  WhatsAppDownloadSupport.isEnabled else {
                return .unknown
            }
            switch WhatsAppDownloadManager.shared.accessStatus {
            case .available: return .granted
            case .denied: return .missing
            case .unknown: return .unknown
            }
        case .notifications:
            switch permissions.notifications {
            case .granted: return .granted
            case .denied, .undetermined: return .missing
            case .unknown: return .unknown
            }
        case .automationFinder: return automationStatus(.finder)
        case .automationTerminal: return automationStatus(.terminal)
        case .automationPlayback: return .unknown
        case .audioCapture:
            // No public check exists for system audio capture; the mixer
            // reports a failed tap, which is the one readable signal.
            if AppFeature.mixer.isAvailable, AppVolumeMixer.shared.needsPermission {
                return .missing
            }
            return .unknown
        case .microphone:
            switch permissions.microphone {
            case .granted: return .granted
            case .denied, .undetermined: return .missing
            case .unknown: return .unknown
            }
        case .calendar:
            return permissions.calendarAccess == .fullAccess ? .granted : .missing
        case .camera:
            switch permissions.camera {
            case .granted: return .granted
            case .denied, .undetermined: return .missing
            case .unknown: return .unknown
            }
        case .appManagement:
            // macOS has no public preflight API for this permission. The
            // system records the app only after its first protected write.
            return .unknown
        }
    }

    private func automationStatus(_ target: Permissions.AutomationTarget) -> PermissionPortalRow.Status {
        switch automation[target] {
        case .granted: return .granted
        case .denied, .undetermined: return .missing
        case .notDeterminable, .none: return .unknown
        }
    }
}

private struct PermissionPortalRow: View {
    enum Status { case granted, missing, unknown }

    @ObservedObject private var l10n = L10n.shared
    @Environment(\.colorScheme) private var colorScheme
    let permission: AppPermission
    let hub: FeatureHubStrings
    let status: Status

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            // The tile wears the status color, so a glance down the list
            // shows what is granted before any word is read.
            Image(systemName: permission.symbolName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(statusColor)
                .frame(width: 30, height: 30)
                .background(statusColor.opacity(0.14),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(permission.name(hub))
                        .fontWeight(.medium)
                    statusChip
                }
                Text(permission.explainer(hub))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(usedByLine)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                if status == .granted, activeFeatures.isEmpty {
                    unusedCard
                }
                HStack(spacing: 8) {
                    if status != .granted, hasRequestFlow {
                        Button(hub.requestButton) { request() }
                    }
                    Button(hub.openSystemSettings) { openSystemSettings() }
                }
                .controlSize(.small)
                .padding(.top, 2)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var activeFeatures: [AppFeature] {
        AppFeature.activeFeatures(using: permission).filter {
            permission != .notifications || $0 != .monitorPower || PowerSampler.hasInternalBattery
        }
    }

    private var usedByLine: String {
        let names = activeFeatures.map { $0.hubTitle(l10n.s, hub: hub) }
        guard !names.isEmpty else { return hub.usedByNone }
        return String(format: hub.usedByFormat, names.joined(separator: ", "))
    }

    private var statusChip: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(statusColor)
                .frame(width: 6, height: 6)
            Text(chipText)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var statusColor: Color {
        switch status {
        case .granted: return PanelMetricColor.green(for: colorScheme)
        case .missing: return PanelMetricColor.orange(for: colorScheme)
        case .unknown: return .secondary
        }
    }

    private var chipText: String {
        switch status {
        case .granted: return hub.statusGranted
        case .missing: return hub.statusMissing
        case .unknown: return hub.statusUnknown
        }
    }

    private var unusedCard: some View {
        Text(hub.unusedBanner)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )
    }

    private var hasRequestFlow: Bool {
        switch permission {
        case .accessibility, .screenRecording, .fullDiskAccess: return true
        case .notifications: return Permissions.shared.notifications == .undetermined
        case .calendar: return Permissions.shared.calendarAccess == .notDetermined
            || Permissions.shared.calendarAccess == .writeOnly
        case .camera: return Permissions.shared.camera == .undetermined
        case .microphone: return Permissions.shared.microphone == .undetermined
        case .filesAndFolders, .automationFinder, .automationTerminal, .automationPlayback, .audioCapture,
             .appManagement: return false
        }
    }

    private func request() {
        switch permission {
        case .accessibility: Permissions.shared.requestAccessibility()
        case .screenRecording: Permissions.shared.requestScreenRecording()
        case .fullDiskAccess: Permissions.shared.requestFullDiskAccess()
        case .notifications:
            Notifier.requestPermission()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                Permissions.shared.refresh()
            }
        case .calendar: Permissions.shared.requestCalendar()
        case .camera: Permissions.shared.requestCamera()
        case .microphone: Permissions.shared.requestMicrophone()
        case .filesAndFolders, .automationFinder, .automationTerminal, .automationPlayback, .audioCapture,
             .appManagement:
            break
        }
    }

    private func openSystemSettings() {
        switch permission {
        case .accessibility: Permissions.shared.openAccessibilitySettings()
        case .screenRecording: Permissions.shared.openScreenRecordingSettings()
        case .fullDiskAccess: Permissions.shared.openFullDiskAccessSettings()
        case .filesAndFolders: Permissions.shared.openFilesAndFoldersSettings()
        case .notifications: Permissions.shared.openNotificationSettings()
        case .automationFinder, .automationTerminal, .automationPlayback: Permissions.shared.openAutomationSettings()
        case .audioCapture: Permissions.shared.openAudioCaptureSettings()
        case .microphone: Permissions.shared.openMicrophoneSettings()
        case .calendar: Permissions.shared.openCalendarSettings()
        case .camera: Permissions.shared.openCameraSettings()
        case .appManagement: Permissions.shared.openAppManagementSettings()
        }
    }
}

// MARK: - Titles, descriptions and permission names

extension AppFeature {
    /// Titles reuse the strings users already see across the app; only names
    /// with no clean existing form live in the hub strings.
    func hubTitle(_ s: Strings, hub: FeatureHubStrings) -> String {
        switch self {
        case .switcher: return s.switcherSection
        case .dockPreview: return s.dockPreviewName
        case .dockClick: return hub.titleDockClick
        case .windowMaximizer: return s.windowMaximizeName
        case .windowLayout: return FeatureStrings.windowLayout(L10n.shared.language).title
        case .autoQuit: return s.autoQuitName
        case .quitWindowProtection: return FeatureStrings.quitProtection(L10n.shared.language).name
        case .scrollInverter: return s.invertMouseScroll
        case .scrollHorizontal: return s.scrollHorizontalName
        case .focusFollowsMouse: return s.focusFollowsMouseName
        case .smoothScroll: return s.smoothScrollName
        case .linearScroll: return s.linearScrollName
        case .mouseAcceleration: return s.mouseAccelerationName
        case .mouseNavigation: return hub.titleMouseNavigation
        case .mouseButtonShortcuts: return FeatureStrings.mouseButtons(L10n.shared.language).pageTitle
        case .middleClick: return s.middleClickSection
        case .keyboardDebounce: return s.keyDebounceName
        case .textSnippets: return FeatureStrings.snippets(L10n.shared.language).pageTitle
        case .superKey: return FeatureStrings.superKey(L10n.shared.language).pageTitle
        case .mouseClickDebounce:
            return FeatureStrings.mouseClickDebounce(L10n.shared.language).title
        case .dictation: return DictationStrings.localized(L10n.shared.language).title
        case .clipboardHistory: return FeatureStrings.clipboard(L10n.shared.language).title
        case .pastePlain: return s.pastePlainName
        case .finderCutPaste: return s.cutPasteName
        case .finderRename: return FeatureStrings.finderRename(L10n.shared.language).hubTitle
        case .shelf: return s.shelfName
        case .urlCleaner: return s.urlCleanerName
        case .diskImageInstaller:
            return FeatureStrings.diskImageInstaller(L10n.shared.language).title
        case .mixer: return s.mixerSection
        case .soundOutputSwitcher: return s.soundOutputSwitcherTitle
        case .audioPriority: return hub.titleAudioPriority
        case .micMute: return s.micMuteName
        case .musicBlock: return hub.titleMusicBlock
        case .keepAwake: return s.keepAwakeTitle
        case .brightness: return FeatureStrings.brightness(L10n.shared.language).pageTitle
        case .extraBrightness: return s.extraBrightnessName
        case .bluetoothSleep: return FeatureStrings.bluetoothSleep(L10n.shared.language).pageTitle
        case .quickLauncher: return s.launcherName
        case .quickToggles: return FeatureStrings.quickToggles(L10n.shared.language).pageTitle
        case .colorPicker: return s.colorPickerName
        case .screenOCR: return s.ocrName
        case .screenshot: return FeatureStrings.screenshot(L10n.shared.language).pageTitle
        case .screenRecorder: return FeatureStrings.recorder(L10n.shared.language).pageTitle
        case .cameraPreview: return FeatureStrings.cameraPreview(L10n.shared.language).pageTitle
        case .wallpaper: return FeatureStrings.wallpaper(L10n.shared.language).pageTitle
        case .notchGestures: return FeatureStrings.notchGestures(L10n.shared.language).title
        case .notchTimer: return FeatureStrings.notchActivities(L10n.shared.language).timer
        case .notchAccessories: return FeatureStrings.notchActivities(L10n.shared.language).accessories
        case .notchNotifications: return FeatureStrings.notchNotifications(L10n.shared.language).title
        case .notchLyrics: return FeatureStrings.notchMusicExtras(L10n.shared.language).lyrics
        case .notchQueue: return FeatureStrings.notchMusicExtras(L10n.shared.language).queue
        case .notchLiveEqualizer: return FeatureStrings.notchMusicExtras(L10n.shared.language).liveEqualizer
        case .notchDownloads: return FeatureStrings.notchFiles(L10n.shared.language).downloadsTitle
        case .notchCalendar: return FeatureStrings.notchCalendar(L10n.shared.language).title
        case .notchAgents: return FeatureStrings.notchAgents(L10n.shared.language).title
        case .notchWatch: return FeatureStrings.notchWatch(L10n.shared.language).title
        case .teleprompter: return "Teleprompter"
        case .notch: return FeatureStrings.notch(L10n.shared.language).title
        case .radialMenu: return FeatureStrings.radialMenu(L10n.shared.language).pageTitle
        case .scratchpad: return FeatureStrings.scratchpad(L10n.shared.language).pageTitle
        case .commandBar: return FeatureStrings.commandBar(L10n.shared.language).pageTitle
        case .cleaningMode: return s.cleaningMenuItem
        case .mediaTools: return s.mediaName
        case .cleaner: return s.cleanerName
        case .uninstaller: return s.uninstallerName
        case .killProcess: return FeatureStrings.killProcess(L10n.shared.language).pageTitle
        case .portManager: return FeatureStrings.portManager(L10n.shared.language).title
        case .homebrew: return s.homebrewName
        case .appUpdates: return FeatureStrings.appUpdates(L10n.shared.language).pageTitle
        case .monitorCPU: return s.monitorShowCPU
        case .monitorGPU: return s.monitorShowGPU
        case .monitorMemory: return s.monitorShowMemory
        case .monitorNetwork: return s.monitorShowNetwork
        case .monitorDisk: return s.diskSection
        case .monitorPower: return s.powerSection
        case .connectedDevices: return FeatureStrings.connectedDevices(L10n.shared.language).title
        case .fanControl: return FeatureStrings.fanControl(L10n.shared.language).title
        }
    }

    func hubDescription(_ hub: FeatureHubStrings) -> String {
        switch self {
        case .switcher: return hub.descSwitcher
        case .dockPreview: return hub.descDockPreview
        case .dockClick: return hub.descDockClick
        case .windowMaximizer: return hub.descWindowMaximizer
        case .windowLayout: return hub.descWindowLayout
        case .autoQuit: return hub.descAutoQuit
        case .quitWindowProtection: return FeatureStrings.quitProtection(L10n.shared.language).description
        case .scrollInverter: return hub.descScrollInverter
        case .scrollHorizontal: return L10n.shared.s.scrollHorizontalCaption
        case .focusFollowsMouse: return L10n.shared.s.focusFollowsMouseCaption
        case .smoothScroll: return hub.descSmoothScroll
        case .linearScroll: return L10n.shared.s.linearScrollCaption
        case .mouseAcceleration: return L10n.shared.s.mouseAccelerationCaption
        case .mouseNavigation: return hub.descMouseNavigation
        case .mouseButtonShortcuts: return FeatureStrings.mouseButtons(L10n.shared.language).hubDescription
        case .middleClick: return hub.descMiddleClick
        case .keyboardDebounce: return hub.descKeyboardDebounce
        case .textSnippets: return FeatureStrings.snippets(L10n.shared.language).hubDescription
        case .superKey: return FeatureStrings.superKey(L10n.shared.language).hubDescription
        case .mouseClickDebounce:
            return FeatureStrings.mouseClickDebounce(L10n.shared.language).caption
        case .clipboardHistory: return hub.descClipboardHistory
        case .pastePlain: return hub.descPastePlain
        case .finderCutPaste: return hub.descFinderCutPaste
        case .finderRename: return FeatureStrings.finderRename(L10n.shared.language).hubDescription
        case .shelf: return hub.descShelf
        case .urlCleaner: return hub.descURLCleaner
        case .diskImageInstaller:
            return FeatureStrings.diskImageInstaller(L10n.shared.language).hubDescription
        case .mixer: return hub.descMixer
        case .soundOutputSwitcher: return hub.descSoundOutputSwitcher
        case .audioPriority: return hub.descAudioPriority
        case .micMute: return hub.descMicMute
        case .musicBlock: return hub.descMusicBlock
        case .keepAwake: return hub.descKeepAwake
        case .brightness: return FeatureStrings.brightness(L10n.shared.language).hubDescription
        case .extraBrightness: return hub.descExtraBrightness
        case .bluetoothSleep: return FeatureStrings.bluetoothSleep(L10n.shared.language).hubDescription
        case .quickLauncher: return hub.descQuickLauncher
        case .quickToggles: return FeatureStrings.quickToggles(L10n.shared.language).hubDescription
        case .colorPicker: return hub.descColorPicker
        case .screenOCR: return hub.descScreenOCR
        case .screenshot: return FeatureStrings.screenshot(L10n.shared.language).hubDescription
        case .screenRecorder: return FeatureStrings.recorder(L10n.shared.language).hubDescription
        case .dictation: return "Offline speech to text with a live Dynamic Island and searchable speech history."
        case .cameraPreview: return FeatureStrings.cameraPreview(L10n.shared.language).hubDescription
        case .wallpaper: return FeatureStrings.wallpaper(L10n.shared.language).hubDescription
        case .notchGestures: return FeatureStrings.notchGestures(L10n.shared.language).description
        case .notchTimer: return FeatureStrings.notchActivities(L10n.shared.language).timerDescription
        case .notchAccessories: return FeatureStrings.notchActivities(L10n.shared.language).accessoryDescription
        case .notchNotifications: return FeatureStrings.notchNotifications(L10n.shared.language).description
        case .notchLyrics: return FeatureStrings.notchMusicExtras(L10n.shared.language).lyricsDescription
        case .notchQueue: return FeatureStrings.notchMusicExtras(L10n.shared.language).queueDescription
        case .notchLiveEqualizer: return FeatureStrings.notchMusicExtras(L10n.shared.language).liveEqualizerDescription
        case .notchDownloads: return FeatureStrings.notchFiles(L10n.shared.language).downloadsDescription
        case .notchCalendar: return FeatureStrings.notchCalendar(L10n.shared.language).description
        case .notchAgents: return FeatureStrings.notchAgents(L10n.shared.language).hubDescription
        case .notchWatch: return FeatureStrings.notchWatch(L10n.shared.language).description
        case .teleprompter: return "Dynamic Island teleprompter under your camera with live voice tracking and auto-scroll."
        case .notch: return FeatureStrings.notch(L10n.shared.language).description
        case .radialMenu: return FeatureStrings.radialMenu(L10n.shared.language).hubDescription
        case .scratchpad: return FeatureStrings.scratchpad(L10n.shared.language).hubDescription
        case .commandBar: return FeatureStrings.commandBar(L10n.shared.language).hubDescription
        case .cleaningMode: return hub.descCleaningMode
        case .mediaTools: return hub.descMediaTools
        case .cleaner:
            let description = hub.descCleaner
            guard WhatsAppDownloadSupport.isEnabled else {
                return description
            }
            return description + " · "
                + FeatureStrings.whatsAppDownloads(L10n.shared.language).hubDescription
        case .uninstaller: return hub.descUninstaller
        case .killProcess: return FeatureStrings.killProcess(L10n.shared.language).hubDescription
        case .portManager: return FeatureStrings.portManager(L10n.shared.language).hubDescription
        case .homebrew: return hub.descHomebrew
        case .appUpdates: return FeatureStrings.appUpdates(L10n.shared.language).hubDescription
        case .monitorCPU: return hub.descMonitorCPU
        case .monitorGPU: return hub.descMonitorGPU
        case .monitorMemory: return hub.descMonitorMemory
        case .monitorNetwork: return hub.descMonitorNetwork
        case .monitorDisk: return hub.descMonitorDisk
        case .monitorPower: return hub.descMonitorPower
        case .connectedDevices: return FeatureStrings.connectedDevices(L10n.shared.language).hubDescription
        case .fanControl: return FeatureStrings.fanControl(L10n.shared.language).hubDescription
        }
    }
}

extension AppPermission {
    func name(_ hub: FeatureHubStrings) -> String {
        switch self {
        case .accessibility: return hub.permAccessibility
        case .screenRecording: return hub.permScreenRecording
        case .fullDiskAccess: return hub.permFullDisk
        case .filesAndFolders: return hub.permFilesAndFolders
        case .notifications: return hub.permNotifications
        case .automationFinder: return hub.permAutomationFinder
        case .automationTerminal: return hub.permAutomationTerminal
        case .automationPlayback: return FeatureStrings.notchMusicExtras(L10n.shared.language).automationPermission
        case .audioCapture: return hub.permAudioCapture
        case .microphone: return FeatureStrings.recorder(L10n.shared.language).microphonePermissionName
        case .calendar: return FeatureStrings.notchCalendar(L10n.shared.language).title
        case .camera: return FeatureStrings.cameraPreview(L10n.shared.language).permName
        case .appManagement: return FeatureStrings.settingsCategories(L10n.shared.language).appManagement
        }
    }

    func explainer(_ hub: FeatureHubStrings) -> String {
        switch self {
        case .accessibility: return hub.explainAccessibility
        case .screenRecording: return hub.explainScreenRecording
        case .fullDiskAccess: return hub.explainFullDisk
        case .filesAndFolders: return hub.explainFilesAndFolders
        case .notifications: return hub.explainNotifications
        case .automationFinder: return hub.explainAutomationFinder
        case .automationTerminal: return hub.explainAutomationTerminal
        case .automationPlayback: return FeatureStrings.notchMusicExtras(L10n.shared.language).automationExplanation
        case .audioCapture: return hub.explainAudioCapture
        case .microphone:
            return FeatureStrings.recorder(L10n.shared.language).microphonePermissionExplain
        case .calendar: return FeatureStrings.notchCalendar(L10n.shared.language).permission
        case .camera: return FeatureStrings.cameraPreview(L10n.shared.language).permExplain
        case .appManagement: return hub.explainAppManagement
        }
    }
}
