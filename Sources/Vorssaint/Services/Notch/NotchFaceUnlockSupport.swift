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
    case balanced
    case liveness

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fast: return "Fast"
        case .balanced: return "Balanced"
        case .liveness: return "Liveness"
        }
    }

    /// Relative speed vs security summary (no raw timings).
    var tierSummary: String {
        switch self {
        case .fast: return "Fastest · Basic convenience"
        case .balanced: return "More secure · Slightly slower"
        case .liveness: return "Most secure · Slowest"
        }
    }

    /// Clear, plain-language explanation of how this tier verifies your face.
    var subtitle: String {
        switch self {
        case .fast:
            return "Matches your face right away using passive AI screen/photo spoof filtering and hardware camera lock (blocking virtual cameras). Quickest unlock, lowest spoof protection."
        case .balanced:
            return "No blinking or movement required. Briefly flashes a subtle, randomized color light from your screen and checks how it reflects across your nose, cheeks, and room background to tell a real 3D face apart from a flat photo or phone screen, paired with passive AI spoof filtering."
        case .liveness:
            return "Combines passive AI spoof filtering, randomized 3D screen-light reflection, and an active natural eye blink or gentle head turn check before unlocking. Strongest protection against photos and video replays."
        }
    }

    /// Short bullet points highlighting active defenses for the selected tier.
    var defenseHighlights: [String] {
        switch self {
        case .fast:
            return [
                "Physical hardware camera lock (blocks OBS & virtual webcams)",
                "Passive AI print & screen recapture filter",
            ]
        case .balanced:
            return [
                "Physical hardware camera lock (blocks OBS & virtual webcams)",
                "Passive AI print & screen recapture filter",
                "Randomized 3D screen-light reflection check (no action needed)",
            ]
        case .liveness:
            return [
                "Physical hardware camera lock (blocks OBS & virtual webcams)",
                "Passive AI print & screen recapture filter",
                "Randomized 3D screen-light reflection check",
                "Active natural blink or subtle head-turn verification",
            ]
        }
    }

    /// Cosine similarity threshold against the enrolled SFace embedding bank.
    /// OpenCV Zoo's official SFace cosine threshold is 0.363; 0.48–0.50 provides
    /// strong rejection of non-enrolled faces while remaining reliable in medium light.
    var similarityThreshold: Float {
        switch self {
        case .fast: return 0.48
        case .balanced: return 0.50
        case .liveness: return 0.50
        }
    }

    /// Minimum MiniFASNetV2 real-face probability (`0...1`) required to pass passive PAD.
    var passiveSpoofThreshold: Float {
        switch self {
        case .fast: return 0.38
        case .balanced: return 0.52
        case .liveness: return 0.52
        }
    }

    /// Whether this tier performs the randomized chromatic screen-flash 3D check.
    var usesScreenFlash: Bool {
        switch self {
        case .fast: return false
        case .balanced, .liveness: return true
        }
    }

    /// Whether this tier requires an active blink or head movement.
    var requiresLiveness: Bool {
        self == .liveness
    }

    /// Consecutive matched frames required before unlocking.
    var requiredConsecutiveMatches: Int {
        switch self {
        case .fast: return 2
        case .balanced: return 2
        case .liveness: return 2
        }
    }

    /// Maximum active camera scan window before turning off the camera LED.
    var scanTimeout: TimeInterval {
        switch self {
        case .fast: return 4.2
        case .balanced: return 5.2
        case .liveness: return 6.4
        }
    }
}

/// Randomized chromatic hue used by the Balanced & Liveness screen-flash 3D check.
enum NotchFaceUnlockFlashHue: CaseIterable, Equatable {
    case cyan
    case magenta
    case amber

    /// Linear RGB triple (`0...1`) displayed in the soft upper-screen pulse.
    var rgb: (r: Double, g: Double, b: Double) {
        switch self {
        case .cyan: return (0.16, 0.92, 1.00)
        case .magenta: return (1.00, 0.22, 0.84)
        case .amber: return (1.00, 0.74, 0.14)
        }
    }

    /// Signed chromatic projection for this hue: positive when a reflected pixel
    /// shifts toward this exact randomized color rather than neutral exposure change.
    func chromaticProjection(dr: Float, dg: Float, db: Float) -> Float {
        switch self {
        case .cyan:
            return (dg + db) * 0.5 - dr
        case .magenta:
            return (dr + db) * 0.5 - dg
        case .amber:
            return (dr + dg) * 0.5 - db
        }
    }
}

/// Active screen-flash presentation state shared between the vision pipeline and UI.
struct NotchFaceUnlockFlashState: Equatable {
    let hue: NotchFaceUnlockFlashHue
    let opacity: Double
}

/// Mean linear RGB (`0...1`) sampled in four regions of a raw webcam frame.
struct NotchFaceUnlockPhotometricSample: Equatable {
    let nose: (r: Float, g: Float, b: Float)
    let leftCheek: (r: Float, g: Float, b: Float)
    let rightCheek: (r: Float, g: Float, b: Float)
    let background: (r: Float, g: Float, b: Float)

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.nose.r == rhs.nose.r && lhs.nose.g == rhs.nose.g && lhs.nose.b == rhs.nose.b
            && lhs.leftCheek.r == rhs.leftCheek.r && lhs.leftCheek.g == rhs.leftCheek.g && lhs.leftCheek.b == rhs.leftCheek.b
            && lhs.rightCheek.r == rhs.rightCheek.r && lhs.rightCheek.g == rhs.rightCheek.g && lhs.rightCheek.b == rhs.rightCheek.b
            && lhs.background.r == rhs.background.r && lhs.background.g == rhs.background.g && lhs.background.b == rhs.background.b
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

/// Pure photometric 3D reflection evaluation for randomized screen-flash anti-spoofing.
enum NotchFaceUnlockPhotometricMath {
    /// Scales flash opacity gently by ambient room brightness so it stays comfortable
    /// in a dark room while producing a measurable tint in normal office lighting.
    static func adaptiveOpacity(for ambientLuma: Float) -> Double {
        let clamped = max(0, min(1, Double(ambientLuma)))
        return 0.38 + clamped * 0.24
    }

    /// Evaluates whether a flashed frame shows genuine 3D chromatic reflection
    /// along the randomized flash hue compared against the pre-flash baseline
    /// and the distant room background.
    static func evaluate(
        baseline: NotchFaceUnlockPhotometricSample,
        flashed: NotchFaceUnlockPhotometricSample,
        hue: NotchFaceUnlockFlashHue,
        ambientLuma: Float
    ) -> (passed: Bool, score: Float) {
        let noseShift = hue.chromaticProjection(
            dr: flashed.nose.r - baseline.nose.r,
            dg: flashed.nose.g - baseline.nose.g,
            db: flashed.nose.b - baseline.nose.b
        )
        let leftShift = hue.chromaticProjection(
            dr: flashed.leftCheek.r - baseline.leftCheek.r,
            dg: flashed.leftCheek.g - baseline.leftCheek.g,
            db: flashed.leftCheek.b - baseline.leftCheek.b
        )
        let rightShift = hue.chromaticProjection(
            dr: flashed.rightCheek.r - baseline.rightCheek.r,
            dg: flashed.rightCheek.g - baseline.rightCheek.g,
            db: flashed.rightCheek.b - baseline.rightCheek.b
        )
        let bgShift = hue.chromaticProjection(
            dr: flashed.background.r - baseline.background.r,
            dg: flashed.background.g - baseline.background.g,
            db: flashed.background.b - baseline.background.b
        )

        let faceShift = noseShift * 0.44 + (leftShift + rightShift) * 0.28
        // Subtracting background shift cancels global auto-exposure/AWB drift
        // AND catches flat screens where the displayed "background" lies on the
        // same physical plane as the face.
        let depthDifferential = faceShift - bgShift
        // Real 3D noses/cheeks reflect slightly unevenly across angled surfaces
        // compared to a uniform flat planar reflection.
        let surfaceSpread = abs(noseShift - (leftShift + rightShift) * 0.5)
            + abs(leftShift - rightShift) * 0.5

        let score = depthDifferential + min(surfaceSpread, 0.03) * 0.25
        // Required signal scales gently downward in brighter rooms where screen
        // contribution is smaller relative to ambient illumination.
        let requiredScore: Float = ambientLuma > 0.55 ? 0.0085 : 0.012
        // By inverse-square falloff, a real 3D face near the display reflects
        // substantially more screen tint than the distant room behind it.
        let passesDepthRatio = bgShift <= 0.008 || faceShift >= bgShift * 1.45
        let passed = faceShift > 0.0075
            && depthDifferential > requiredScore * 0.72
            && score >= requiredScore
            && passesDepthRatio
        return (passed, score)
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

    /// Rejects tiny distant background faces or clipped partial faces.
    static func isValidFaceBoundingBox(_ box: CGRect) -> Bool {
        box.width.isFinite && box.height.isFinite
            && box.width >= 0.11 && box.height >= 0.13
            && box.midX >= 0.08 && box.midX <= 0.92
            && box.midY >= 0.08 && box.midY <= 0.92
    }

    /// Computes the `2.7×` context crop rect in Core Image pixel coordinates
    /// expected by `MiniFASNetV2` (`80×80` BGR input).
    static func antiSpoofCropRect(
        normalizedFaceBox: CGRect,
        imageWidth: CGFloat,
        imageHeight: CGFloat,
        scale: CGFloat = 2.7
    ) -> CGRect {
        let bw = normalizedFaceBox.width * imageWidth
        let bh = normalizedFaceBox.height * imageHeight
        let cx = normalizedFaceBox.midX * imageWidth
        let cy = normalizedFaceBox.midY * imageHeight
        let clampedScale = min(scale, min((imageWidth - 1) / max(1, bw), (imageHeight - 1) / max(1, bh)))
        let newW = max(16, bw * clampedScale)
        let newH = max(16, bh * clampedScale)
        let left = max(0, min(imageWidth - newW, cx - newW * 0.5))
        let bottom = max(0, min(imageHeight - newH, cy - newH * 0.5))
        return CGRect(x: left, y: bottom, width: min(newW, imageWidth - left), height: min(newH, imageHeight - bottom))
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

    private static let keychainLock = NSLock()

    private typealias SetUserInteractionAllowedFn = @convention(c) (DarwinBoolean) -> OSStatus

    /// Cached handle to `SecKeychainSetUserInteractionAllowed` in `Security.framework`
    /// so silent reads suppress legacy `login.keychain-db` ACL dialogs with zero
    /// deprecation noise and zero repeated symbol lookups.
    private static let setUserInteractionAllowedFn: SetUserInteractionAllowedFn? = {
        let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY | RTLD_NOLOAD)
            ?? UnsafeMutableRawPointer(bitPattern: -2)
        guard let sym = dlsym(handle, "SecKeychainSetUserInteractionAllowed") else { return nil }
        return unsafeBitCast(sym, to: SetUserInteractionAllowedFn.self)
    }()

    private static func setLegacyKeychainUserInteractionAllowed(_ allowed: Bool) {
        _ = setUserInteractionAllowedFn?(DarwinBoolean(allowed))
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

    @discardableResult
    static func savePassword(_ password: String) -> Bool {
        guard let data = password.data(using: .utf8), !data.isEmpty else { return false }
        keychainLock.lock()
        defer { keychainLock.unlock() }
        deletePasswordLocked()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    /// Reads the stored login password. Pass `allowUI: false` (default) everywhere
    /// except explicit unlocked-desktop authorization flows so no Keychain modal
    /// can ever block the lock screen.
    static func readPasswordResult(allowUI: Bool = false) -> ReadResult {
        keychainLock.lock()
        defer { keychainLock.unlock() }

        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        if allowUI {
            setLegacyKeychainUserInteractionAllowed(true)
        } else {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
            setLegacyKeychainUserInteractionAllowed(false)
        }
        defer {
            if !allowUI {
                setLegacyKeychainUserInteractionAllowed(true)
            }
        }

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data,
           let password = String(data: data, encoding: .utf8), !password.isEmpty {
            return .value(password)
        }
        if status == errSecSuccess {
            return .notFound
        }
        return classifyReadStatus(status)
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

    /// Runs on the unlocked desktop to obtain Keychain ACL authorization up front.
    /// If the user clicks "Allow" (one-time) instead of "Always Allow", immediately
    /// re-saves the item under the newly installed binary's signature so subsequent
    /// lock-screen reads stay silent and never hang.
    @discardableResult
    static func authorizeOnDesktop() -> Bool {
        if canReadPasswordSilently() { return true }
        guard case .value(let password) = readPasswordResult(allowUI: true) else {
            return false
        }
        if canReadPasswordSilently() {
            return true
        }
        _ = savePassword(password)
        return canReadPasswordSilently()
    }

    static func hasPassword() -> Bool {
        keychainLock.lock()
        defer { keychainLock.unlock() }
        setLegacyKeychainUserInteractionAllowed(false)
        defer { setLegacyKeychainUserInteractionAllowed(true) }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    static func deletePassword() {
        keychainLock.lock()
        defer { keychainLock.unlock() }
        deletePasswordLocked()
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

    static func allowExternalCameras(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: DefaultsKey.notchFaceUnlockAllowExternalCameras)
    }
}
