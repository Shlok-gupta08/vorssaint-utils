// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import AVFoundation
import CoreImage
import CoreML
import Foundation
import Vision

/// Sub-1-second on-device Face Unlock engine powered by Apple Neural Engine
/// (`SFace.mlmodelc` — Apache-2.0 OpenCV Zoo), Apple Vision landmarks, and
/// GPU-accelerated Core Image adaptive low-light compensation.
///
/// Design priorities:
/// - **Sub-1s in medium light**: pre-warms CoreML on lock, captures fast
///   `640×480` BGRA frames, boosts dim frames on GPU before face detection, and
///   matches against a multi-angle + medium-light-augmented embedding bank.
/// - **Strict camera LED hygiene**: the capture session starts ONLY during an
///   active scan, enrollment, or live test, and tears down immediately upon
///   match, unlock, cancel, or timeout.
/// - **Convenience security boundary**: password injection runs ONLY while
///   `CGSSessionScreenIsLocked == true` and Accessibility is trusted.
@MainActor
final class NotchFaceUnlockService: ObservableObject {
    static let shared = NotchFaceUnlockService()

    @Published private(set) var stage: NotchFaceUnlockStage = .idle
    @Published private(set) var isEnrolled = false
    @Published private(set) var hasStoredPassword = false
    @Published private(set) var keychainAuthorized = false
    @Published private(set) var isAuthorizingKeychain = false
    @Published private(set) var modelAvailable = false
    @Published private(set) var lastMatchScore: Float = 0
    @Published private(set) var lastMatchLatencyMs: Int = 0
    @Published private(set) var enrollmentProgress = 0
    @Published private(set) var enrollmentTarget = 8
    @Published private(set) var enrollmentHint = "Center your face in good or medium light"
    @Published private(set) var isEnrolling = false
    @Published private(set) var isTesting = false
    @Published private(set) var testResultText = ""
    @Published private(set) var cameraPermission: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @Published private(set) var accessibilityGranted: Bool = AXIsProcessTrusted()

    var onStageChanged: ((NotchFaceUnlockStage) -> Void)?

    /// Exposed exclusively for the Settings enrollment live circular preview.
    var previewSession: AVCaptureSession { pipeline.captureSession }

    private let pipeline = FaceUnlockVisionPipeline()
    private var timeoutWork: DispatchWorkItem?
    private var resetStageWork: DispatchWorkItem?
    private var scanGeneration = 0
    private var scanStartedOnScreenSaver = false
    private var promptedLaunchAuthorization = false

    private init() {
        pipeline.onUnlockMatched = { [weak self] score, latencyMs in
            DispatchQueue.main.async { self?.finishUnlockMatch(score: score, latencyMs: latencyMs) }
        }
        pipeline.onTestMatched = { [weak self] score, latencyMs in
            DispatchQueue.main.async {
                guard let self, self.isTesting else { return }
                self.lastMatchScore = score
                self.lastMatchLatencyMs = latencyMs
                self.stopAll()
                let pct = Int((score * 100).rounded())
                self.testResultText = "Matched in \(latencyMs) ms (\(pct)% similarity)"
            }
        }
        pipeline.onEnrollProgress = { [weak self] count, hint in
            DispatchQueue.main.async {
                guard let self, self.isEnrolling else { return }
                self.enrollmentProgress = count
                self.enrollmentHint = hint
            }
        }
        pipeline.onEnrollCompleted = { [weak self] templateCount in
            DispatchQueue.main.async {
                guard let self else { return }
                self.enrollmentProgress = self.enrollmentTarget
                self.enrollmentHint = "Face enrolled (\(templateCount) templates)"
                self.isEnrolling = false
                self.isEnrolled = true
                self.pipeline.stopCapture()
            }
        }
        reloadStatus()
    }

    var keychainNeedsAuthorization: Bool {
        hasStoredPassword && !keychainAuthorized
    }

    var isReadyToUnlock: Bool {
        NotchFaceUnlockSupport.isEnabled()
            && modelAvailable
            && isEnrolled
            && hasStoredPassword
            && keychainAuthorized
            && cameraPermission == .authorized
            && accessibilityGranted
    }

    func reloadStatus() {
        cameraPermission = AVCaptureDevice.authorizationStatus(for: .video)
        accessibilityGranted = AXIsProcessTrusted()
        modelAvailable = FaceUnlockVisionPipeline.bundledModelURL() != nil
        hasStoredPassword = NotchFaceUnlockKeychain.hasPassword()
        keychainAuthorized = hasStoredPassword && NotchFaceUnlockKeychain.canReadPasswordSilently()
        if let profile = NotchFaceUnlockProfile.load() {
            isEnrolled = !profile.embeddings.isEmpty
            pipeline.setEnrolledBank(profile.embeddings)
        } else {
            isEnrolled = false
            pipeline.setEnrolledBank([])
        }
    }

    func requestCameraPermission(completion: ((Bool) -> Void)? = nil) {
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            DispatchQueue.main.async {
                self?.cameraPermission = AVCaptureDevice.authorizationStatus(for: .video)
                completion?(granted)
            }
        }
    }

    func openAccessibilitySettings() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.accessibilityGranted = AXIsProcessTrusted()
        }
    }

    @discardableResult
    func saveLoginPassword(_ password: String) -> Bool {
        let ok = NotchFaceUnlockKeychain.savePassword(password)
        hasStoredPassword = NotchFaceUnlockKeychain.hasPassword()
        keychainAuthorized = hasStoredPassword && NotchFaceUnlockKeychain.canReadPasswordSilently()
        // If macOS still requires "Always Allow" for this build, trigger the
        // prompt right now on the unlocked desktop so it never stalls the lock screen.
        if ok, hasStoredPassword, !keychainAuthorized, !Self.isScreenLocked() {
            authorizeKeychainAccessOnDesktop()
        }
        return ok
    }

    /// Requests macOS Keychain "Always Allow" approval ONLY while the desktop is
    /// unlocked (never on the lock screen) so lock-screen unlocks are guaranteed
    /// non-blocking.
    func authorizeKeychainAccessOnDesktop(completion: ((Bool) -> Void)? = nil) {
        guard !Self.isScreenLocked() else {
            completion?(false)
            return
        }
        hasStoredPassword = NotchFaceUnlockKeychain.hasPassword()
        guard hasStoredPassword else {
            keychainAuthorized = false
            completion?(false)
            return
        }
        if NotchFaceUnlockKeychain.canReadPasswordSilently() {
            keychainAuthorized = true
            completion?(true)
            return
        }
        guard !isAuthorizingKeychain else { return }
        isAuthorizingKeychain = true
        DispatchQueue.global(qos: .userInitiated).async {
            let authorized = NotchFaceUnlockKeychain.authorizeOnDesktop()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isAuthorizingKeychain = false
                self.hasStoredPassword = NotchFaceUnlockKeychain.hasPassword()
                self.keychainAuthorized = authorized
                completion?(authorized)
            }
        }
    }

    /// Called once after app launch on an unlocked desktop so reinstalling or
    /// updating Vorssaint proactively obtains Keychain access before the user
    /// ever locks their Mac.
    func ensureKeychainAuthorizedOnLaunchIfNeeded() {
        guard !promptedLaunchAuthorization else { return }
        reloadStatus()
        guard NotchFaceUnlockSupport.isEnabled(),
              isEnrolled,
              hasStoredPassword,
              !keychainAuthorized,
              !Self.isScreenLocked() else {
            return
        }
        promptedLaunchAuthorization = true
        authorizeKeychainAccessOnDesktop()
    }

    func resetFaceData() {
        stopAll()
        NotchFaceUnlockProfile.delete()
        NotchFaceUnlockKeychain.deletePassword()
        reloadStatus()
        testResultText = ""
        enrollmentProgress = 0
    }

    /// Pre-loads and runs 1 warm-up pass on `SFace.mlmodelc` when the Mac locks
    /// so wake/hover inference executes in ~3ms on Apple Neural Engine.
    func prewarmModel() {
        guard NotchFaceUnlockSupport.isEnabled(), isEnrolled else { return }
        pipeline.prewarmModel()
    }

    /// Begins a Face ID scan over the lock screen or a visible screen saver.
    @discardableResult
    func startUnlockScan() -> Bool {
        reloadStatus()
        guard isReadyToUnlock,
              let surface = NotchService.shared.faceUnlockSurface,
              Self.isScreenLocked() || surface == .screenSaver else { return false }
        if stage.isActive { return true }

        let mode = NotchFaceUnlockSupport.mode()
        cancelPendingWork()
        scanGeneration += 1
        let generation = scanGeneration
        scanStartedOnScreenSaver = surface == .screenSaver

        pipeline.beginUnlock(mode: mode)
        updateStage(.scanning(livenessPrompt: mode == .liveness))

        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.scanGeneration == generation, self.stage.isActive else { return }
            if case .matched = self.stage { return }
            self.finishUnlockFailure(reason: "Not recognized")
        }
        timeoutWork = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + mode.scanTimeout, execute: timeout)
        return true
    }

    /// Starts guided 8-frame enrollment inside the Settings enrollment sheet.
    func startEnrollment() {
        reloadStatus()
        guard modelAvailable else {
            enrollmentHint = "Face model missing from app bundle"
            return
        }
        guard cameraPermission == .authorized else {
            requestCameraPermission { [weak self] granted in
                if granted { self?.startEnrollment() }
            }
            return
        }
        stopAll()
        isEnrolling = true
        enrollmentProgress = 0
        enrollmentHint = FaceUnlockVisionPipeline.enrollmentPrompt(for: 0)
        pipeline.beginEnrollment(target: enrollmentTarget)
    }

    /// Tests live recognition speed & cosine confidence in Settings (does not type password).
    func startLiveTest() {
        reloadStatus()
        guard modelAvailable, isEnrolled, cameraPermission == .authorized else {
            testResultText = "Enroll your face first"
            return
        }
        stopAll()
        isTesting = true
        testResultText = "Scanning…"
        let mode = NotchFaceUnlockSupport.mode()
        scanGeneration += 1
        let generation = scanGeneration

        pipeline.beginTest(mode: mode)

        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.scanGeneration == generation, self.isTesting else { return }
            self.stopAll()
            self.testResultText = "No match within \(String(format: "%.1fs", locale: Locale.current, mode.scanTimeout))"
        }
        timeoutWork = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + mode.scanTimeout, execute: timeout)
    }

    /// Immediately stops camera capture (turning off the green LED) and ALWAYS
    /// resets `stage` back to `.idle` so subsequent locks/wakes can scan again.
    /// Pass `notify: false` when the caller is already tearing down its overlay panel.
    func stopAll(notify: Bool = true) {
        cancelPendingWork()
        scanGeneration += 1
        isEnrolling = false
        isTesting = false
        pipeline.stopAll()
        if stage != .idle {
            stage = .idle
            if notify {
                onStageChanged?(.idle)
            }
        }
    }

    /// Marks the capture session to re-bind the FaceTime camera cleanly after
    /// display sleep or lid close, avoiding stale AVCaptureSession handles on wake.
    func invalidateCameraAfterSleep() {
        pipeline.invalidateCaptureSession()
    }

    private func cancelPendingWork() {
        timeoutWork?.cancel()
        timeoutWork = nil
        resetStageWork?.cancel()
        resetStageWork = nil
    }

    private func updateStage(_ newStage: NotchFaceUnlockStage) {
        guard stage != newStage else { return }
        stage = newStage
        onStageChanged?(newStage)
    }

    private func finishUnlockMatch(score: Float, latencyMs: Int) {
        guard case .scanning = stage else { return }
        cancelPendingWork()
        lastMatchScore = score
        lastMatchLatencyMs = latencyMs
        // Turn off the camera LED immediately on match!
        pipeline.stopAll()
        updateStage(.matched)

        let generation = scanGeneration
        // Hold the crisp green checkmark for ~240ms so the Dynamic Island
        // checkmark tick finishes smoothly right as macOS unlocks.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) { [weak self] in
            guard let self, self.scanGeneration == generation else { return }
            if self.scanStartedOnScreenSaver || NotchService.shared.faceUnlockSurface == .screenSaver {
                self.dismissScreenSaverAfterMatch(generation: generation)
            } else {
                self.injectStoredPasswordIfLocked()
            }
        }

        // Safety fallback: retract if macOS didn't unlock (e.g. wrong password).
        let fallback = DispatchWorkItem { [weak self] in
            guard let self, self.scanGeneration == generation else { return }
            if Self.isScreenLocked() || NotchService.shared.faceUnlockSurface == .screenSaver {
                self.finishUnlockFailure(reason: "Check password")
            } else {
                self.updateStage(.idle)
            }
        }
        resetStageWork = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: fallback)
    }

    private func finishUnlockFailure(reason: String) {
        cancelPendingWork()
        pipeline.stopAll()
        updateStage(.failed(reason: reason))

        let generation = scanGeneration
        let retract = DispatchWorkItem { [weak self] in
            guard let self, self.scanGeneration == generation else { return }
            self.updateStage(.idle)
        }
        resetStageWork = retract
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.05, execute: retract)
    }

    private func dismissScreenSaverAfterMatch(generation: Int) {
        guard AXIsProcessTrusted(), NotchService.shared.faceUnlockSurface != nil else { return }
        if NotchService.shared.faceUnlockSurface == .screenSaver {
            // Wake/dismiss ScreenSaverEngine with a real non-zero pointer delta
            // (zero-delta mouseMoved to the same pixel is ignored by macOS) and
            // restore the cursor immediately. Never send a character key that
            // could land in a password field or foreground app.
            if let location = CGEvent(source: nil)?.location,
               let source = CGEventSource(stateID: .hidSystemState) {
                let nudged = CGPoint(x: location.x + 3, y: location.y + 1)
                if let moveOut = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                                         mouseCursorPosition: nudged, mouseButton: .left) {
                    moveOut.setIntegerValueField(.mouseEventDeltaX, value: 3)
                    moveOut.setIntegerValueField(.mouseEventDeltaY, value: 1)
                    moveOut.post(tap: .cghidEventTap)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) {
                    if let moveBack = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                                              mouseCursorPosition: location, mouseButton: .left) {
                        moveBack.setIntegerValueField(.mouseEventDeltaX, value: -3)
                        moveBack.setIntegerValueField(.mouseEventDeltaY, value: -1)
                        moveBack.post(tap: .cghidEventTap)
                    }
                }
            }
        }
        // Give macOS a brief beat to reveal loginwindow's password field or
        // dismiss an unlocked screen saver before completing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
            self?.completeScreenSaverMatch(generation: generation, attemptsRemaining: 7)
        }
    }

    private func completeScreenSaverMatch(generation: Int, attemptsRemaining: Int) {
        guard scanGeneration == generation, stage == .matched else { return }
        let surface = NotchService.shared.faceUnlockSurface
        if surface == .lockScreen, Self.isScreenLocked() {
            injectStoredPasswordIfLocked()
        } else if surface == nil, !Self.isScreenLocked() {
            updateStage(.idle)
        } else if attemptsRemaining > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.completeScreenSaverMatch(generation: generation, attemptsRemaining: attemptsRemaining - 1)
            }
        } else if surface == .screenSaver, Self.isScreenLocked() {
            // On macOS 14+ (Sonoma/Sequoia/Tahoe), the aerial Screen Saver IS
            // the Lock Screen and often keeps `screenSaverRunning == true` until
            // the password unlocks the Mac. The pointer nudge above has already
            // focused loginwindow's password field, so submit the password now.
            injectStoredPasswordIfLocked()
        } else {
            finishUnlockFailure(reason: "Try again on the lock screen")
        }
    }

    private func injectStoredPasswordIfLocked() {
        guard Self.isScreenLocked(), AXIsProcessTrusted() else { return }
        let generation = scanGeneration
        DispatchQueue.global(qos: .userInteractive).async {
            guard Self.isScreenLocked() else { return }
            // Strictly non-interactive read (`allowUI: false`) off the main thread:
            // a macOS Keychain ACL modal can NEVER block or hang the lock screen.
            let password: String
            switch NotchFaceUnlockKeychain.readPasswordResult(allowUI: false) {
            case .value(let value):
                password = value
            case .interactionRequired:
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.scanGeneration == generation else { return }
                    self.keychainAuthorized = false
                    self.finishUnlockFailure(reason: "Authorize Keychain in Settings")
                }
                return
            case .notFound, .failed:
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.scanGeneration == generation else { return }
                    self.finishUnlockFailure(reason: "Check password in Settings")
                }
                return
            }

            let utf16 = Array(password.utf16)
            guard Self.isScreenLocked(), let source = CGEventSource(stateID: .hidSystemState) else { return }
            var mutableUnits = utf16
            defer {
                for i in mutableUnits.indices { mutableUnits[i] = 0 }
            }
            for unit in mutableUnits {
                // Stop immediately if Touch ID or another method unlocked
                // while the queued password submission was in flight.
                guard Self.isScreenLocked() else { return }
                var char = unit
                if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true) {
                    down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &char)
                    down.post(tap: .cghidEventTap)
                }
                if let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
                    up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &char)
                    up.post(tap: .cghidEventTap)
                }
                usleep(5_500)
            }
            usleep(30_000)
            guard Self.isScreenLocked() else { return }
            if let returnDown = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true) {
                returnDown.post(tap: .cghidEventTap)
            }
            if let returnUp = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false) {
                returnUp.post(tap: .cghidEventTap)
            }
        }
    }

    nonisolated static func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any],
              let locked = dict["CGSSessionScreenIsLocked"] as? Bool else {
            return false
        }
        return locked
    }
}

// MARK: - Dedicated Off-Main-Actor Camera + CoreML + Vision Pipeline

private final class FaceUnlockVisionPipeline: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private enum Mode {
        case none
        case unlock
        case enroll
        case test
    }

    let captureSession = AVCaptureSession()
    var onUnlockMatched: ((Float, Int) -> Void)?
    var onTestMatched: ((Float, Int) -> Void)?
    var onEnrollProgress: ((Int, String) -> Void)?
    var onEnrollCompleted: ((Int) -> Void)?

    private let cameraQueue = DispatchQueue(label: "com.vorssaint.faceunlock.camera", qos: .userInteractive)
    private let visionQueue = DispatchQueue(label: "com.vorssaint.faceunlock.vision", qos: .userInteractive)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false, .priorityRequestLow: false])
    private let videoOutput = AVCaptureVideoDataOutput()

    private var captureConfigured = false
    private var runtimeErrorObserver: NSObjectProtocol?
    private var captureWatchdogWork: DispatchWorkItem?
    private var framesReceivedInSession = 0
    private var mlModel: MLModel?
    private var modelLoadAttempted = false

    private let frameGateLock = NSLock()
    private var isProcessingFrame = false

    // Accessed strictly on `visionQueue`.
    private var activeMode: Mode = .none
    private var recognitionMode: NotchFaceUnlockMode = .fast
    private var enrolledBank: [[Float]] = []
    private var consecutiveMatches = 0
    private var scanStartedAt = Date()
    private var baselineEAR: CGFloat?
    private var baselineYaw: Double?
    private var baselinePitch: Double?
    private var livenessPassed = false
    private var enrollTarget = 8
    private var draftEmbeddings: [[Float]] = []
    private var lastEnrollCaptureAt = Date.distantPast

    static func bundledModelURL() -> URL? {
        if let compiled = Bundle.main.url(forResource: "SFace", withExtension: "mlmodelc") {
            return compiled
        }
        if let pkg = Bundle.main.url(forResource: "SFace", withExtension: "mlpackage") {
            return pkg
        }
        return nil
    }

    static func enrollmentPrompt(for captured: Int) -> String {
        switch captured {
        case 0...1: return "Look straight at the camera"
        case 2...3: return "Turn your head slightly left"
        case 4...5: return "Turn your head slightly right"
        case 6:     return "Tilt slightly up"
        default:    return "Hold steady — finishing up"
        }
    }

    func setEnrolledBank(_ bank: [[Float]]) {
        visionQueue.async { [weak self] in
            self?.enrolledBank = bank
        }
    }

    func prewarmModel() {
        visionQueue.async { [weak self] in
            guard let self, let model = self.ensureModelLoaded() else { return }
            if let dummy = try? MLMultiArray(shape: [1, 3, 112, 112], dataType: .float32),
               let provider = try? MLDictionaryFeatureProvider(dictionary: ["input": dummy]) {
                _ = try? model.prediction(from: provider)
            }
        }
    }

    func beginUnlock(mode: NotchFaceUnlockMode) {
        let start = Date()
        visionQueue.async { [weak self] in
            guard let self else { return }
            _ = self.ensureModelLoaded()
            self.activeMode = .unlock
            self.recognitionMode = mode
            self.consecutiveMatches = 0
            self.scanStartedAt = start
            self.baselineEAR = nil
            self.baselineYaw = nil
            self.baselinePitch = nil
            self.livenessPassed = (mode == .fast)
        }
        startCapture()
    }

    func beginTest(mode: NotchFaceUnlockMode) {
        let start = Date()
        visionQueue.async { [weak self] in
            guard let self else { return }
            _ = self.ensureModelLoaded()
            self.activeMode = .test
            self.recognitionMode = mode
            self.consecutiveMatches = 0
            self.scanStartedAt = start
            self.baselineEAR = nil
            self.baselineYaw = nil
            self.baselinePitch = nil
            self.livenessPassed = (mode == .fast)
        }
        startCapture()
    }

    func beginEnrollment(target: Int) {
        visionQueue.async { [weak self] in
            guard let self else { return }
            _ = self.ensureModelLoaded()
            self.activeMode = .enroll
            self.enrollTarget = max(4, target)
            self.draftEmbeddings = []
            self.lastEnrollCaptureAt = .distantPast
        }
        startCapture()
    }

    func stopAll() {
        visionQueue.async { [weak self] in
            self?.activeMode = .none
        }
        stopCapture()
    }

    func invalidateCaptureSession() {
        cameraQueue.async { [weak self] in
            guard let self else { return }
            self.captureWatchdogWork?.cancel()
            self.captureWatchdogWork = nil
            if self.captureSession.isRunning {
                self.captureSession.stopRunning()
            }
            self.resetCaptureInputsAndOutputs()
        }
    }

    func startCapture() {
        cameraQueue.async { [weak self] in
            guard let self else { return }
            self.captureWatchdogWork?.cancel()
            self.captureWatchdogWork = nil
            self.framesReceivedInSession = 0
            if !self.captureConfigured {
                self.configureCaptureSession()
            }
            guard self.captureConfigured else { return }
            if !self.captureSession.isRunning {
                self.captureSession.startRunning()
            }
            // Watchdog: if macOS woke from sleep with a stale camera handle and
            // delivered 0 frames after 0.85s, rebuild the capture session once.
            let watchdog = DispatchWorkItem { [weak self] in
                guard let self, self.captureSession.isRunning, self.framesReceivedInSession == 0 else { return }
                self.captureSession.stopRunning()
                self.resetCaptureInputsAndOutputs()
                self.configureCaptureSession()
                if self.captureConfigured {
                    self.captureSession.startRunning()
                }
            }
            self.captureWatchdogWork = watchdog
            self.cameraQueue.asyncAfter(deadline: .now() + 0.85, execute: watchdog)
        }
    }

    func stopCapture() {
        cameraQueue.async { [weak self] in
            guard let self else { return }
            self.captureWatchdogWork?.cancel()
            self.captureWatchdogWork = nil
            if self.captureSession.isRunning {
                self.captureSession.stopRunning()
            }
        }
    }

    private func resetCaptureInputsAndOutputs() {
        captureSession.beginConfiguration()
        for input in captureSession.inputs { captureSession.removeInput(input) }
        for output in captureSession.outputs { captureSession.removeOutput(output) }
        captureSession.commitConfiguration()
        captureConfigured = false
    }

    private func configureCaptureSession() {
        if runtimeErrorObserver == nil {
            runtimeErrorObserver = NotificationCenter.default.addObserver(
                forName: AVCaptureSession.runtimeErrorNotification,
                object: captureSession,
                queue: nil
            ) { [weak self] _ in
                self?.invalidateCaptureSession()
            }
        }
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external],
            mediaType: .video,
            position: .front
        )
        let device = discovery.devices.first ?? AVCaptureDevice.default(for: .video)
        guard let device, let input = try? AVCaptureDeviceInput(device: device) else { return }

        captureSession.beginConfiguration()
        if captureSession.canSetSessionPreset(.vga640x480) {
            captureSession.sessionPreset = .vga640x480
        }
        if captureSession.canAddInput(input) {
            captureSession.addInput(input)
        }
        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
        ]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: visionQueue)
        if captureSession.canAddOutput(videoOutput) {
            captureSession.addOutput(videoOutput)
        }
        captureSession.commitConfiguration()
        captureConfigured = true
    }

    private func ensureModelLoaded() -> MLModel? {
        if let mlModel { return mlModel }
        guard !modelLoadAttempted else { return nil }
        modelLoadAttempted = true
        guard let url = Self.bundledModelURL() else { return nil }
        let config = MLModelConfiguration()
        config.computeUnits = .all
        if url.pathExtension == "mlpackage" {
            guard let compiledURL = try? MLModel.compileModel(at: url),
                  let loaded = try? MLModel(contentsOf: compiledURL, configuration: config) else {
                return nil
            }
            mlModel = loaded
            return loaded
        }
        if let loaded = try? MLModel(contentsOf: url, configuration: config) {
            mlModel = loaded
            return loaded
        }
        return nil
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        cameraQueue.async { [weak self] in
            self?.framesReceivedInSession += 1
        }
        frameGateLock.lock()
        if isProcessingFrame {
            frameGateLock.unlock()
            return
        }
        isProcessingFrame = true
        frameGateLock.unlock()

        defer {
            frameGateLock.lock()
            isProcessingFrame = false
            frameGateLock.unlock()
        }
        processFrame(pixelBuffer)
    }

    private static func estimateCenterLuma(_ pixelBuffer: CVPixelBuffer) -> Float {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return 0.5 }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width >= 32, height >= 32 else { return 0.5 }

        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let xStart = width / 4
        let xEnd = (width * 3) / 4
        let yStart = height / 4
        let yEnd = (height * 3) / 4
        let stepX = max(1, (xEnd - xStart) / 16)
        let stepY = max(1, (yEnd - yStart) / 16)

        var sum: Double = 0
        var count = 0
        var y = yStart
        while y < yEnd {
            let rowOffset = y * bytesPerRow
            var x = xStart
            while x < xEnd {
                let px = rowOffset + x * 4
                let b = Double(ptr[px])
                let g = Double(ptr[px + 1])
                let r = Double(ptr[px + 2])
                sum += (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0
                count += 1
                x += stepX
            }
            y += stepY
        }
        return count > 0 ? Float(sum / Double(count)) : 0.5
    }

    private func preparedCIImage(from pixelBuffer: CVPixelBuffer) -> CIImage {
        let base = CIImage(cvPixelBuffer: pixelBuffer)
        let luma = Self.estimateCenterLuma(pixelBuffer)
        let comp = NotchFaceUnlockMath.lowLightCompensation(meanLuma: luma)
        guard comp.exposureEV > 0.05 else { return base }

        var output = base
        if let expFilter = CIFilter(name: "CIExposureAdjust") {
            expFilter.setValue(output, forKey: kCIInputImageKey)
            expFilter.setValue(comp.exposureEV, forKey: kCIInputEVKey)
            if let out = expFilter.outputImage { output = out }
        }
        if let gammaFilter = CIFilter(name: "CIGammaAdjust") {
            gammaFilter.setValue(output, forKey: kCIInputImageKey)
            gammaFilter.setValue(comp.gamma, forKey: "inputPower")
            if let out = gammaFilter.outputImage { output = out }
        }
        return output
    }

    private func extractFivePoints(
        from face: VNFaceObservation,
        imageWidth: CGFloat,
        imageHeight: CGFloat
    ) -> [CGPoint]? {
        guard let landmarks = face.landmarks else { return nil }
        let box = face.boundingBox

        func toTopDownPixel(_ pt: CGPoint) -> CGPoint {
            let nx = box.origin.x + pt.x * box.size.width
            let ny = box.origin.y + pt.y * box.size.height
            return CGPoint(x: nx * imageWidth, y: (1.0 - ny) * imageHeight)
        }

        func centroid(_ region: VNFaceLandmarkRegion2D?) -> CGPoint? {
            guard let pts = region?.normalizedPoints, !pts.isEmpty else { return nil }
            var sx: CGFloat = 0
            var sy: CGFloat = 0
            for p in pts {
                sx += p.x
                sy += p.y
            }
            return toTopDownPixel(CGPoint(x: sx / CGFloat(pts.count), y: sy / CGFloat(pts.count)))
        }

        guard let leftEye = centroid(landmarks.leftPupil) ?? centroid(landmarks.leftEye),
              let rightEye = centroid(landmarks.rightPupil) ?? centroid(landmarks.rightEye),
              let outerLips = landmarks.outerLips?.normalizedPoints, outerLips.count >= 4 else {
            return nil
        }
        let nosePoint: CGPoint
        if let nosePts = landmarks.nose?.normalizedPoints, !nosePts.isEmpty {
            let tip = nosePts.min(by: { $0.y < $1.y }) ?? nosePts[nosePts.count / 2]
            nosePoint = toTopDownPixel(tip)
        } else if let crest = centroid(landmarks.noseCrest) {
            nosePoint = crest
        } else {
            return nil
        }

        guard let leftLip = outerLips.min(by: { $0.x < $1.x }),
              let rightLip = outerLips.max(by: { $0.x < $1.x }) else {
            return nil
        }
        return [leftEye, rightEye, nosePoint, toTopDownPixel(leftLip), toTopDownPixel(rightLip)]
    }

    private func renderAlignedFaceBytes(
        image: CIImage,
        fivePointsTopDown: [CGPoint],
        extraDimForAugmentation: Bool = false
    ) -> [UInt8]? {
        let imgH = image.extent.height
        let dim = CGFloat(NotchFaceUnlockMath.inputDimension)

        let srcCI = fivePointsTopDown.map { CGPoint(x: $0.x, y: imgH - $0.y) }
        let dstCI = NotchFaceUnlockMath.canonicalFivePoints.map { CGPoint(x: $0.x, y: dim - $0.y) }
        guard let affine = NotchFaceUnlockMath.estimateSimilarityTransform(from: srcCI, to: dstCI) else {
            return nil
        }

        var warped = image.transformed(by: affine)
        if extraDimForAugmentation {
            if let exp = CIFilter(name: "CIExposureAdjust") {
                exp.setValue(warped, forKey: kCIInputImageKey)
                exp.setValue(-0.75, forKey: kCIInputEVKey)
                if let out = exp.outputImage { warped = out }
            }
            if let gam = CIFilter(name: "CIGammaAdjust") {
                gam.setValue(warped, forKey: kCIInputImageKey)
                gam.setValue(1.38, forKey: "inputPower")
                if let out = gam.outputImage { warped = out }
            }
        }

        let side = NotchFaceUnlockMath.inputDimension
        var rgba = [UInt8](repeating: 0, count: side * side * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        rgba.withUnsafeMutableBytes { buf in
            guard let ptr = buf.baseAddress else { return }
            ciContext.render(
                warped,
                toBitmap: ptr,
                rowBytes: side * 4,
                bounds: CGRect(x: 0, y: 0, width: side, height: side),
                format: .RGBA8,
                colorSpace: colorSpace
            )
        }
        return rgba
    }

    private func computeEmbedding(fromRGBA rgba: [UInt8], model: MLModel) -> [Float]? {
        let side = NotchFaceUnlockMath.inputDimension
        let planeSize = side * side
        guard rgba.count == planeSize * 4,
              let inputArray = try? MLMultiArray(shape: [1, 3, side as NSNumber, side as NSNumber], dataType: .float32) else {
            return nil
        }
        let dst = inputArray.dataPointer.assumingMemoryBound(to: Float.self)
        for i in 0..<planeSize {
            let p = i * 4
            dst[i] = Float(rgba[p])
            dst[planeSize + i] = Float(rgba[p + 1])
            dst[planeSize * 2 + i] = Float(rgba[p + 2])
        }

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: ["input": inputArray]),
              let prediction = try? model.prediction(from: provider),
              let output = prediction.featureValue(for: "embedding")?.multiArrayValue else {
            return nil
        }

        let count = output.count
        var raw = [Float](repeating: 0, count: count)
        if output.dataType == .float32 {
            let ptr = output.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<count { raw[i] = ptr[i] }
        } else if output.dataType == .float16 {
            let ptr = output.dataPointer.assumingMemoryBound(to: Float16.self)
            for i in 0..<count { raw[i] = Float(ptr[i]) }
        } else {
            for i in 0..<count { raw[i] = output[i].floatValue }
        }
        return NotchFaceUnlockMath.l2Normalize(raw)
    }

    private func updateLivenessState(for face: VNFaceObservation) {
        guard !livenessPassed else { return }
        if let leftPts = face.landmarks?.leftEye?.normalizedPoints,
           let rightPts = face.landmarks?.rightEye?.normalizedPoints,
           let leftEAR = NotchFaceUnlockMath.eyeAspectRatio(points: leftPts),
           let rightEAR = NotchFaceUnlockMath.eyeAspectRatio(points: rightPts) {
            let avgEAR = (leftEAR + rightEAR) * 0.5
            if let base = baselineEAR {
                if avgEAR < base * 0.76 {
                    livenessPassed = true
                    return
                }
                baselineEAR = max(base, avgEAR)
            } else {
                baselineEAR = avgEAR
            }
        }
        if let yaw = face.yaw?.doubleValue {
            if let baseYaw = baselineYaw {
                if abs(yaw - baseYaw) >= 0.085 {
                    livenessPassed = true
                    return
                }
            } else {
                baselineYaw = yaw
            }
        }
        if let pitch = face.pitch?.doubleValue {
            if let basePitch = baselinePitch {
                if abs(pitch - basePitch) >= 0.085 {
                    livenessPassed = true
                    return
                }
            } else {
                baselinePitch = pitch
            }
        }
    }

    private func processFrame(_ pixelBuffer: CVPixelBuffer) {
        guard activeMode != .none else { return }
        guard let model = ensureModelLoaded() else { return }

        let image = preparedCIImage(from: pixelBuffer)
        let request = VNDetectFaceLandmarksRequest()
        request.constellation = .constellation76Points
        let handler = VNImageRequestHandler(ciImage: image, orientation: .up, options: [:])
        guard (try? handler.perform([request])) != nil,
              let faces = request.results, !faces.isEmpty else {
            consecutiveMatches = 0
            return
        }

        let validFaces = faces.filter { NotchFaceUnlockMath.isValidFaceBoundingBox($0.boundingBox) }
        guard let face = validFaces.max(by: { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }) else {
            consecutiveMatches = 0
            return
        }

        guard let fivePoints = extractFivePoints(from: face, imageWidth: image.extent.width, imageHeight: image.extent.height),
              let alignedRGBA = renderAlignedFaceBytes(image: image, fivePointsTopDown: fivePoints),
              let embedding = computeEmbedding(fromRGBA: alignedRGBA, model: model) else {
            return
        }

        switch activeMode {
        case .none:
            return

        case .enroll:
            let now = Date()
            guard now.timeIntervalSince(lastEnrollCaptureAt) >= 0.24 else { return }
            if let prev = draftEmbeddings.last,
               NotchFaceUnlockMath.cosineSimilarity(prev, embedding) > 0.985,
               now.timeIntervalSince(lastEnrollCaptureAt) < 0.70 {
                return
            }
            lastEnrollCaptureAt = now
            draftEmbeddings.append(embedding)
            if let dimRGBA = renderAlignedFaceBytes(image: image, fivePointsTopDown: fivePoints, extraDimForAugmentation: true),
               let dimEmb = computeEmbedding(fromRGBA: dimRGBA, model: model) {
                draftEmbeddings.append(dimEmb)
            }

            let stepCount = draftEmbeddings.count / 2
            if stepCount >= enrollTarget {
                let finalBank = draftEmbeddings
                activeMode = .none
                let profile = NotchFaceUnlockProfile(version: 1, createdAt: Date(), embeddings: finalBank)
                try? NotchFaceUnlockProfile.save(profile)
                enrolledBank = finalBank
                onEnrollCompleted?(finalBank.count)
            } else {
                onEnrollProgress?(stepCount, Self.enrollmentPrompt(for: stepCount))
            }

        case .unlock, .test:
            let score = NotchFaceUnlockMath.bestMatchScore(embedding: embedding, bank: enrolledBank)
            if recognitionMode == .liveness {
                updateLivenessState(for: face)
            }

            if score >= recognitionMode.similarityThreshold {
                consecutiveMatches += 1
            } else {
                consecutiveMatches = 0
            }

            guard consecutiveMatches >= recognitionMode.requiredConsecutiveMatches, livenessPassed else {
                return
            }

            let latencyMs = max(1, Int(Date().timeIntervalSince(scanStartedAt) * 1000))
            let current = activeMode
            activeMode = .none
            if current == .unlock {
                onUnlockMatched?(score, latencyMs)
            } else {
                onTestMatched?(score, latencyMs)
            }
        }
    }
}
