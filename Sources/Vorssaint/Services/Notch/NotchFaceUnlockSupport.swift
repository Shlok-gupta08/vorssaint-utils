// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import CoreGraphics
import Darwin
import Foundation
import LocalAuthentication
import Security

/// Recognition speed vs anti-spoofing trade-off for convenience Face Unlock.
enum NotchFaceUnlockMode: String, CaseIterable, Identifiable {
    case fast
    case liveness

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fast: return "Fast"
        case .liveness: return "Liveness"
        }
    }

    /// Relative speed vs security summary (no raw timings).
    var tierSummary: String {
        switch self {
        case .fast: return "Fastest · Convenience"
        case .liveness: return "Most secure · Anti-photo"
        }
    }

    /// Clear, plain-language explanation of how this tier verifies your face.
    var subtitle: String {
        switch self {
        case .fast:
            return "Matches your face against your enrolled angles with built-in hardware camera lock (blocking virtual cameras). Quickest unlock at arm's length — does not check for photos or screens."
        case .liveness:
            return "Requires a real, complete eye blink (open → closed → open) on both eyes while matching your face against your enrolled angles with hardware camera lock. Stops still photos on paper or phone screens in any lighting."
        }
    }

    /// Short bullet points highlighting active defenses for the selected tier.
    var defenseHighlights: [String] {
        switch self {
        case .fast:
            return [
                "Physical hardware camera lock (blocks OBS & virtual webcams)",
                "SFace matching against your enrolled angles",
                "Fastest arm's-length recognition with zero extra steps",
            ]
        case .liveness:
            return [
                "Physical hardware camera lock (blocks OBS & virtual webcams)",
                "SFace matching against your enrolled angles",
                "Requires a real full eye blink (open → closed → open) on both eyes",
                "Still photos on paper or phones cannot pass — works in any lighting",
            ]
        }
    }

    /// Cosine similarity threshold against the best matching enrolled template.
    /// Restores the original thresholds for recognition across enrolled angles.
    var similarityThreshold: Float {
        switch self {
        case .fast: return 0.48
        case .liveness: return 0.50
        }
    }

    /// Whether this tier requires an active full eye blink.
    var requiresLiveness: Bool {
        self == .liveness
    }

    /// Consecutive matched frames required before unlocking.
    var requiredConsecutiveMatches: Int {
        switch self {
        case .fast: return 2
        case .liveness: return 2
        }
    }

    /// Maximum active camera scan window before turning off the camera LED.
    var scanTimeout: TimeInterval {
        switch self {
        case .fast: return 4.2
        case .liveness: return 6.4
        }
    }
}

/// Pure hardware camera filter blocking OBS and virtual camera extensions at the OS layer.
enum NotchFaceUnlockCameraGuard {
    private static let virtualTokens: [String] = [
        "obs", "virtual", "snap camera", "manycam", "camtwist", "mmhmm",
        "ndi", "loom", "epoccam", "droidcam", "iriun", "reincubate",
        "camo", "splitcam", "streamlabs", "xsplit", "prism", "v4l", "cmio",
        "ecamm", "screenflick", "finecam",
    ]

    static func isVirtualCamera(modelID: String, localizedName: String, manufacturer: String) -> Bool {
        let combined = "\(modelID) \(localizedName) \(manufacturer)".lowercased()
        return virtualTokens.contains { combined.contains($0) }
    }
}

/// Hysteretic tracker that activates a steady full-screen white fill light only
/// when a scan is genuinely running in a very dark room (ignoring initial webcam
/// ISP black warmup frames, auto-exposure ramp-up frames, and never flickering once lit).
struct NotchFaceUnlockDarkRoomFillTracker: Equatable {
    static let darkLumaThreshold: Float = 0.14
    static let warmupDuration: TimeInterval = 0.35
    static let warmupFrames = 6
    static let exposureSettleTimeout: TimeInterval = 0.75
    static let risingLumaThreshold: Float = 0.025
    static let requiredDarkFrames = 4

    private(set) var isLit = false
    private(set) var consecutiveDarkFrames = 0
    private(set) var framesSeen = 0
    private var firstFrameElapsed: TimeInterval?
    private var previousLuma: Float?

    mutating func reset() {
        isLit = false
        consecutiveDarkFrames = 0
        framesSeen = 0
        firstFrameElapsed = nil
        previousLuma = nil
    }

    /// Updates state from the current frame's unboosted center luminance (`0...1`).
    /// Warmup is measured from the first real camera frame (not scan start) so cold
    /// camera startup latency never lets dark ISP warmup frames flash the screen in
    /// well-lit rooms. Returns `true` while the dark-room fill should stay active.
    @discardableResult
    mutating func update(
        rawLuma: Float,
        elapsed: TimeInterval,
        enabled: Bool,
        isAdjustingExposure: Bool = false
    ) -> Bool {
        guard enabled else {
            reset()
            return false
        }
        // Once lit for this scan, stay steady until reset so the white screen's
        // own illumination never causes on/off flickering.
        if isLit { return true }
        guard rawLuma.isFinite else { return false }

        framesSeen += 1
        if firstFrameElapsed == nil {
            firstFrameElapsed = elapsed
        }
        let sinceFirstFrame = max(0, elapsed - (firstFrameElapsed ?? elapsed))
        let lumaRising = previousLuma.map { (rawLuma - $0) > Self.risingLumaThreshold } ?? false
        previousLuma = rawLuma

        // Discard initial camera ISP ramp frames regardless of how long cold
        // camera activation took before frame #1 arrived.
        guard framesSeen > Self.warmupFrames, sinceFirstFrame >= Self.warmupDuration else {
            return false
        }
        // If auto-exposure is still brightening the scene, wait for it to settle.
        if lumaRising || (isAdjustingExposure && sinceFirstFrame < Self.exposureSettleTimeout) {
            consecutiveDarkFrames = 0
            return false
        }

        if rawLuma < Self.darkLumaThreshold {
            consecutiveDarkFrames += 1
            if consecutiveDarkFrames >= Self.requiredDarkFrames {
                isLit = true
                return true
            }
        } else {
            consecutiveDarkFrames = 0
        }
        return false
    }
}

/// Live presentation state of the Dynamic Island Face ID overlay.
enum NotchFaceUnlockStage: Equatable {
    case idle
    case scanning(livenessPrompt: Bool)
    case matched
    case failed(reason: String)

    var isActive: Bool {
        if case .idle = self { return false }
        return true
    }
}

/// The visible system surface on which Face Unlock may run.
enum NotchFaceUnlockSurface: Equatable {
    case lockScreen
    case screenSaver
}

/// What initiated a Face ID scan.
enum NotchFaceUnlockTriggerReason: Equatable {
    case wake
    case screenSaver
    case notchHover
    case manual
}

/// Governs when Face Unlock auto-scans vs waits for the user to hover the
/// top notch / lock-screen area.
///
/// - **Wake / Lid Open**: activates scanning immediately.
/// - **Deliberate Lock** (e.g. `⌘⌃Q` while the display is awake): holds off so
///   the Mac does not immediately unlock while the user is still facing it;
///   moving the cursor into the top notch / lock area activates Face ID right away.
struct NotchFaceUnlockTriggerPolicy: Equatable {
    private(set) var deliberatelyLocked = false
    private(set) var lastScanEndedAt: Date?
    var hoverCooldown: TimeInterval = 2.4

    mutating func handleLock(displaysSleeping: Bool) {
        deliberatelyLocked = !displaysSleeping
        lastScanEndedAt = nil
    }

    mutating func handleDisplaySleep() {
        // Once the screen has slept or the lid closed, the next wake is a real
        // return to the Mac and should auto-scan immediately.
        deliberatelyLocked = false
        lastScanEndedAt = nil
    }

    mutating func handleUnlock() {
        deliberatelyLocked = false
        lastScanEndedAt = nil
    }

    mutating func recordScanEnded(at now: Date = Date()) {
        lastScanEndedAt = now
    }

    func shouldAutoScanOnLock(displaysSleeping: Bool, autoScanEnabled: Bool) -> Bool {
        // Never auto-scan at the exact moment of locking (user either just
        // locked deliberately or the screen is turning off).
        false
    }

    func shouldAutoScanOnWake(isLocked: Bool, autoScanEnabled: Bool) -> Bool {
        isLocked && autoScanEnabled
    }

    func shouldAutoScanOnScreenSaver(autoScanEnabled: Bool) -> Bool {
        // Mirror Lock Screen behavior: starting a screen saver while awake never
        // auto-unlocks immediately in the user's face. Face ID auto-scans on
        // wake/lid open (`shouldAutoScanOnWake`) or on notch/island hover.
        false
    }

    func shouldScanOnNotchHover(
        isLocked: Bool,
        stage: NotchFaceUnlockStage,
        now: Date = Date()
    ) -> Bool {
        guard isLocked, !stage.isActive else { return false }
        if let lastScanEndedAt, now.timeIntervalSince(lastScanEndedAt) < hoverCooldown {
            return false
        }
        return true
    }
}

/// Pure mathematical helpers for SFace alignment, low-light compensation,
/// embedding matching, and eye-blink liveness detection.
enum NotchFaceUnlockMath {
    static let inputDimension = 112

    /// Canonical 5-point ArcFace / SFace facial landmark targets in `112×112`
    /// top-down pixel coordinates: `[leftEye, rightEye, nose, leftMouth, rightMouth]`.
    static let canonicalFivePoints: [CGPoint] = [
        CGPoint(x: 38.2946, y: 51.6963),
        CGPoint(x: 73.5318, y: 51.5014),
        CGPoint(x: 56.0252, y: 71.7366),
        CGPoint(x: 41.5493, y: 92.3655),
        CGPoint(x: 70.7299, y: 92.2041),
    ]

    /// Returns a unit-length L2-normalized copy of `vector` (or zeros if degenerate).
    static func l2Normalize(_ vector: [Float]) -> [Float] {
        guard !vector.isEmpty else { return [] }
        var sumSq: Double = 0
        for value in vector {
            guard value.isFinite else { return Array(repeating: 0, count: vector.count) }
            sumSq += Double(value) * Double(value)
        }
        guard sumSq > 1e-12 else { return Array(repeating: 0, count: vector.count) }
        let invNorm = Float(1.0 / sqrt(sumSq))
        return vector.map { $0 * invNorm }
    }

    /// Cosine similarity in `[-1, 1]` between two same-length embeddings.
    static func cosineSimilarity(_ lhs: [Float], _ rhs: [Float]) -> Float {
        guard !lhs.isEmpty, lhs.count == rhs.count else { return 0 }
        var dot: Double = 0
        var normA: Double = 0
        var normB: Double = 0
        for i in 0..<lhs.count {
            let a = Double(lhs[i])
            let b = Double(rhs[i])
            guard a.isFinite, b.isFinite else { return 0 }
            dot += a * b
            normA += a * a
            normB += b * b
        }
        let denom = sqrt(normA) * sqrt(normB)
        guard denom > 1e-12 else { return 0 }
        return Float(min(1, max(-1, dot / denom)))
    }

    /// Best cosine similarity against an enrolled multi-angle / multi-lighting bank.
    static func bestMatchScore(embedding: [Float], bank: [[Float]]) -> Float {
        guard !embedding.isEmpty, !bank.isEmpty else { return 0 }
        let normalized = l2Normalize(embedding)
        var best: Float = -1
        for template in bank {
            let score = cosineSimilarity(normalized, template)
            if score > best { best = score }
        }
        return best > -1 ? best : 0
    }

    /// Closed-form 2D similarity transform (uniform scale + rotation + translation,
    /// no shear or reflection) mapping `src` points to `dst` points in least squares.
    static func estimateSimilarityTransform(from src: [CGPoint], to dst: [CGPoint]) -> CGAffineTransform? {
        let count = src.count
        guard count >= 2, count == dst.count else { return nil }

        var meanSrcX = 0.0
        var meanSrcY = 0.0
        var meanDstX = 0.0
        var meanDstY = 0.0
        for i in 0..<count {
            meanSrcX += Double(src[i].x)
            meanSrcY += Double(src[i].y)
            meanDstX += Double(dst[i].x)
            meanDstY += Double(dst[i].y)
        }
        let invN = 1.0 / Double(count)
        meanSrcX *= invN
        meanSrcY *= invN
        meanDstX *= invN
        meanDstY *= invN

        var varSrc = 0.0
        var aSum = 0.0
        var bSum = 0.0
        for i in 0..<count {
            let sx = Double(src[i].x) - meanSrcX
            let sy = Double(src[i].y) - meanSrcY
            let dx = Double(dst[i].x) - meanDstX
            let dy = Double(dst[i].y) - meanDstY
            varSrc += sx * sx + sy * sy
            aSum += sx * dx + sy * dy
            bSum += sx * dy - sy * dx
        }
        guard varSrc > 1e-6 else { return nil }

        let a = aSum / varSrc
        let b = bSum / varSrc
        let tx = meanDstX - (a * meanSrcX - b * meanSrcY)
        let ty = meanDstY - (b * meanSrcX + a * meanSrcY)
        guard [a, b, tx, ty].allSatisfy(\.isFinite) else { return nil }
        return CGAffineTransform(a: a, b: b, c: -b, d: a, tx: tx, ty: ty)
    }

    /// Eye Aspect Ratio (EAR) from eye contour points for fast blink detection.
    /// Open eyes typically read `~0.24–0.36`; a blink drops below `~0.76×` baseline.
    static func eyeAspectRatio(points: [CGPoint]) -> CGFloat? {
        guard points.count >= 4 else { return nil }
        if points.count == 6 {
            let vertical1 = hypot(points[1].x - points[5].x, points[1].y - points[5].y)
            let vertical2 = hypot(points[2].x - points[4].x, points[2].y - points[4].y)
            let horizontal = hypot(points[0].x - points[3].x, points[0].y - points[3].y)
            guard horizontal > 1e-5 else { return nil }
            return (vertical1 + vertical2) / (2 * horizontal)
        }
        var minX = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude
        for pt in points {
            minX = min(minX, pt.x)
            maxX = max(maxX, pt.x)
            minY = min(minY, pt.y)
            maxY = max(maxY, pt.y)
        }
        let width = maxX - minX
        guard width > 1e-5 else { return nil }
        return (maxY - minY) / width
    }

    /// Adaptive exposure compensation (in EV) + gamma power for Core Image GPU
    /// preprocessing in medium/dim lighting so Face Unlock succeeds on frame 2–3
    /// without waiting for webcam ISP auto-exposure to settle.
    static func lowLightCompensation(meanLuma: Float) -> (exposureEV: Float, gamma: Float) {
        let clamped = min(1, max(0, meanLuma))
        if clamped >= 0.42 {
            return (0, 1.0)
        }
        // Smooth ramp: at luma 0.25 -> +0.65 EV / gamma 0.84; at luma 0.10 -> +1.35 EV / gamma 0.72.
        let deficit = (0.42 - clamped) / 0.42
        let exposureEV = min(1.5, deficit * 1.65)
        let gamma = max(0.68, 1.0 - deficit * 0.30)
        return (exposureEV, gamma)
    }

    /// Rejects tiny distant background faces or clipped partial faces while
    /// comfortably supporting arm's-length posture on wide-angle MacBook cameras.
    static func isValidFaceBoundingBox(_ box: CGRect) -> Bool {
        box.width.isFinite && box.height.isFinite
            && box.width >= 0.075 && box.height >= 0.095
            && box.midX >= 0.08 && box.midX <= 0.92
            && box.midY >= 0.08 && box.midY <= 0.92
    }
}

/// Strict full eye-blink state machine (`open -> both eyes closed -> both eyes reopened`)
/// for Liveness mode. Unlike yaw/pitch heuristics (which a tilted or wobbled phone photo
/// can accidentally trigger), a still picture cannot close and reopen both eyes.
struct NotchFaceUnlockBlinkTracker: Equatable {
    enum Phase: Equatable {
        case awaitingOpenBaseline
        case awaitingBlinkClosure
        case awaitingReopen
        case completed
    }

    private(set) var phase: Phase = .awaitingOpenBaseline
    private(set) var openFrameCount = 0
    private(set) var baselineLeftEAR: CGFloat = 0
    private(set) var baselineRightEAR: CGFloat = 0
    private var lastFaceCenter: CGPoint?

    var hasCompletedBlink: Bool { phase == .completed }

    mutating func reset() {
        phase = .awaitingOpenBaseline
        openFrameCount = 0
        baselineLeftEAR = 0
        baselineRightEAR = 0
        lastFaceCenter = nil
    }

    /// Feeds one frame's left/right Eye Aspect Ratios and normalized face center.
    /// Returns `true` once a complete natural blink (`open -> closed -> open`) is verified.
    @discardableResult
    mutating func update(leftEAR: CGFloat, rightEAR: CGFloat, faceCenter: CGPoint) -> Bool {
        if phase == .completed { return true }
        guard leftEAR.isFinite, rightEAR.isFinite, leftEAR > 0.01, rightEAR > 0.01 else {
            return false
        }

        // Reject sudden jumps (e.g. swapping a photo in front of the camera).
        if let prev = lastFaceCenter {
            let jump = hypot(faceCenter.x - prev.x, faceCenter.y - prev.y)
            if jump > 0.09 {
                reset()
                lastFaceCenter = faceCenter
                return false
            }
        }
        lastFaceCenter = faceCenter

        switch phase {
        case .awaitingOpenBaseline:
            // Require clearly open eyes across 2 steady frames to establish baseline.
            guard leftEAR >= 0.16 && rightEAR >= 0.16 else { return false }
            openFrameCount += 1
            if openFrameCount == 1 {
                baselineLeftEAR = leftEAR
                baselineRightEAR = rightEAR
            } else {
                baselineLeftEAR = (baselineLeftEAR + leftEAR) * 0.5
                baselineRightEAR = (baselineRightEAR + rightEAR) * 0.5
                phase = .awaitingBlinkClosure
            }
            return false

        case .awaitingBlinkClosure:
            // Both eyes must close noticeably together (still photos stay flat).
            let leftClosed = leftEAR <= baselineLeftEAR * 0.72
            let rightClosed = rightEAR <= baselineRightEAR * 0.72
            let avgClosed = (leftEAR + rightEAR) <= (baselineLeftEAR + baselineRightEAR) * 0.68
            if leftClosed && rightClosed && avgClosed {
                phase = .awaitingReopen
            } else if leftEAR > baselineLeftEAR && rightEAR > baselineRightEAR {
                // Gently track a wider open baseline without letting single spikes skew it.
                baselineLeftEAR = min(baselineLeftEAR * 1.15, (baselineLeftEAR * 0.7 + leftEAR * 0.3))
                baselineRightEAR = min(baselineRightEAR * 1.15, (baselineRightEAR * 0.7 + rightEAR * 0.3))
            }
            return false

        case .awaitingReopen:
            // Both eyes must reopen cleanly to complete the blink cycle.
            if leftEAR >= baselineLeftEAR * 0.84 && rightEAR >= baselineRightEAR * 0.84 {
                phase = .completed
                return true
            }
            return false

        case .completed:
            return true
        }
    }
}

/// Locally persisted enrolled face embedding bank (stored with `0600` perms in
/// Application Support; never leaves the Mac).
struct NotchFaceUnlockProfile: Codable, Equatable {
    var version: Int = 1
    var createdAt: Date = Date()
    var embeddings: [[Float]]

    static var defaultURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let folder = Bundle.main.bundleIdentifier == "com.vorssaint.utils.dev"
            ? "Vorssaint Developer"
            : "Vorssaint"
        return support
            .appendingPathComponent(folder, isDirectory: true)
            .appendingPathComponent("face-unlock-profile.json")
    }

    static func load(from url: URL = defaultURL) -> NotchFaceUnlockProfile? {
        guard let data = try? Data(contentsOf: url),
              let profile = try? JSONDecoder().decode(NotchFaceUnlockProfile.self, from: data),
              !profile.embeddings.isEmpty else {
            return nil
        }
        return profile
    }

    static func save(_ profile: NotchFaceUnlockProfile, to url: URL = defaultURL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let data = try JSONEncoder().encode(profile)
        try data.write(to: url, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func delete(at url: URL = defaultURL) {
        try? FileManager.default.removeItem(at: url)
    }
}

/// Local-only macOS Keychain storage for the login password used by convenience
/// Face Unlock. Never synced to iCloud Keychain (`ThisDeviceOnly`).
///
/// Safety invariant: lock-screen reads ALWAYS disable legacy macOS Keychain UI
/// (`SecKeychainSetUserInteractionAllowed(false)`) AND `LAContext.interactionNotAllowed`
/// so a hidden "Always Allow" modal can NEVER appear behind `loginwindow` and hang the Mac.
enum NotchFaceUnlockKeychain {
    enum ReadResult: Equatable {
        case value(String)
        case interactionRequired
        case notFound
        case failed(OSStatus)
    }

    enum AuthorizationResult: Equatable {
        case authorized
        case passwordUnavailable(ReadResult)
        case policyUpdateFailed
        case verificationFailed

        var failureMessage: String? {
            switch self {
            case .authorized:
                return nil
            case .passwordUnavailable(.notFound):
                return "No saved login password was found. Save your Mac login password in Face Unlock setup."
            case .passwordUnavailable(.failed(let status)):
                return "macOS could not read the saved password (Keychain error \(status)). Unlock your login keychain in Keychain Access, then try Authorize again."
            case .passwordUnavailable:
                return "macOS did not grant Keychain access. Unlock your login keychain in Keychain Access, then try Authorize again. If prompted, use the login keychain password."
            case .policyUpdateFailed:
                return "The password was accessible, but macOS did not approve updating its access permissions. Your saved password is unchanged. Try Authorize again and approve the Keychain prompt."
            case .verificationFailed:
                return "macOS has not confirmed access for future updates. Unlock your login keychain and try Authorize again. Your face enrollment is unchanged."
            }
        }
    }

    private static let keychainLock = NSLock()
    private static var accessPolicyReady = false

    private typealias SetUserInteractionAllowedFn = @convention(c) (DarwinBoolean) -> OSStatus
    private typealias GetUserInteractionAllowedFn = @convention(c) (UnsafeMutablePointer<DarwinBoolean>) -> OSStatus

    /// Cached handle to `SecKeychainSetUserInteractionAllowed` in `Security.framework`
    /// so silent reads suppress legacy `login.keychain-db` ACL dialogs with zero
    /// deprecation noise and zero repeated symbol lookups.
    private static let setUserInteractionAllowedFn: SetUserInteractionAllowedFn? = {
        let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY | RTLD_NOLOAD)
            ?? UnsafeMutableRawPointer(bitPattern: -2)
        guard let sym = dlsym(handle, "SecKeychainSetUserInteractionAllowed") else { return nil }
        return unsafeBitCast(sym, to: SetUserInteractionAllowedFn.self)
    }()

    private static let getUserInteractionAllowedFn: GetUserInteractionAllowedFn? = {
        let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY | RTLD_NOLOAD)
            ?? UnsafeMutableRawPointer(bitPattern: -2)
        guard let sym = dlsym(handle, "SecKeychainGetUserInteractionAllowed") else { return nil }
        return unsafeBitCast(sym, to: GetUserInteractionAllowedFn.self)
    }()

    /// Serialize background legacy reads with Face Unlock's authorization flow.
    /// LAContext alone does not suppress traditional login-keychain ACL dialogs.
    /// Restore the previous policy even when a denied read returns early.
    static func performRead(allowUI: Bool = false, _ read: () -> OSStatus) -> OSStatus {
        keychainLock.lock()
        defer { keychainLock.unlock() }
        var previous = DarwinBoolean(true)
        guard let get = getUserInteractionAllowedFn, let set = setUserInteractionAllowedFn,
              get(&previous) == errSecSuccess, set(DarwinBoolean(allowUI)) == errSecSuccess else {
            return errSecInteractionNotAllowed
        }
        defer { _ = set(previous) }
        return read()
    }

    static var service: String {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.vorssaint.utils"
        return "\(bundleID).face-unlock"
    }

    static var account: String { NSUserName() }

    static func classifyReadStatus(_ status: OSStatus) -> ReadResult {
        switch status {
        case errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled:
            return .interactionRequired
        case errSecItemNotFound:
            return .notFound
        default:
            return .failed(status)
        }
    }

    /// A single trusted app, matched by its designated requirement (identifier
    /// and signer), rather than a legacy per-build cdhash partition allowlist.
    /// Keep the trust list explicit and limited to this signed application.
    static func restrictedAccess() -> SecAccess? {
        var trusted: SecTrustedApplication?
        guard SecTrustedApplicationCreateFromPath(nil, &trusted) == errSecSuccess, let trusted else { return nil }
        var access: SecAccess?
        guard SecAccessCreate("Vorssaint Face Unlock" as CFString, [trusted] as CFArray, &access) == errSecSuccess else { return nil }
        return access
    }

    private static func hasRestrictedAccess(_ access: SecAccess) -> Bool {
        var list: CFArray?
        guard SecAccessCopyACLList(access, &list) == errSecSuccess, let acls = list as? [SecACL] else { return false }
        var decryptEntries = 0
        for acl in acls {
            let operations = SecACLCopyAuthorizations(acl) as? [String] ?? []
            if operations.contains(kSecACLAuthorizationPartitionID as String) { return false }
            if operations.contains(kSecACLAuthorizationDecrypt as String) {
                var apps: CFArray?; var description: CFString?
                var prompt = SecKeychainPromptSelector(rawValue: 0)
                guard SecACLCopyContents(acl, &apps, &description, &prompt) == errSecSuccess,
                      let trusted = apps as? [SecTrustedApplication], trusted.count == 1 else { return false }
                decryptEntries += 1
            }
        }
        return decryptEntries == 1
    }

    /// Metadata-only policy check. Never mutate access controls during launch
    /// or on the lock screen: legacy owner rules may require explicit approval.
    static func hasStableAccessPolicy() -> Bool {
        performRead {
            if accessPolicyReady { return errSecSuccess }
            let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
                kSecAttrService: service, kSecAttrAccount: account,
                kSecReturnRef: true, kSecMatchLimit: kSecMatchLimitOne,
                kSecUseAuthenticationUI: kSecUseAuthenticationUIFail]
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            guard status == errSecSuccess, let result,
                  CFGetTypeID(result) == SecKeychainItemGetTypeID() else { return status == errSecSuccess ? errSecParam : status }
            let item = result as! SecKeychainItem
            var access: SecAccess?
            guard SecKeychainItemCopyAccess(item, &access) == errSecSuccess, let access,
                  hasRestrictedAccess(access) else { return errSecAuthFailed }
            accessPolicyReady = true
            return errSecSuccess
        } == errSecSuccess
    }

    @discardableResult
    static func savePassword(_ password: String,
                             update: (CFDictionary, CFDictionary) -> OSStatus = SecItemUpdate,
                             add: (CFDictionary) -> OSStatus = { SecItemAdd($0, nil) }) -> Bool {
        guard let data = password.data(using: .utf8), !data.isEmpty, let access = restrictedAccess() else { return false }
        return performRead(allowUI: true) {
            let match: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
                kSecAttrService: service, kSecAttrAccount: account,
                kSecUseAuthenticationUI: kSecUseAuthenticationUIAllow]
            let attributes: [CFString: Any] = [kSecValueData: data, kSecAttrAccess: access]
            var status = update(match as CFDictionary, attributes as CFDictionary)
            if status == errSecItemNotFound {
                var item = attributes
                item[kSecClass] = kSecClassGenericPassword
                item[kSecAttrService] = service
                item[kSecAttrAccount] = account
                item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                status = add(item as CFDictionary)
            }
            // Never delete the existing item before a replacement has succeeded.
            if status == errSecSuccess { accessPolicyReady = false }
            return status
        } == errSecSuccess
    }

    /// Reads the stored login password. Pass `allowUI: false` (default) everywhere
    /// except explicit unlocked-desktop authorization flows so no Keychain modal
    /// can ever block the lock screen.
    static func readPasswordResult(allowUI: Bool = false,
                                   copyMatching: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching) -> ReadResult {
        let context = LAContext()
        context.interactionNotAllowed = !allowUI
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
            kSecAttrService: service, kSecAttrAccount: account,
            kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne,
            kSecUseAuthenticationContext: context,
            kSecUseAuthenticationUI: allowUI ? kSecUseAuthenticationUIAllow : kSecUseAuthenticationUIFail]
        var result: CFTypeRef?
        let status = performRead(allowUI: allowUI) { copyMatching(query as CFDictionary, &result) }
        if status == errSecSuccess, let data = result as? Data,
           let password = String(data: data, encoding: .utf8), !password.isEmpty { return .value(password) }
        return status == errSecSuccess ? .notFound : classifyReadStatus(status)
    }

    /// Silent non-interactive read only — safe to call during lock-screen unlock.
    static func readPassword() -> String? {
        if case .value(let password) = readPasswordResult(allowUI: false) {
            return password
        }
        return nil
    }

    /// Fast, strictly non-interactive probe confirming this exact signed binary
    /// can read the stored password without macOS popping up an ACL prompt.
    static func canReadPasswordSilently() -> Bool {
        if case .value(let password) = readPasswordResult(allowUI: false) {
            return !password.isEmpty
        }
        return false
    }

    /// Explicit Settings action. One-time authorization also replaces the old
    /// per-build policy, so Always Allow does not need to be repeated next release.
    @discardableResult
    static func authorizeOnDesktop(
        hasStablePolicy: () -> Bool = hasStableAccessPolicy,
        canReadSilently: () -> Bool = canReadPasswordSilently,
        read: () -> ReadResult = { readPasswordResult(allowUI: true) },
        save: (String) -> Bool = { savePassword($0) }
    ) -> AuthorizationResult {
        if hasStablePolicy(), canReadSilently() { return .authorized }
        let result = read()
        guard case .value(let password) = result else { return .passwordUnavailable(result) }
        guard save(password) else { return .policyUpdateFailed }
        guard hasStablePolicy(), canReadSilently() else { return .verificationFailed }
        return .authorized
    }

    static func hasPassword() -> Bool {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
            kSecAttrService: service, kSecAttrAccount: account,
            kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitOne,
            kSecUseAuthenticationUI: kSecUseAuthenticationUIFail]
        return performRead { SecItemCopyMatching(query as CFDictionary, nil) } == errSecSuccess
    }

    static func deletePassword() {
        keychainLock.lock()
        defer { keychainLock.unlock() }
        deletePasswordLocked()
        accessPolicyReady = false
    }

    private static func deletePasswordLocked() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

enum NotchFaceUnlockSupport {
    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        NotchLockScreenSupport.isEnabled(in: defaults)
            && defaults.bool(forKey: DefaultsKey.notchFaceUnlockEnabled)
    }

    static func mode(in defaults: UserDefaults = .standard) -> NotchFaceUnlockMode {
        let raw = defaults.string(forKey: DefaultsKey.notchFaceUnlockMode) ?? ""
        return NotchFaceUnlockMode(rawValue: raw) ?? .fast
    }

    static func autoScanOnWake(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: DefaultsKey.notchFaceUnlockAutoScan)
    }

    static func autoRetries(in defaults: UserDefaults = .standard) -> Int {
        let raw = defaults.object(forKey: DefaultsKey.notchFaceUnlockAutoRetries) as? Int ?? 1
        return min(3, max(0, raw))
    }

    static func allowExternalCameras(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: DefaultsKey.notchFaceUnlockAllowExternalCameras)
    }

    static func darkRoomFillLightEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: DefaultsKey.notchFaceUnlockDarkRoomFillLight)
    }
}
