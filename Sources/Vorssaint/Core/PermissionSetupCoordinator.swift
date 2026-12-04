// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import ApplicationServices
import AVFoundation
import Combine
import CoreAudio
import EventKit
import UserNotifications

/// One explicit setup session. Native requests run serially and settings-only
/// grants stay pending until verified or explicitly skipped by the person.
final class PermissionSetupCoordinator: ObservableObject {
    enum Phase: Equatable { case idle, requesting, waiting, finished }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var plan = PermissionSetupPlan(requested: [])
    @Published private(set) var message = ""
    private static let pendingKey = "permissionSetupPendingV1"
    private var generation = 0
    private var timer: Timer?
    private var observer: NSObjectProtocol?
    private var verifiedAutomation: Set<AppPermission> = []
    private var verifiedAudioCapture = false
    private var priorGuideSuppression = false
    var current: AppPermission? { plan.pending.first }
    var canResume: Bool { !(UserDefaults.standard.stringArray(forKey: Self.pendingKey) ?? []).isEmpty }

    func start(_ requested: [AppPermission], resume: Bool = false) {
        pause()
        let saved = (UserDefaults.standard.stringArray(forKey: Self.pendingKey) ?? []).compactMap(AppPermission.init(rawValue:))
        let selected = resume && !saved.isEmpty ? saved : requested
        plan = PermissionSetupPlan(requested: selected, granted: granted)
        priorGuideSuppression = PermissionGuideOverlay.suppressed
        PermissionGuideOverlay.suppressed = true
        Permissions.shared.refresh()
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
            object: nil, queue: .main) { [weak self] _ in
                Permissions.shared.refresh()
                self?.recheck()
            }
        timer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] _ in self?.recheck() }
        timer?.tolerance = 0.2
        requestCurrent()
    }

    func pause() {
        generation += 1
        timer?.invalidate(); timer = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if phase != .idle { PermissionGuideOverlay.suppressed = priorGuideSuppression }
        phase = .idle
    }

    deinit {
        timer?.invalidate()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func skip() {
        guard phase == .waiting else { return }
        plan.completeCurrent(skipped: true)
        requestCurrent()
    }

    func recheck() {
        guard phase == .waiting, let current, granted.contains(current) else { return }
        plan.completeCurrent()
        requestCurrent()
    }

    private var granted: Set<AppPermission> {
        var result = verifiedAutomation
        if AXIsProcessTrusted() { result.insert(.accessibility) }
        if CGPreflightScreenCaptureAccess() { result.insert(.screenRecording) }
        if Permissions.shared.fullDiskAccess { result.insert(.fullDiskAccess) }
        if Permissions.shared.notifications == .granted { result.insert(.notifications) }
        if AVCaptureDevice.authorizationStatus(for: .video) == .authorized { result.insert(.camera) }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized { result.insert(.microphone) }
        if EKEventStore.authorizationStatus(for: .event) == .fullAccess { result.insert(.calendar) }
        if verifiedAudioCapture { result.insert(.audioCapture) }
        if AppFeature.notchDownloads.isAvailable,
           NotchDownloadService.shared.folderName != nil && !NotchDownloadService.shared.folderUnavailable {
            result.insert(.filesAndFolders)
        }
        return result
    }

    private func requestCurrent() {
        while let current, granted.contains(current) { plan.completeCurrent() }
        UserDefaults.standard.set(plan.pending.map(\.rawValue), forKey: Self.pendingKey)
        guard let current else {
            phase = .finished
            timer?.invalidate(); timer = nil
            PermissionGuideOverlay.suppressed = priorGuideSuppression
            return
        }
        phase = .requesting
        let session = generation
        let resolved: (Bool) -> Void = { [weak self] success in
            DispatchQueue.main.async {
                guard let self, self.generation == session, self.current == current else { return }
                Permissions.shared.refresh()
                if success { self.plan.completeCurrent(); self.requestCurrent() }
                else {
                    self.message = "macOS needs your approval. Open the matching settings page, or skip this permission for now."
                    self.phase = .waiting
                }
            }
        }
        switch current {
        case .camera, .microphone:
            let media: AVMediaType = current == .camera ? .video : .audio
            if AVCaptureDevice.authorizationStatus(for: media) == .notDetermined {
                AVCaptureDevice.requestAccess(for: media, completionHandler: resolved)
            } else { resolved(false) }
        case .notifications:
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { ok, _ in resolved(ok) }
        case .calendar:
            let store = EKEventStore()
            store.requestFullAccessToEvents { [store] ok, _ in _ = store; resolved(ok) }
        case .automationFinder, .automationTerminal:
            requestAutomation(current, resolved: resolved)
        case .audioCapture:
            if #available(macOS 14.2, *) {
                // Create and immediately destroy an unmuted tap. No device,
                // audio stream, recording, or routing adjustment is started.
                let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
                description.isPrivate = true
                description.muteBehavior = .unmuted
                var tap: AudioObjectID = 0
                let status = AudioHardwareCreateProcessTap(description, &tap)
                if tap != 0 { AudioHardwareDestroyProcessTap(tap) }
                verifiedAudioCapture = status == noErr && tap != 0
                resolved(verifiedAudioCapture)
            } else { resolved(false) }
        case .accessibility:
            Permissions.shared.requestAccessibility()
            message = "Enable Vorssaint in Accessibility. Setup continues automatically when access is detected."
            phase = .waiting
            Permissions.shared.openAccessibilitySettings()
        case .screenRecording:
            Permissions.shared.requestScreenRecording()
            message = "Enable screen recording. If macOS requires a relaunch, reopen this setup and choose Resume."
            phase = .waiting
        case .fullDiskAccess:
            Permissions.shared.requestFullDiskAccess()
            message = "Enable Vorssaint in Full Disk Access. A relaunch may be required; setup remembers unfinished permissions."
            phase = .waiting
        case .filesAndFolders:
            if AppFeature.notchDownloads.isAvailable { NotchDownloadService.shared.chooseFolder() }
            message = "Choose the folder you want to monitor. Other folder-based tools request their own folder when first used."
            phase = .waiting
        case .automationPlayback:
            message = "Music access is approved separately for each player. Use a playback control in the island once to request it. You can review existing grants in Automation."
            phase = .waiting
        case .appManagement:
            message = "macOS registers this grant when an app install or update is first attempted. Review App Management if Vorssaint is already listed; otherwise allow the prompt on your first install."
            phase = .waiting
        }
    }

    func openSettings() {
        guard let current else { return }
        switch current {
        case .accessibility: Permissions.shared.openAccessibilitySettings()
        case .screenRecording: Permissions.shared.openScreenRecordingSettings()
        case .fullDiskAccess: Permissions.shared.openFullDiskAccessSettings()
        case .filesAndFolders:
            if AppFeature.notchDownloads.isAvailable { NotchDownloadService.shared.chooseFolder() }
            else { Permissions.shared.openFilesAndFoldersSettings() }
        case .notifications: Permissions.shared.openNotificationSettings()
        case .camera: Permissions.shared.openCameraSettings()
        case .microphone: Permissions.shared.openMicrophoneSettings()
        case .calendar: Permissions.shared.openCalendarSettings()
        case .automationFinder, .automationTerminal, .automationPlayback: Permissions.shared.openAutomationSettings()
        case .audioCapture: Permissions.shared.openAudioCaptureSettings()
        case .appManagement: Permissions.shared.openAppManagementSettings()
        }
    }

    private func requestAutomation(_ permission: AppPermission, resolved: @escaping (Bool) -> Void) {
        let target: Permissions.AutomationTarget = permission == .automationFinder ? .finder : .terminal
        let session = generation
        let request = { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.generation == session, self.current == permission else { return }
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    var address = AEAddressDesc()
                    let id = target.rawValue
                    let created = id.withCString { AECreateDesc(typeApplicationBundleID, $0, id.utf8.count, &address) }
                    var ok = false
                    if created == noErr {
                        ok = AEDeterminePermissionToAutomateTarget(&address, typeWildCard, typeWildCard, true) == noErr
                        AEDisposeDesc(&address)
                    }
                    DispatchQueue.main.async {
                        guard let self, self.generation == session else { return }
                        if ok { self.verifiedAutomation.insert(permission) }
                        resolved(ok)
                    }
                }
            }
        }
        if NSRunningApplication.runningApplications(withBundleIdentifier: target.rawValue).isEmpty,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: target.rawValue) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
                if error == nil { request() } else { resolved(false) }
            }
        } else { request() }
    }
}
