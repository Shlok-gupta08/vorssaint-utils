// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import AVFoundation
import SwiftUI

/// Settings card for convenience Face ID Unlock embedded in Dynamic Island →
/// Privacy & Lock Screen. Includes explicit security disclosure, Fast vs
/// Liveness mode selection, permission status, guided 8-frame enrollment sheet,
/// Keychain password storage, and live speed testing.
struct NotchFaceUnlockSettingsCard: View {
    @AppStorage(DefaultsKey.notchLockScreen) private var lockScreen = false
    @AppStorage(DefaultsKey.notchFaceUnlockEnabled) private var enabled = false
    @AppStorage(DefaultsKey.notchFaceUnlockMode) private var modeRaw = NotchFaceUnlockMode.fast.rawValue
    @AppStorage(DefaultsKey.notchFaceUnlockAutoScan) private var autoScan = true
    @AppStorage(DefaultsKey.notchFaceUnlockAutoRetries) private var autoRetries = 1
    @AppStorage(DefaultsKey.notchFaceUnlockWarningAcknowledged) private var warningAcknowledged = false
    @AppStorage(DefaultsKey.notchFaceUnlockAllowExternalCameras) private var allowExternalCameras = false
    @AppStorage(DefaultsKey.notchFaceUnlockDarkRoomFillLight) private var darkRoomFillLight = false
    @ObservedObject private var service = NotchFaceUnlockService.shared
    @State private var showEnrollSheet = false
    @State private var showFirstTimeWarning = false
    @State private var pendingWarningAction: PendingWarningAction?

    private enum PendingWarningAction {
        case enableFeature
        case openSetup
    }

    private var mode: NotchFaceUnlockMode {
        NotchFaceUnlockMode(rawValue: modeRaw) ?? .fast
    }

    var body: some View {
        SettingsCard(title: "Face ID Unlock") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "faceid")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(enabled ? Color(red: 0.24, green: 0.84, blue: 0.52) : Color.secondary)
                        .frame(width: 22)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Convenience Face Unlock")
                            .font(.body.weight(.medium))
                        Text("Instantly scans on wake or lid open (both Lock Screen and Screen Saver). After locking manually or starting the screen saver, move your cursor to the notch or floating island to activate Face ID.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { enabled },
                        set: { newValue in
                            if newValue {
                                if !warningAcknowledged {
                                    pendingWarningAction = .enableFeature
                                    showFirstTimeWarning = true
                                } else {
                                    activateFaceUnlock()
                                }
                            } else {
                                enabled = false
                                service.stopAll()
                            }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }

                // Continuous, always-visible security disclaimer
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.orange)
                        .padding(.top, 1)
                    Text("Convenience feature only — uses your Mac's 2D camera, not hardware Secure Enclave or TrueDepth Face ID. Even with blink liveness enabled, never rely on webcam unlock on shared or high-security Macs. Your login password is stored locally in macOS Keychain (never synced to iCloud) and entered only while locked.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.orange.opacity(0.24), lineWidth: 0.75)
                }

                if enabled {
                    Divider()

                    // 2-tier Protection Mode Selector with clear per-tier detection breakdown
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Protection Level")
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            Picker("", selection: $modeRaw) {
                                ForEach(NotchFaceUnlockMode.allCases) { item in
                                    Text(item.title).tag(item.rawValue)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .frame(maxWidth: 210)
                        }

                        // Detailed explanation card for the selected tier
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Image(systemName: tierIcon(for: mode))
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(tierTint(for: mode))
                                Text(mode.title)
                                    .font(.subheadline.weight(.semibold))
                                Text(mode.tierSummary)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(tierTint(for: mode))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(tierTint(for: mode).opacity(0.14), in: Capsule())
                                Spacer(minLength: 0)
                            }

                            Text(mode.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)

                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(mode.defenseHighlights, id: \.self) { bullet in
                                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                                        Image(systemName: "checkmark.shield.fill")
                                            .font(.system(size: 10))
                                            .foregroundStyle(tierTint(for: mode))
                                        Text(bullet)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                            .padding(.top, 2)
                        }
                        .padding(11)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(tierTint(for: mode).opacity(0.24), lineWidth: 0.75)
                        }
                    }

                    // Auto-scan toggle
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Auto-scan on wake & lid open")
                                .font(.subheadline.weight(.medium))
                            Text("Start Face ID immediately when the display wakes or the lid opens on the Lock Screen or Screen Saver. Turn off to scan only by hovering over the notch or floating island.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: $autoScan)
                            .labelsHidden()
                            .toggleStyle(.switch)
                    }

                    // Dark-room bright white screen light toggle (applies to both Fast & Liveness)
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Dark-room screen light")
                                .font(.subheadline.weight(.medium))
                            Text("Lights up your screen in bright white during scans in very dark rooms so your face and eyes stay visible. Works in both Fast and Liveness modes; keep off if you prefer no screen brightening.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: $darkRoomFillLight)
                            .labelsHidden()
                            .toggleStyle(.switch)
                    }

                    // Auto-retry slider (Off, 1, 2, 3)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Auto-retry on failure")
                                    .font(.subheadline.weight(.medium))
                                Text("Automatically scans again if face recognition misses.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(autoRetries == 0 ? "Off" : (autoRetries == 1 ? "1 retry" : "\(autoRetries) retries"))
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(autoRetries == 0 ? Color.secondary : Color.accentColor)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background((autoRetries == 0 ? Color.primary.opacity(0.06) : Color.accentColor.opacity(0.14)),
                                            in: Capsule())
                        }
                        Slider(
                            value: Binding(
                                get: { Double(min(3, max(0, autoRetries))) },
                                set: { autoRetries = Int($0.rounded()) }
                            ),
                            in: 0...3,
                            step: 1
                        )
                        HStack {
                            Text("Off")
                            Spacer()
                            Text("1")
                            Spacer()
                            Text("2")
                            Spacer()
                            Text("3")
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    }

                    // Physical camera hardware binding
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Allow external physical webcams")
                                .font(.subheadline.weight(.medium))
                            Text("Built-in Mac camera is locked by default. Turn on for USB or Studio Display cameras — OBS and virtual camera software remain blocked.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: $allowExternalCameras)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .onChange(of: allowExternalCameras) { _, _ in
                                service.refreshCameraSelection()
                            }
                    }

                    Divider()

                    // Status & permission checklist
                    VStack(alignment: .leading, spacing: 8) {
                        statusRow(
                            title: "Face Model",
                            ok: service.modelAvailable,
                            okText: "SFace Ready (Neural Engine)",
                            missingText: "Model Missing"
                        )
                        statusRow(
                            title: "Camera Permission",
                            ok: service.cameraPermission == .authorized,
                            okText: "Granted",
                            missingText: "Required",
                            actionTitle: "Grant"
                        ) {
                            service.requestCameraPermission()
                        }
                        statusRow(
                            title: "Accessibility Permission",
                            ok: service.accessibilityGranted,
                            okText: "Granted",
                            missingText: "Required to unlock",
                            actionTitle: "Open Settings"
                        ) {
                            service.openAccessibilitySettings()
                        }
                        statusRow(
                            title: "Enrolled Face",
                            ok: service.isEnrolled,
                            okText: "Enrolled",
                            missingText: "Not enrolled"
                        )
                        statusRow(
                            title: "Keychain Login Password",
                            ok: service.hasStoredPassword && service.keychainAuthorized,
                            okText: "Ready",
                            missingText: service.hasStoredPassword ? "Needs authorization" : "Not set",
                            actionTitle: service.keychainNeedsAuthorization
                                ? (service.isAuthorizingKeychain ? "Authorizing…" : "Authorize")
                                : nil
                        ) {
                            service.authorizeKeychainAccessOnDesktop()
                        }
                    }

                    if service.keychainNeedsAuthorization {
                        HStack(alignment: .center, spacing: 10) {
                            Image(systemName: "key.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.orange)
                            Text("Authorize Keychain access while your Mac is unlocked, or use Re-enroll / Password… to save your Mac login password. This keeps your enrolled face and does not rewrite an older credential's permissions. macOS may require Keychain approval.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button(service.isAuthorizingKeychain ? "Authorizing…" : "Authorize Now") {
                                service.authorizeKeychainAccessOnDesktop()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(service.isAuthorizingKeychain)
                        }
                        .padding(10)
                        .background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(.orange.opacity(0.26), lineWidth: 0.75)
                        }
                    }

                    if !service.keychainAuthorizationError.isEmpty {
                        Text(service.keychainAuthorizationError)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    // Action bar
                    HStack(spacing: 10) {
                        Button {
                            if !warningAcknowledged {
                                pendingWarningAction = .openSetup
                                showFirstTimeWarning = true
                            } else {
                                showEnrollSheet = true
                            }
                        } label: {
                            Label(service.isEnrolled ? "Re-enroll / Password…" : "Set Up Face ID…", systemImage: "faceid")
                        }
                        .buttonStyle(.borderedProminent)

                        if service.isEnrolled {
                            Button {
                                if service.isTesting {
                                    service.stopAll()
                                } else {
                                    service.startLiveTest()
                                }
                            } label: {
                                Label(service.isTesting ? "Stop Test" : "Test Recognition", systemImage: service.isTesting ? "stop.circle" : "bolt.fill")
                            }
                            .buttonStyle(.bordered)
                        }

                        Spacer()

                        if service.isEnrolled || service.hasStoredPassword {
                            Button(role: .destructive) {
                                service.resetFaceData()
                            } label: {
                                Text("Reset")
                            }
                            .buttonStyle(.bordered)
                        }
                    }

                    if !service.testResultText.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: service.testResultText.hasPrefix("Matched")
                                  ? "checkmark.circle.fill"
                                  : service.testResultText.hasPrefix("Blocked")
                                  ? "shield.slash.fill" : "info.circle")
                                .foregroundStyle(service.testResultText.hasPrefix("Matched")
                                                 ? Color.green
                                                 : service.testResultText.hasPrefix("Blocked")
                                                 ? Color.orange : Color.secondary)
                            Text(service.testResultText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .onAppear {
            service.reloadStatus()
        }
        .sheet(isPresented: $showFirstTimeWarning) {
            NotchFaceUnlockSecurityWarningSheet(
                onCancel: {
                    pendingWarningAction = nil
                    showFirstTimeWarning = false
                },
                onAccept: {
                    warningAcknowledged = true
                    showFirstTimeWarning = false
                    let action = pendingWarningAction
                    pendingWarningAction = nil
                    switch action {
                    case .enableFeature:
                        activateFaceUnlock()
                    case .openSetup:
                        showEnrollSheet = true
                    case .none:
                        break
                    }
                }
            )
        }
        .sheet(isPresented: $showEnrollSheet, onDismiss: {
            service.stopAll()
            service.reloadStatus()
        }) {
            NotchFaceUnlockEnrollmentSheet(service: service)
        }
    }

    private func activateFaceUnlock() {
        enabled = true
        if !lockScreen {
            lockScreen = true
        }
        service.reloadStatus()
        if service.keychainNeedsAuthorization {
            service.authorizeKeychainAccessOnDesktop()
        }
    }

    private func tierIcon(for tier: NotchFaceUnlockMode) -> String {
        switch tier {
        case .fast: return "bolt.fill"
        case .liveness: return "eye.fill"
        }
    }

    private func tierTint(for tier: NotchFaceUnlockMode) -> Color {
        switch tier {
        case .fast: return .blue
        case .liveness: return .purple
        }
    }

    private func statusRow(
        title: String,
        ok: Bool,
        okText: String,
        missingText: String,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle.dashed")
                .font(.system(size: 13))
                .foregroundStyle(ok ? .green : .orange)
                .frame(width: 16)
            Text(title)
                .font(.caption.weight(.medium))
            Spacer()
            if !ok, let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            } else {
                Text(ok ? okText : missingText)
                    .font(.caption)
                    .foregroundStyle(ok ? Color.secondary : Color.orange)
            }
        }
    }
}

/// Proper first-time security disclosure modal shown before Convenience Face ID
/// can be turned on or enrolled for the first time.
private struct NotchFaceUnlockSecurityWarningSheet: View {
    let onCancel: () -> Void
    let onAccept: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(.orange)
                    .frame(width: 44, height: 44)
                    .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Before Enabling Convenience Face ID")
                        .font(.title3.weight(.bold))
                    Text("Please read how 2D camera unlock works on macOS.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 12) {
                warningItem(
                    icon: "camera.metering.spot",
                    tint: .orange,
                    title: "2D Webcam — Not Apple Hardware Face ID",
                    body: "Macs do not have an infrared TrueDepth sensor or third-party Secure Enclave unlock API. Recognition uses your 2D webcam."
                )
                warningItem(
                    icon: "shield.lefthalf.filled",
                    tint: .blue,
                    title: "Protection Tiers & Real-World Limits",
                    body: "Liveness mode (full eye blink) plus hardware camera lock significantly raises protection against still photos, phone screens, and virtual cameras, but no software-only webcam check matches Touch ID against a determined attacker."
                )
                warningItem(
                    icon: "key.fill",
                    tint: .green,
                    title: "Local-Only Keychain Storage",
                    body: "Your login password is stored strictly in this Mac's local Keychain (never synced to iCloud) and is only entered while the Mac is locked. Face embeddings stay privately on-device."
                )
                warningItem(
                    icon: "person.2.slash.fill",
                    tint: .red,
                    title: "Recommended for Personal Desks Only",
                    body: "Do not enable Convenience Face ID on shared, unattended, or high-security computers. Use Touch ID or your password instead."
                )
            }
            .padding(14)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            HStack {
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("I Understand — Continue", action: onAccept)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 470)
    }

    private func warningItem(icon: String, tint: Color, title: String, body: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(body)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Guided Face ID enrollment + Keychain login password sheet.
private struct NotchFaceUnlockEnrollmentSheet: View {
    @ObservedObject var service: NotchFaceUnlockService
    @Environment(\.dismiss) private var dismiss
    @State private var passwordInput = ""
    @State private var passwordSavedBanner = false

    private let faceIDGreen = Color(red: 0.24, green: 0.90, blue: 0.56)

    var body: some View {
        VStack(spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Set Up Convenience Face ID")
                        .font(.title3.weight(.semibold))
                    Text("Captures 8 angles plus medium-light variants locally on your Mac.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") {
                    service.stopAll()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }

            // Circular mirrored live camera preview with emerald progress ring
            ZStack {
                Circle()
                    .fill(Color.black.opacity(0.85))
                    .frame(width: 196, height: 196)

                if service.isEnrolling || service.isTesting {
                    FaceUnlockCameraPreview(session: service.previewSession)
                        .frame(width: 184, height: 184)
                        .clipShape(Circle())
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: service.isEnrolled ? "checkmark.circle.fill" : "faceid")
                            .font(.system(size: 46, weight: .light))
                            .foregroundStyle(service.isEnrolled ? faceIDGreen : .white.opacity(0.75))
                        Text(service.isEnrolled ? "Face Enrolled" : "Ready to Scan")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.78))
                    }
                }

                // Background track
                Circle()
                    .stroke(Color.white.opacity(0.14), lineWidth: 5)
                    .frame(width: 204, height: 204)

                // Active progress arc
                Circle()
                    .trim(from: 0, to: CGFloat(service.enrollmentProgress) / CGFloat(max(1, service.enrollmentTarget)))
                    .stroke(faceIDGreen, style: StrokeStyle(lineWidth: 5.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: 204, height: 204)
                    .animation(.spring(response: 0.35, dampingFraction: 0.8), value: service.enrollmentProgress)
            }
            .padding(.top, 4)

            Text(service.isEnrolling ? service.enrollmentHint : (service.isEnrolled ? "Face templates stored privately on this Mac." : "Click Start Scan and move your head gently."))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)

            HStack(spacing: 10) {
                Button {
                    if service.isEnrolling {
                        service.stopAll()
                    } else {
                        service.startEnrollment()
                    }
                } label: {
                    Label(service.isEnrolling ? "Stop Scan" : (service.isEnrolled ? "Re-scan Face" : "Start Face Scan"),
                          systemImage: service.isEnrolling ? "stop.fill" : "camera.viewfinder")
                }
                .buttonStyle(.borderedProminent)
                .tint(faceIDGreen)

                if service.isEnrolled && !service.isEnrolling {
                    Button {
                        if service.isTesting {
                            service.stopAll()
                        } else {
                            service.startLiveTest()
                        }
                    } label: {
                        Label(service.isTesting ? "Stop Test" : "Test Speed", systemImage: "bolt.fill")
                    }
                    .buttonStyle(.bordered)
                }
            }

            if !service.testResultText.isEmpty {
                Text(service.testResultText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(service.testResultText.hasPrefix("Matched") ? Color.green : Color.secondary)
            }

            Divider()

            // Local Keychain login password input
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("macOS Login Password")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    if service.hasStoredPassword {
                        if service.keychainAuthorized {
                            Label("Saved & authorized", systemImage: "lock.shield.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        } else {
                            Button(service.isAuthorizingKeychain ? "Authorizing…" : "Authorize Keychain") {
                                service.authorizeKeychainAccessOnDesktop()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .disabled(service.isAuthorizingKeychain)
                        }
                    }
                }
                HStack(spacing: 8) {
                    SecureField(service.hasStoredPassword ? "Enter new password to update" : "Enter Mac login password", text: $passwordInput)
                        .textFieldStyle(.roundedBorder)
                    Button("Save") {
                        if service.saveLoginPassword(passwordInput) {
                            passwordInput = ""
                            passwordSavedBanner = true
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(passwordInput.isEmpty)
                }
                if !service.keychainAuthorizationError.isEmpty {
                    Text(service.keychainAuthorizationError)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if passwordSavedBanner {
                    Text("Saved locally to macOS Keychain (device-only, never synced to iCloud).")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }
        }
        .padding(22)
        .frame(width: 440)
        .onAppear {
            service.reloadStatus()
        }
        .onDisappear {
            service.stopAll()
        }
    }
}

/// Live mirrored `AVCaptureVideoPreviewLayer` backed by `NotchFaceUnlockService.previewSession`.
private struct FaceUnlockCameraPreview: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> CameraPreviewNSView {
        let view = CameraPreviewNSView()
        view.previewLayer.session = session
        return view
    }

    func updateNSView(_ nsView: CameraPreviewNSView, context: Context) {
        if nsView.previewLayer.session !== session {
            nsView.previewLayer.session = session
        }
    }

    final class CameraPreviewNSView: NSView {
        let previewLayer = AVCaptureVideoPreviewLayer()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            previewLayer.videoGravity = .resizeAspectFill
            // Mirror horizontally like FaceTime so turning left/right feels natural.
            previewLayer.setAffineTransform(CGAffineTransform(scaleX: -1, y: 1))
            layer?.addSublayer(previewLayer)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            previewLayer.frame = bounds
            CATransaction.commit()
        }
    }
}
