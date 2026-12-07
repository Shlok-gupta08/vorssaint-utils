// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import CoreGraphics
import Foundation
import LocalAuthentication
import Security

/// Unit tests for convenience Face Unlock math, trigger policy, alignment,
/// low-light compensation, blink detection, and local profile persistence.
enum NotchFaceUnlockTests {
    static func run(_ suite: TestSuite) {
        embeddingMathContracts(suite)
        similarityTransformContracts(suite)
        lowLightAndBoxContracts(suite)
        livenessEARContracts(suite)
        triggerPolicyContracts(suite)
        NotchFaceUnlockCompletionTests.run(suite)
        profilePersistenceContracts(suite)
        keychainSafetyContracts(suite)
        antiSpoofAndCameraContracts(suite)
        modeContracts(suite)
    }

    private static func embeddingMathContracts(_ suite: TestSuite) {
        let v: [Float] = [3, 4, 0]
        let norm = NotchFaceUnlockMath.l2Normalize(v)
        suite.expect(abs(norm[0] - 0.6) < 0.0001 && abs(norm[1] - 0.8) < 0.0001,
                     "L2 normalization scales vectors to unit length")
        suite.expect(abs(NotchFaceUnlockMath.cosineSimilarity(norm, norm) - 1.0) < 0.0001,
                     "identical embeddings have cosine similarity 1.0")
        suite.expect(abs(NotchFaceUnlockMath.cosineSimilarity([1, 0, 0], [0, 1, 0])) < 0.0001,
                     "orthogonal embeddings have cosine similarity 0.0")
        suite.expect(abs(NotchFaceUnlockMath.cosineSimilarity([1, 0], [-1, 0]) + 1.0) < 0.0001,
                     "opposite embeddings have cosine similarity -1.0")
        suite.expect(NotchFaceUnlockMath.cosineSimilarity([1, 2], [1]) == 0,
                     "mismatched vector lengths safely return 0")
        suite.expect(NotchFaceUnlockMath.l2Normalize([.nan, 1]).allSatisfy { $0 == 0 },
                     "non-finite components produce a safe zero vector")

        let bank: [[Float]] = [
            NotchFaceUnlockMath.l2Normalize([1, 0, 0]),
            NotchFaceUnlockMath.l2Normalize([0.7, 0.7, 0]),
            NotchFaceUnlockMath.l2Normalize([0, 1, 0]),
        ]
        let probe: [Float] = [0.69, 0.72, 0]
        let best = NotchFaceUnlockMath.bestMatchScore(embedding: probe, bank: bank)
        suite.expect(best > 0.999, "best-of-N bank returns the closest enrolled pose template")
        suite.expect(NotchFaceUnlockMath.bestMatchScore(embedding: probe, bank: []) == 0,
                     "empty embedding bank returns 0")

        // Matching one enrolled angle is sufficient even if other poses score poorly.
        let singlePoseBank: [[Float]] = [
            [0.51, sqrt(1 - 0.51 * 0.51), 0],
            [0, 1, 0],
            [0, 0, 1],
        ]
        let singlePoseScore = NotchFaceUnlockMath.bestMatchScore(embedding: [1, 0, 0], bank: singlePoseBank)
        suite.expect(singlePoseScore >= NotchFaceUnlockMode.fast.similarityThreshold
                     && singlePoseScore >= NotchFaceUnlockMode.liveness.similarityThreshold,
                     "one enrolled pose above the original thresholds passes identity matching in both modes")

        let marginalScore = NotchFaceUnlockMath.bestMatchScore(
            embedding: [1, 0, 0], bank: [[0.49, sqrt(1 - 0.49 * 0.49), 0]]
        )
        suite.expect(marginalScore >= NotchFaceUnlockMode.fast.similarityThreshold
                     && marginalScore < NotchFaceUnlockMode.liveness.similarityThreshold,
                     "a 0.49 match passes Fast while remaining below the original Liveness threshold")
        let weakScore = NotchFaceUnlockMath.bestMatchScore(
            embedding: [1, 0, 0], bank: [[0.47, sqrt(1 - 0.47 * 0.47), 0]]
        )
        suite.expect(weakScore < NotchFaceUnlockMode.fast.similarityThreshold
                     && weakScore < NotchFaceUnlockMode.liveness.similarityThreshold,
                     "matches below the original thresholds remain rejected in both modes")
    }

    private static func similarityTransformContracts(_ suite: TestSuite) {
        let dst = NotchFaceUnlockMath.canonicalFivePoints
        // Apply a known similarity transform (scale 2.5, rotate +18°, translate (+120, +65))
        // to canonical points, then verify estimateSimilarityTransform recovers dst cleanly.
        let angle = 18.0 * Double.pi / 180.0
        let scale = 2.5
        let forward = CGAffineTransform(translationX: 120, y: 65)
            .rotated(by: angle)
            .scaledBy(x: scale, y: scale)
        let src = dst.map { $0.applying(forward) }

        guard let recovered = NotchFaceUnlockMath.estimateSimilarityTransform(from: src, to: dst) else {
            suite.expect(false, "similarity transform solves non-degenerate 5-point landmarks")
            return
        }
        var maxErr: CGFloat = 0
        for i in 0..<dst.count {
            let mapped = src[i].applying(recovered)
            let err = hypot(mapped.x - dst[i].x, mapped.y - dst[i].y)
            maxErr = max(maxErr, err)
        }
        suite.expect(maxErr < 0.001, "5-point similarity alignment recovers canonical 112x112 landmarks to <0.001px")
        suite.expect(NotchFaceUnlockMath.estimateSimilarityTransform(from: [.zero], to: [.zero]) == nil,
                     "fewer than 2 landmarks safely fail transform estimation")
    }

    private static func lowLightAndBoxContracts(_ suite: TestSuite) {
        let bright = NotchFaceUnlockMath.lowLightCompensation(meanLuma: 0.60)
        suite.expect(bright.exposureEV == 0 && bright.gamma == 1.0,
                     "well-lit frames need no artificial exposure boost")
        let medium = NotchFaceUnlockMath.lowLightCompensation(meanLuma: 0.24)
        let dim = NotchFaceUnlockMath.lowLightCompensation(meanLuma: 0.10)
        suite.expect(medium.exposureEV > 0.4 && medium.gamma < 0.95,
                     "medium-light frames receive immediate GPU exposure + gamma lift")
        suite.expect(dim.exposureEV > medium.exposureEV && dim.gamma < medium.gamma,
                     "dimmer frames scale boost monotonically within safe bounds")
        suite.expect(dim.exposureEV <= 1.5 && dim.gamma >= 0.68,
                     "low-light boost stays capped to avoid blowing out highlights")

        suite.expect(NotchFaceUnlockMath.isValidFaceBoundingBox(CGRect(x: 0.3, y: 0.25, width: 0.35, height: 0.42)),
                     "centered foreground face passes bounding-box sanity check")
        suite.expect(!NotchFaceUnlockMath.isValidFaceBoundingBox(CGRect(x: 0.45, y: 0.45, width: 0.05, height: 0.06)),
                     "tiny distant background face is rejected")
        suite.expect(!NotchFaceUnlockMath.isValidFaceBoundingBox(CGRect(x: 0.0, y: 0.3, width: 0.12, height: 0.20)),
                     "severely edge-clipped partial face is rejected")
    }

    private static func livenessEARContracts(_ suite: TestSuite) {
        // Standard 6-point eye contour: open vs closed blink
        let openEye: [CGPoint] = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: 0.33, y: 0.16),
            CGPoint(x: 0.67, y: 0.16),
            CGPoint(x: 1.0, y: 0),
            CGPoint(x: 0.67, y: -0.16),
            CGPoint(x: 0.33, y: -0.16),
        ]
        let closedEye: [CGPoint] = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: 0.33, y: 0.03),
            CGPoint(x: 0.67, y: 0.03),
            CGPoint(x: 1.0, y: 0),
            CGPoint(x: 0.67, y: -0.03),
            CGPoint(x: 0.33, y: -0.03),
        ]
        let openEAR = NotchFaceUnlockMath.eyeAspectRatio(points: openEye) ?? 0
        let closedEAR = NotchFaceUnlockMath.eyeAspectRatio(points: closedEye) ?? 1
        suite.expect(openEAR > 0.30 && closedEAR < 0.08 && closedEAR < openEAR * 0.76,
                     "Eye Aspect Ratio cleanly distinguishes open eyes from blinks")
    }

    private static func triggerPolicyContracts(_ suite: TestSuite) {
        var policy = NotchFaceUnlockTriggerPolicy()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Deliberate lock while awake: do NOT auto-scan immediately, DO scan on notch hover.
        policy.handleLock(displaysSleeping: false)
        suite.expect(policy.deliberatelyLocked, "locking while display is awake marks deliberate lock")
        suite.expect(!policy.shouldAutoScanOnScreenSaver(autoScanEnabled: true),
                     "a screen saver after deliberate lock does not immediately unlock the Mac")
        suite.expect(!policy.shouldAutoScanOnLock(displaysSleeping: false, autoScanEnabled: true),
                     "deliberate lock never auto-unlocks immediately while user is still facing the screen")
        suite.expect(policy.shouldScanOnNotchHover(isLocked: true, stage: .idle, now: t0),
                     "moving cursor into the notch area activates Face ID immediately after deliberate lock")
        suite.expect(!policy.shouldScanOnNotchHover(isLocked: true, stage: .scanning(livenessPrompt: false), now: t0),
                     "hover does not re-trigger while a scan is already active")

        // Hover cooldown prevents immediate spam after a failed scan
        policy.recordScanEnded(at: t0)
        suite.expect(!policy.shouldScanOnNotchHover(isLocked: true, stage: .idle, now: t0.addingTimeInterval(1.0)),
                     "notch hover respects cooldown right after a scan finishes")
        suite.expect(policy.shouldScanOnNotchHover(isLocked: true, stage: .idle, now: t0.addingTimeInterval(3.0)),
                     "notch hover re-arms cleanly after cooldown elapses")

        // Display sleep / lid close clears deliberate lock; wake auto-scans immediately
        policy.handleDisplaySleep()
        suite.expect(!policy.shouldAutoScanOnScreenSaver(autoScanEnabled: true),
                     "starting a screen saver while awake mirrors deliberate lock and waits for wake or notch hover")
        suite.expect(!policy.deliberatelyLocked, "display sleep / lid close clears deliberate-lock hold")
        suite.expect(policy.shouldAutoScanOnWake(isLocked: true, autoScanEnabled: true),
                     "waking from sleep or opening the lid triggers instant Face ID scan")
        suite.expect(!policy.shouldAutoScanOnWake(isLocked: true, autoScanEnabled: false),
                     "wake auto-scan respects user preference when disabled")
        suite.expect(!policy.shouldAutoScanOnWake(isLocked: false, autoScanEnabled: true),
                     "wake auto-scan never runs when the Mac is unlocked")

        policy.handleUnlock()
        suite.expect(!policy.deliberatelyLocked && policy.lastScanEndedAt == nil,
                     "unlocking resets trigger policy cleanly")
    }

    private static func profilePersistenceContracts(_ suite: TestSuite) {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vorssaint-face-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let fileURL = tmpDir.appendingPathComponent("face-unlock-profile.json")

        let sample = NotchFaceUnlockProfile(
            version: 1,
            createdAt: Date(timeIntervalSince1970: 1_700_000_123),
            embeddings: [
                NotchFaceUnlockMath.l2Normalize([0.5, 0.5, 0.5, 0.5]),
                NotchFaceUnlockMath.l2Normalize([0.6, 0.4, 0.5, 0.4]),
            ]
        )
        do {
            try NotchFaceUnlockProfile.save(sample, to: fileURL)
            let loaded = NotchFaceUnlockProfile.load(from: fileURL)
            suite.expect(loaded == sample, "enrolled face profile round-trips cleanly on disk")
            let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
            suite.expect(perms == 0o600, "enrolled face profile is written with strict 0600 permissions")
            NotchFaceUnlockProfile.delete(at: fileURL)
            suite.expect(NotchFaceUnlockProfile.load(from: fileURL) == nil,
                         "deleting face profile removes local templates cleanly")
        } catch {
            suite.expect(false, "face profile save/load threw unexpected error: \(error)")
        }
    }

    private static func keychainSafetyContracts(_ suite: TestSuite) {
        suite.expect(NotchFaceUnlockKeychain.classifyReadStatus(errSecInteractionNotAllowed) == .interactionRequired
                     && NotchFaceUnlockKeychain.classifyReadStatus(errSecAuthFailed) == .interactionRequired
                     && NotchFaceUnlockKeychain.classifyReadStatus(errSecUserCanceled) == .interactionRequired,
                     "blocked or denied Keychain ACL reads classify as interactionRequired without hanging")
        suite.expect(NotchFaceUnlockKeychain.classifyReadStatus(errSecItemNotFound) == .notFound,
                     "missing Keychain entries classify as notFound")
        var original = DarwinBoolean(true)
        _ = SecKeychainGetUserInteractionAllowed(&original)
        defer { _ = SecKeychainSetUserInteractionAllowed(original.boolValue) }
        _ = SecKeychainSetUserInteractionAllowed(false)
        let blocked = NotchFaceUnlockKeychain.readPasswordResult { query, _ in
            let values = query as NSDictionary
            var legacy = DarwinBoolean(true)
            _ = SecKeychainGetUserInteractionAllowed(&legacy)
            suite.expect(!legacy.boolValue && values[kSecUseAuthenticationUI] as? String == kSecUseAuthenticationUIFail as String
                         && (values[kSecUseAuthenticationContext] as? LAContext)?.interactionNotAllowed == true,
                         "Face Unlock background reads suppress both legacy and modern Keychain authorization UI")
            return errSecInteractionNotAllowed
        }
        var restored = DarwinBoolean(true)
        _ = SecKeychainGetUserInteractionAllowed(&restored)
        suite.expect(blocked == .interactionRequired && !restored.boolValue,
                     "a silent credential read restores the previous interaction policy instead of enabling prompts globally")
        let cancelled = NotchFaceUnlockKeychain.readPasswordResult(allowUI: true) { query, _ in
            let values = query as NSDictionary
            var legacy = DarwinBoolean(false)
            _ = SecKeychainGetUserInteractionAllowed(&legacy)
            suite.expect(legacy.boolValue && values[kSecUseAuthenticationUI] as? String == kSecUseAuthenticationUIAllow as String
                         && (values[kSecUseAuthenticationContext] as? LAContext)?.interactionNotAllowed == false,
                         "explicit desktop authorization enables both legacy and modern Keychain prompt paths")
            return errSecUserCanceled
        }
        _ = SecKeychainGetUserInteractionAllowed(&restored)
        suite.expect(cancelled == .interactionRequired && !restored.boolValue,
                     "a cancelled desktop prompt restores the background no-prompt policy")
        var updates = 0, additions = 0
        let failed = NotchFaceUnlockKeychain.savePassword("fixture-only", update: { _, attributes in
            updates += 1
            let values = attributes as NSDictionary
            suite.expect(values[kSecAttrAccess] == nil && values[kSecValueData] as? Data == Data("fixture-only".utf8),
                         "existing-item updates mutate only password data and never trigger ACL modification prompts")
            return errSecAuthFailed
        }, add: { _ in additions += 1; return errSecSuccess })
        suite.expect(!failed && updates == 1 && additions == 0,
                     "failed write never replaces or deletes an existing credential")
        let created = NotchFaceUnlockKeychain.savePassword("fixture-only", update: { _, _ in errSecItemNotFound }, add: { attributes in
            additions += 1
            let values = attributes as NSDictionary
            suite.expect(values[kSecAttrAccess] != nil && values[kSecAttrAccessible] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
                         "new credentials retain device-only protection with explicit app trust")
            return errSecSuccess
        })
        suite.expect(created && additions == 1, "new-item creation only follows item-not-found, not arbitrary update failures")

        // The app database's master key is random and protected by Keychain,
        // never recoverable from public hardware IDs plus Application Support.
        let locator = URL(fileURLWithPath: "/tmp/face-storage-key-regression", isDirectory: true)
        var secretAdds = 0
        let deniedKey = NotchFaceUnlockKeychain.loadOrCreateStorageKey(
            directory: locator, createIfMissing: true,
            copyMatching: { _, _ in errSecAuthFailed },
            add: { _ in secretAdds += 1; return errSecSuccess })
        suite.expect(deniedKey == nil && secretAdds == 0,
                     "denied access to an existing master key never generates a replacement")
        let firstKey = NotchFaceUnlockKeychain.loadOrCreateStorageKey(
            directory: locator, createIfMissing: true,
            copyMatching: { query, _ in
                let q = query as NSDictionary
                suite.expect(q[kSecUseAuthenticationUI] as? String == kSecUseAuthenticationUIFail as String,
                             "background master-key reads cannot open a Keychain prompt")
                return errSecItemNotFound
            }, add: { attributes in
                let values = attributes as NSDictionary
                secretAdds += 1
                suite.expect((values[kSecValueData] as? Data)?.count == 32 && values[kSecAttrAccess] != nil,
                             "the 256-bit random master key is saved with explicit signed-app trust")
                suite.expect(values[kSecAttrAccessible] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
                             "the master key remains local and device-only")
                return errSecSuccess
            })
        let secondKey = NotchFaceUnlockKeychain.loadOrCreateStorageKey(
            directory: locator, createIfMissing: true,
            copyMatching: { _, _ in errSecItemNotFound }, add: { _ in errSecSuccess })
        suite.expect(firstKey != nil && secondKey != nil && firstKey != secondKey,
                     "identical public inputs cannot reconstruct the randomly generated master key")
        let existingKey = Data(repeating: 81, count: 32)
        let loadedKey = NotchFaceUnlockKeychain.loadOrCreateStorageKey(
            directory: locator, createIfMissing: false,
            copyMatching: { _, result in result?.pointee = existingKey as CFData; return errSecSuccess },
            add: { _ in secretAdds += 1; return errSecSuccess })
        suite.expect(loadedKey == existingKey.base64EncodedString() && secretAdds == 1,
                     "existing master keys are read from Keychain and never rewritten")

        // Real dedicated app Keychain round-trip in an isolated temp folder (zero UI prompts).
        let isolatedDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vorssaint-face-kc-\(UUID().uuidString)", isDirectory: true)
        defer {
            NotchFaceUnlockKeychain.deletePassword(directory: isolatedDir, keychainPassword: "isolated-fixture-key")
            try? FileManager.default.removeItem(at: isolatedDir)
        }
        suite.expect(!NotchFaceUnlockKeychain.hasPassword(directory: isolatedDir, keychainPassword: "isolated-fixture-key")
                     && NotchFaceUnlockKeychain.readPassword(directory: isolatedDir, keychainPassword: "isolated-fixture-key") == nil,
                     "empty dedicated Face Unlock Keychain reports no stored password")
        suite.expect(NotchFaceUnlockKeychain.savePassword("initial-secret", directory: isolatedDir, keychainPassword: "isolated-fixture-key")
                     && NotchFaceUnlockKeychain.hasPassword(directory: isolatedDir, keychainPassword: "isolated-fixture-key")
                     && NotchFaceUnlockKeychain.readPassword(directory: isolatedDir, keychainPassword: "isolated-fixture-key") == "initial-secret"
                     && NotchFaceUnlockKeychain.canReadPasswordSilently(directory: isolatedDir, keychainPassword: "isolated-fixture-key"),
                     "dedicated app Keychain creates, stores, and reads passwords silently with zero prompts")
        suite.expect(NotchFaceUnlockKeychain.readPasswordResult(directory: isolatedDir, keychainPassword: "wrong-fixture-key") == .interactionRequired
                     && NotchFaceUnlockKeychain.readPassword(directory: isolatedDir, keychainPassword: "isolated-fixture-key") == "initial-secret",
                     "denied database access fails closed and preserves the existing credential")
        suite.expect(NotchFaceUnlockKeychain.savePassword("updated-secret", directory: isolatedDir, keychainPassword: "isolated-fixture-key")
                     && NotchFaceUnlockKeychain.readPassword(directory: isolatedDir, keychainPassword: "isolated-fixture-key") == "updated-secret",
                     "dedicated app Keychain updates password value silently without ACL prompts")
        NotchFaceUnlockKeychain.deletePassword(directory: isolatedDir, keychainPassword: "isolated-fixture-key")
        suite.expect(!NotchFaceUnlockKeychain.hasPassword(directory: isolatedDir, keychainPassword: "isolated-fixture-key")
                     && !FileManager.default.fileExists(atPath: NotchFaceUnlockKeychain.appKeychainURL(in: isolatedDir).path),
                     "deleting Face Unlock password removes the dedicated Keychain cleanly")

        var authorizationWrites = 0
        for failure in [NotchFaceUnlockKeychain.ReadResult.interactionRequired, .notFound, .failed(errSecNotAvailable)] {
            let result = NotchFaceUnlockKeychain.authorizeOnDesktop(
                canReadSilently: { false }, read: { failure },
                save: { _ in authorizationWrites += 1; return true })
            suite.expect(result == .passwordUnavailable(failure) && result.failureMessage?.isEmpty == false,
                         "failed desktop authorization returns an actionable result even when no password dialog opens")
        }
        suite.expect(authorizationWrites == 0, "a failed credential read never writes or replaces the saved password")
        var alreadyReadyReads = 0
        let alreadyReady = NotchFaceUnlockKeychain.authorizeOnDesktop(
            canReadSilently: { true },
            read: { alreadyReadyReads += 1; return .value("fixture-only") },
            save: { _ in authorizationWrites += 1; return true })
        suite.expect(alreadyReady == .authorized && alreadyReadyReads == 0 && authorizationWrites == 0,
                     "already-readable credentials never prompt or rewrite permissions")
        let rejectedPolicy = NotchFaceUnlockKeychain.authorizeOnDesktop(
            canReadSilently: { false }, read: { .value("fixture-only") }, save: { _ in false })
        suite.expect(rejectedPolicy == .policyUpdateFailed && rejectedPolicy.failureMessage?.isEmpty == false,
                     "failed dedicated Keychain write is reported separately from successful password read")
        let unverified = NotchFaceUnlockKeychain.authorizeOnDesktop(
            canReadSilently: { false }, read: { .value("fixture-only") }, save: { _ in true })
        suite.expect(unverified == .verificationFailed,
                     "a successful write alone does not falsely mark Face Unlock ready")
        var migrated = false
        let authorized = NotchFaceUnlockKeychain.authorizeOnDesktop(
            canReadSilently: { migrated }, read: { .value("fixture-only") },
            save: { _ in migrated = true; return true })
        suite.expect(authorized == .authorized && authorized.failureMessage == nil,
                     "migrating a legacy credential into the dedicated Keychain marks Face Unlock authorized once silent read succeeds")
        if let access = NotchFaceUnlockKeychain.restrictedAccess() {
            var list: CFArray?
            _ = SecAccessCopyACLList(access, &list)
            let acls = list as? [SecACL] ?? []
            var decryptEntries = 0
            for acl in acls {
                let operations = SecACLCopyAuthorizations(acl) as? [String] ?? []
                suite.expect(!operations.contains(kSecACLAuthorizationPartitionID as String),
                             "the replacement policy has no per-build partition allowlist")
                if operations.contains(kSecACLAuthorizationDecrypt as String) {
                    var apps: CFArray?; var label: CFString?
                    var prompt = SecKeychainPromptSelector(rawValue: 0)
                    _ = SecACLCopyContents(acl, &apps, &label, &prompt)
                    suite.expect((apps as? [SecTrustedApplication])?.count == 1,
                                 "password decryption trusts exactly this application, never all applications")
                    decryptEntries += 1
                }
            }
            suite.expect(decryptEntries == 1, "the credential has one explicit application-bound decryption rule")
        } else { suite.expect(false, "the current application can create a restricted Keychain access policy") }
        let serviceSource = (try? String(
            contentsOfFile: "Sources/Vorssaint/Services/Notch/NotchFaceUnlockService.swift",
            encoding: .utf8)) ?? ""
        suite.expect(serviceSource.contains("readPasswordResult(allowUI: false)"),
                     "lock-screen password injection strictly disables Keychain UI prompts")
        if let start = serviceSource.range(of: "func ensureKeychainAuthorizedOnLaunchIfNeeded()"),
           let end = serviceSource.range(of: "func resetFaceData()", range: start.upperBound..<serviceSource.endIndex) {
            let launch = serviceSource[start.lowerBound..<end.lowerBound]
            suite.expect(!launch.contains("authorizeKeychainAccessOnDesktop()"),
                         "relaunch and updates never open an unsolicited password authorization dialog")
        } else { suite.expect(false, "the Face Unlock launch authorization policy is present") }
        let supportSource = (try? String(
            contentsOfFile: "Sources/Vorssaint/Services/Notch/NotchFaceUnlockSupport.swift",
            encoding: .utf8)) ?? ""
        suite.expect(supportSource.contains("SecKeychainSetUserInteractionAllowed"),
                     "silent Keychain reads suppress legacy login.keychain-db ACL modals")
    }

    private static func antiSpoofAndCameraContracts(_ suite: TestSuite) {
        // Hardware camera binding blocks OBS / virtual webcam drivers while allowing built-in Apple cameras.
        suite.expect(NotchFaceUnlockCameraGuard.isVirtualCamera(
                        modelID: "obs-virtualcam-device", localizedName: "OBS Virtual Camera", manufacturer: "OBS Project")
                     && NotchFaceUnlockCameraGuard.isVirtualCamera(
                        modelID: "com.snap.cmio", localizedName: "Snap Camera", manufacturer: "Snap")
                     && !NotchFaceUnlockCameraGuard.isVirtualCamera(
                        modelID: "FaceTime HD Camera (Built-in)", localizedName: "FaceTime HD Camera", manufacturer: "Apple Inc."),
                     "hardware camera guard rejects virtual webcams and allows physical Apple cameras")

        // Dark-room white fill light tracker: measures warmup from first camera frame
        // (even after a slow cold camera start), ignores rising auto-exposure frames in
        // bright rooms, stays off when disabled, activates only after settled dark frames
        // in a pitch-dark room, and stays steadily lit once on.
        var fill = NotchFaceUnlockDarkRoomFillTracker()
        // Cold camera delivers its first dark ISP frames 0.70s after scan start,
        // then ramps up quickly in a bright room: must NEVER flash!
        let brightRamp: [(Float, TimeInterval, Bool)] = [
            (0.01, 0.70, true), (0.04, 0.74, true), (0.10, 0.78, true),
            (0.18, 0.82, true), (0.32, 0.86, true), (0.48, 0.90, false),
            (0.54, 1.10, false), (0.55, 1.15, false),
        ]
        suite.expect(brightRamp.allSatisfy { !fill.update(rawLuma: $0.0, elapsed: $0.1, enabled: true, isAdjustingExposure: $0.2) }
                     && !fill.isLit,
                     "dark-room fill light never flashes during cold camera auto-exposure ramp in a bright room")
        fill.reset()
        // Disabled toggle never lights even in pitch black.
        for i in 0..<12 {
            suite.expect(!fill.update(rawLuma: 0.05, elapsed: 0.50 + Double(i) * 0.08, enabled: false),
                         "dark-room fill light never activates when user toggle is off")
        }
        // Pitch-dark room after cold camera start: skips first 6 frames / 0.35s, then
        // activates steadily after 4 settled dark frames and stays lit once bright.
        fill.reset()
        for i in 0..<6 {
            suite.expect(!fill.update(rawLuma: 0.06, elapsed: 0.50 + Double(i) * 0.06, enabled: true, isAdjustingExposure: false),
                         "dark-room fill light skips initial camera ISP warmup frames")
        }
        suite.expect(!fill.update(rawLuma: 0.06, elapsed: 0.90, enabled: true, isAdjustingExposure: false)
                     && !fill.update(rawLuma: 0.06, elapsed: 0.95, enabled: true, isAdjustingExposure: false)
                     && !fill.update(rawLuma: 0.06, elapsed: 1.00, enabled: true, isAdjustingExposure: false)
                     && fill.update(rawLuma: 0.06, elapsed: 1.05, enabled: true, isAdjustingExposure: false)
                     && fill.isLit,
                     "dark-room fill light activates after settled consecutive dark frames post-warmup")
        suite.expect(fill.update(rawLuma: 0.65, elapsed: 1.15, enabled: true) && fill.isLit,
                     "dark-room fill light stays steady without flickering once its own light brightens the frame")
        fill.reset()
        suite.expect(!fill.isLit && fill.consecutiveDarkFrames == 0 && fill.framesSeen == 0,
                     "resetting dark-room fill tracker turns the light off cleanly")

        // Strict full eye-blink tracker (open -> both eyes closed -> both eyes reopened):
        var blink = NotchFaceUnlockBlinkTracker()
        let c = CGPoint(x: 0.5, y: 0.5)
        suite.expect(!blink.update(leftEAR: 0.30, rightEAR: 0.30, faceCenter: c)
                     && !blink.update(leftEAR: 0.30, rightEAR: 0.30, faceCenter: c)
                     && blink.phase == .awaitingBlinkClosure,
                     "two open-eye frames establish blink baseline")
        // Still photo wobbling slightly (EAR stays near baseline) never completes.
        for _ in 0..<8 {
            suite.expect(!blink.update(leftEAR: 0.27, rightEAR: 0.28, faceCenter: CGPoint(x: 0.51, y: 0.50)),
                         "a still photo with slight hand wobble never passes eye-blink liveness")
        }
        // Single-eye noise without both eyes closing never passes.
        suite.expect(!blink.update(leftEAR: 0.14, rightEAR: 0.29, faceCenter: c)
                     && blink.phase == .awaitingBlinkClosure,
                     "single-eye landmark jitter does not trigger blink closure")
        // Real both-eyes blink (closed -> reopened) completes cleanly!
        suite.expect(!blink.update(leftEAR: 0.10, rightEAR: 0.11, faceCenter: c)
                     && blink.phase == .awaitingReopen,
                     "closing both eyes advances blink tracker to awaitingReopen")
        suite.expect(blink.update(leftEAR: 0.29, rightEAR: 0.28, faceCenter: c)
                     && blink.hasCompletedBlink,
                     "reopening both eyes completes strict eye-blink liveness")
    }

    private static func modeContracts(_ suite: TestSuite) {
        suite.expect(NotchFaceUnlockMode.allCases == [.fast, .liveness],
                     "Face Unlock offers two ordered tiers: Fast and Liveness")
        suite.expect(!NotchFaceUnlockMode.fast.requiresLiveness && NotchFaceUnlockMode.liveness.requiresLiveness,
                     "Fast matches immediately and Liveness requires a complete eye blink")
        suite.expect(NotchFaceUnlockMode.fast.similarityThreshold == 0.48
                     && NotchFaceUnlockMode.liveness.similarityThreshold == 0.50,
                     "SFace uses the original Fast and Liveness similarity thresholds")
        suite.expect(NotchFaceUnlockMode.fast.scanTimeout < NotchFaceUnlockMode.liveness.scanTimeout,
                     "Liveness grants a longer scan window than Fast")

        // Auto-retry & dark-room fill light preferences:
        let prefSuiteName = "com.vorssaint.tests.face-prefs-\(UUID().uuidString)"
        if let prefDefaults = UserDefaults(suiteName: prefSuiteName) {
            defer { prefDefaults.removePersistentDomain(forName: prefSuiteName) }
            suite.expect(NotchFaceUnlockSupport.autoRetries(in: prefDefaults) == 1,
                         "auto-retry defaults to 1 retry")
            prefDefaults.set(3, forKey: DefaultsKey.notchFaceUnlockAutoRetries)
            suite.expect(NotchFaceUnlockSupport.autoRetries(in: prefDefaults) == 3,
                         "auto-retry respects slider value 3")
            prefDefaults.set(9, forKey: DefaultsKey.notchFaceUnlockAutoRetries)
            suite.expect(NotchFaceUnlockSupport.autoRetries(in: prefDefaults) == 3,
                         "auto-retry clamps values above 3")
            prefDefaults.set(-2, forKey: DefaultsKey.notchFaceUnlockAutoRetries)
            suite.expect(NotchFaceUnlockSupport.autoRetries(in: prefDefaults) == 0,
                         "auto-retry clamps negative values to 0")

            suite.expect(!NotchFaceUnlockSupport.darkRoomFillLightEnabled(in: prefDefaults),
                         "dark-room white screen light defaults to off")
            prefDefaults.set(true, forKey: DefaultsKey.notchFaceUnlockDarkRoomFillLight)
            suite.expect(NotchFaceUnlockSupport.darkRoomFillLightEnabled(in: prefDefaults),
                         "dark-room white screen light respects user toggle")
        }
    }
}

/// Exercises the production saver handoff with a controlled session and clock.
/// These tests never use the camera, dismiss a real saver, or type a password.
enum NotchFaceUnlockCompletionTests {
    typealias DispatchQueue = NotchScreenRefreshContract.DispatchQueue
    final class NotchService {
        static let shared = NotchService()
        var faceUnlockSurface: NotchFaceUnlockSurface? = .screenSaver
        var locked = true
    }
    class State {
        var scanGeneration = 1
        var stage: NotchFaceUnlockStage = .matched
        var passwordSubmissions = 0
        static func isScreenLocked() -> Bool { NotchService.shared.locked }
        func injectStoredPasswordIfLocked() { passwordSubmissions += 1 }
        func updateStage(_ stage: NotchFaceUnlockStage) { self.stage = stage }
        func finishUnlockFailure(reason: String) { stage = .failed(reason: reason) }
    }

    static func run(_ suite: TestSuite) {
        DispatchQueue.main = NotchScreenRefreshContract.Scheduler()
        let session = NotchService.shared
        session.faceUnlockSurface = .screenSaver
        session.locked = true
        let lockedSaver = Service()
        lockedSaver.completeScreenSaverMatch(generation: 1, attemptsRemaining: 20)
        suite.expect(lockedSaver.passwordSubmissions == 0 && DispatchQueue.main.pending == 1,
                     "a matched face never types a password while the saver still covers loginwindow")
        session.faceUnlockSurface = .lockScreen
        DispatchQueue.main.advance(0.05)
        suite.expect(lockedSaver.passwordSubmissions == 1,
                     "a saver match submits the password once the visible lock screen takes over")

        session.faceUnlockSurface = nil
        session.locked = false
        let unlockedSaver = Service()
        unlockedSaver.completeScreenSaverMatch(generation: 1, attemptsRemaining: 20)
        suite.expect(unlockedSaver.passwordSubmissions == 0 && unlockedSaver.stage == .idle,
                     "returning to an unlocked desktop completes without typing a password")

        session.faceUnlockSurface = .screenSaver
        session.locked = true
        let cancelled = Service()
        cancelled.completeScreenSaverMatch(generation: 1, attemptsRemaining: 20)
        cancelled.scanGeneration += 1
        session.faceUnlockSurface = .lockScreen
        DispatchQueue.main.advance(0.05)
        suite.expect(cancelled.passwordSubmissions == 0,
                     "cancelling a scan invalidates its queued saver-to-login handoff")

        // On macOS 14+ aerial Lock Screens, `screenSaverRunning` stays true until
        // unlock: after waiting briefly for `didstop`, submit the stored password.
        session.faceUnlockSurface = .screenSaver
        session.locked = true
        let aerialLockedSaver = Service()
        aerialLockedSaver.completeScreenSaverMatch(generation: 1, attemptsRemaining: 1)
        DispatchQueue.main.advance(0.05)
        suite.expect(aerialLockedSaver.passwordSubmissions == 1,
                     "a locked macOS 14+ aerial screen saver submits the password after the brief handoff beat")

        // An unlocked saver or unavailable console never submits a password.
        session.faceUnlockSurface = .screenSaver
        session.locked = false
        let stuckUnlockedSaver = Service()
        stuckUnlockedSaver.completeScreenSaverMatch(generation: 1, attemptsRemaining: 1)
        DispatchQueue.main.advance(0.05)
        suite.expect(stuckUnlockedSaver.passwordSubmissions == 0 && stuckUnlockedSaver.stage != .matched
                     && DispatchQueue.main.pending == 0,
                     "an unlocked saver that does not dismiss times out without submitting a password")

        session.faceUnlockSurface = nil
        session.locked = true
        let unavailableConsole = Service()
        unavailableConsole.completeScreenSaverMatch(generation: 1, attemptsRemaining: 1)
        DispatchQueue.main.advance(0.05)
        suite.expect(unavailableConsole.passwordSubmissions == 0 && unavailableConsole.stage != .matched
                     && DispatchQueue.main.pending == 0,
                     "an unavailable console times out without submitting a password")
    }
}
