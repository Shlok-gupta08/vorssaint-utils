// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import ApplicationServices
import CoreServices
import Foundation

/// Active detection and native control of Repeat and Like/Favorite state
/// across Apple Music, Spotify, YouTube Music (browser tabs, Chrome PWAs &
/// desktop wrappers), and generic MediaRemote players.
///
/// Uses bounded `/usr/bin/osascript` subprocesses instead of off-main
/// `NSAppleScript` (which is not thread-safe on macOS), combined with
/// zero-focus-steal Accessibility and MediaRemote fallbacks.
enum NotchMusicTrackState {
    struct Snapshot: Equatable {
        var supportsRepeat = false
        var repeatMode: NotchRepeatMode = .off
        var binaryRepeat = false
        var supportsLike = false
        var isLiked: Bool? = nil
    }

    enum AutomationStatus: Equatable {
        case granted, consent, denied, unavailable
    }

    enum PlayerKind: Equatable {
        case appleMusic
        case spotify
        case safariBrowser(bundleID: String)
        case chromiumBrowser(bundleID: String)
        case chromePWA(bundleID: String, pid: Int32)
        case youtubeMusicDesktop(pid: Int32)
        case generic
    }

    private static let chromiumBundles: Set<String> = [
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "com.brave.Browser",
        "company.thebrowser.Browser",
        "com.microsoft.edgemac",
        "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera",
        "org.chromium.Chromium",
    ]

    private static let consentLock = NSLock()
    /// Tracks bundles already prompted this session so declined consent never nags.
    private static var promptedBundles: Set<String> = []

    static func playerKind(for playback: NotchPlayback) -> PlayerKind {
        let bundle = playback.track.appBundleIdentifier ?? ""
        if bundle == "com.apple.Music" { return .appleMusic }
        if bundle == "com.spotify.client" { return .spotify }
        if bundle == "com.apple.Safari" || bundle == "com.apple.SafariTechnologyPreview" {
            return .safariBrowser(bundleID: bundle)
        }
        if bundle.hasPrefix("com.google.Chrome.app."), let pid = playback.track.appPID {
            return .chromePWA(bundleID: bundle, pid: pid)
        }
        if chromiumBundles.contains(bundle) {
            return .chromiumBrowser(bundleID: bundle)
        }
        let lower = bundle.lowercased()
        if (lower.contains("youtube") && lower.contains("music"))
            || lower.contains("ytmdesktop")
            || lower.contains("com.apple.safari.webapp"),
           let pid = playback.track.appPID {
            return .youtubeMusicDesktop(pid: pid)
        }
        return .generic
    }

    /// Checks Automation permission cleanly using running PID first (most reliable
    /// on macOS), falling back to bundle identifier without showing a prompt.
    static func automationStatus(bundleID: String, pid: Int32? = nil) -> AutomationStatus {
        let status: OSStatus
        if let pid, pid > 0 {
            let desc = NSAppleEventDescriptor(processIdentifier: pid)
            status = AEDeterminePermissionToAutomateTarget(desc.aeDesc, typeWildCard, typeWildCard, false)
        } else {
            var target = AEAddressDesc()
            let created = bundleID.withCString { ptr in
                AECreateDesc(typeApplicationBundleID, ptr, bundleID.utf8.count, &target)
            }
            guard created == noErr else { return .unavailable }
            defer { AEDisposeDesc(&target) }
            status = AEDeterminePermissionToAutomateTarget(&target, typeWildCard, typeWildCard, false)
        }
        switch status {
        case noErr: return .granted
        case OSStatus(errAEEventWouldRequireUserConsent): return .consent
        case OSStatus(errAEEventNotPermitted): return .denied
        default: return .unavailable
        }
    }

    /// Ensures Automation consent for `bundleID`. When `allowPrompt` is true and
    /// consent is undetermined, asks once per session (never on the lock screen).
    private static func ensureAutomationAccess(bundleID: String, pid: Int32? = nil, allowPrompt: Bool) -> Bool {
        let status = automationStatus(bundleID: bundleID, pid: pid)
        if status == .granted { return true }
        guard allowPrompt, status == .consent else { return false }
        let shouldPrompt: Bool = consentLock.withLock {
            if promptedBundles.contains(bundleID) { return false }
            promptedBundles.insert(bundleID)
            return true
        }
        guard shouldPrompt else { return false }
        return AppleScriptRunner.consentToAutomate(bundleID: bundleID)
    }

    /// Thread-safe, bounded `/usr/bin/osascript` runner (2s timeout).
    static func runOsascript(_ source: String, timeout: TimeInterval = 2.0) -> String? {
        let process = Process()
        let outPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.015)
        }
        if process.isRunning {
            process.terminate()
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Reads the active Repeat and Like state for the current playback off-main.
    static func fetch(for playback: NotchPlayback, allowPrompt: Bool = false) -> Snapshot {
        var result = Snapshot(
            supportsRepeat: playback.canRepeat == true,
            repeatMode: playback.repeatMode ?? .off,
            binaryRepeat: false,
            supportsLike: playback.canLike == true,
            isLiked: playback.isLiked
        )

        switch playerKind(for: playback) {
        case .appleMusic:
            result.supportsRepeat = true
            result.supportsLike = true
            if ensureAutomationAccess(bundleID: "com.apple.Music", pid: playback.track.appPID, allowPrompt: allowPrompt),
               let parsed = readAppleMusic() {
                result.isLiked = parsed.liked
                result.repeatMode = parsed.repeatMode
            }
            return result

        case .spotify:
            result.supportsRepeat = true
            result.binaryRepeat = true
            if ensureAutomationAccess(bundleID: "com.spotify.client", pid: playback.track.appPID, allowPrompt: allowPrompt),
               let repeating = readSpotifyRepeat() {
                result.repeatMode = repeating ? .all : .off
            }
            if let pid = playback.track.appPID, let liked = readSpotifyLikeAX(pid: pid) {
                result.supportsLike = true
                result.isLiked = liked
            } else if playback.canLike == true {
                result.supportsLike = true
                result.isLiked = playback.isLiked
            }
            return result

        case .safariBrowser(let bundleID):
            if ensureAutomationAccess(bundleID: bundleID, pid: playback.track.appPID, allowPrompt: allowPrompt),
               let yt = readSafariYouTubeMusic(bundleID: bundleID) {
                if let liked = yt.liked {
                    result.supportsLike = true
                    result.isLiked = liked
                }
                if let rep = yt.repeatMode {
                    result.supportsRepeat = true
                    result.repeatMode = rep
                }
            }
            return result

        case .chromiumBrowser(let bundleID):
            if ensureAutomationAccess(bundleID: bundleID, pid: playback.track.appPID, allowPrompt: allowPrompt),
               let yt = readChromiumYouTubeMusic(bundleID: bundleID) {
                if let liked = yt.liked {
                    result.supportsLike = true
                    result.isLiked = liked
                }
                if let rep = yt.repeatMode {
                    result.supportsRepeat = true
                    result.repeatMode = rep
                }
            }
            return result

        case .chromePWA(_, let pid):
            // Chrome PWAs (like YouTube Music Web App) expose controls via AX on the PWA window
            // and/or via parent Google Chrome tabs.
            if let ax = readYouTubeMusicAX(pid: pid) {
                if let liked = ax.liked {
                    result.supportsLike = true
                    result.isLiked = liked
                }
                if let rep = ax.repeatMode {
                    result.supportsRepeat = true
                    result.repeatMode = rep
                }
            }
            if (!result.supportsLike || !result.supportsRepeat),
               ensureAutomationAccess(bundleID: "com.google.Chrome", allowPrompt: allowPrompt),
               let yt = readChromiumYouTubeMusic(bundleID: "com.google.Chrome") {
                if let liked = yt.liked {
                    result.supportsLike = true
                    result.isLiked = liked
                }
                if let rep = yt.repeatMode {
                    result.supportsRepeat = true
                    result.repeatMode = rep
                }
            }
            return result

        case .youtubeMusicDesktop(let pid):
            if let ax = readYouTubeMusicAX(pid: pid) {
                if let liked = ax.liked {
                    result.supportsLike = true
                    result.isLiked = liked
                }
                if let rep = ax.repeatMode {
                    result.supportsRepeat = true
                    result.repeatMode = rep
                }
            }
            return result

        case .generic:
            return result
        }
    }

    /// Toggles Like/Favorite natively in the active player. Returns the updated
    /// state if handled natively, or `nil` to fall back to MediaRemote.
    static func toggleLike(for playback: NotchPlayback, currentLiked: Bool?, allowPrompt: Bool) -> Bool? {
        let targetLiked = !(currentLiked ?? false)
        switch playerKind(for: playback) {
        case .appleMusic:
            guard ensureAutomationAccess(bundleID: "com.apple.Music", pid: playback.track.appPID, allowPrompt: allowPrompt) else { return nil }
            return setAppleMusicLiked(targetLiked) ? targetLiked : nil

        case .spotify:
            if let pid = playback.track.appPID, pressSpotifyLikeAX(pid: pid) {
                return targetLiked
            }
            return nil

        case .safariBrowser(let bundleID):
            guard ensureAutomationAccess(bundleID: bundleID, pid: playback.track.appPID, allowPrompt: allowPrompt) else { return nil }
            return toggleSafariYouTubeMusicLike(bundleID: bundleID)

        case .chromiumBrowser(let bundleID):
            guard ensureAutomationAccess(bundleID: bundleID, pid: playback.track.appPID, allowPrompt: allowPrompt) else { return nil }
            return toggleChromiumYouTubeMusicLike(bundleID: bundleID)

        case .chromePWA(_, let pid):
            if pressYouTubeMusicLikeAX(pid: pid) { return targetLiked }
            guard ensureAutomationAccess(bundleID: "com.google.Chrome", allowPrompt: allowPrompt) else { return nil }
            return toggleChromiumYouTubeMusicLike(bundleID: "com.google.Chrome")

        case .youtubeMusicDesktop(let pid):
            return pressYouTubeMusicLikeAX(pid: pid) ? targetLiked : nil

        case .generic:
            return nil
        }
    }

    /// Sets or cycles Repeat natively in the active player. Returns the applied
    /// repeat mode if handled natively, or `nil` to fall back to MediaRemote.
    static func setRepeat(for playback: NotchPlayback, mode: NotchRepeatMode, allowPrompt: Bool) -> NotchRepeatMode? {
        switch playerKind(for: playback) {
        case .appleMusic:
            guard ensureAutomationAccess(bundleID: "com.apple.Music", pid: playback.track.appPID, allowPrompt: allowPrompt) else { return nil }
            return setAppleMusicRepeat(mode) ? mode : nil

        case .spotify:
            guard ensureAutomationAccess(bundleID: "com.spotify.client", pid: playback.track.appPID, allowPrompt: allowPrompt) else { return nil }
            let enabled = mode != .off
            return setSpotifyRepeat(enabled) ? (enabled ? .all : .off) : nil

        case .safariBrowser(let bundleID):
            guard ensureAutomationAccess(bundleID: bundleID, pid: playback.track.appPID, allowPrompt: allowPrompt) else { return nil }
            return cycleSafariYouTubeMusicRepeat(bundleID: bundleID)

        case .chromiumBrowser(let bundleID):
            guard ensureAutomationAccess(bundleID: bundleID, pid: playback.track.appPID, allowPrompt: allowPrompt) else { return nil }
            return cycleChromiumYouTubeMusicRepeat(bundleID: bundleID)

        case .chromePWA(_, let pid):
            if pressYouTubeMusicRepeatAX(pid: pid) { return mode }
            guard ensureAutomationAccess(bundleID: "com.google.Chrome", allowPrompt: allowPrompt) else { return nil }
            return cycleChromiumYouTubeMusicRepeat(bundleID: "com.google.Chrome")

        case .youtubeMusicDesktop(let pid):
            return pressYouTubeMusicRepeatAX(pid: pid) ? mode : nil

        case .generic:
            return nil
        }
    }

    // MARK: - Apple Music

    private static func readAppleMusic() -> (liked: Bool, repeatMode: NotchRepeatMode)? {
        let script = """
        tell application id "com.apple.Music"
            if not running then return ""
            if player state is stopped then return ""
            set fav to false
            try
                set fav to favorited of current track
            on error
                try
                    set fav to loved of current track
                end try
            end try
            set rep to (song repeat as string)
            return (fav as string) & "|" & rep
        end tell
        """
        guard let output = runOsascript(script), !output.isEmpty else { return nil }
        let parts = output.split(separator: "|", maxSplits: 1).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        guard parts.count == 2 else { return nil }
        let liked = parts[0] == "true"
        let repeatMode: NotchRepeatMode
        switch parts[1] {
        case "one": repeatMode = .one
        case "all": repeatMode = .all
        default: repeatMode = .off
        }
        return (liked, repeatMode)
    }

    private static func setAppleMusicLiked(_ liked: Bool) -> Bool {
        let value = liked ? "true" : "false"
        let script = """
        tell application id "com.apple.Music"
            try
                set favorited of current track to \(value)
                return "ok"
            on error
                set loved of current track to \(value)
                return "ok"
            end try
        end tell
        """
        return runOsascript(script) != nil
    }

    private static func setAppleMusicRepeat(_ mode: NotchRepeatMode) -> Bool {
        let value: String
        switch mode {
        case .off: value = "off"
        case .all: value = "all"
        case .one: value = "one"
        }
        let script = """
        tell application id "com.apple.Music"
            set song repeat to \(value)
            return "ok"
        end tell
        """
        return runOsascript(script) != nil
    }

    // MARK: - Spotify

    private static func readSpotifyRepeat() -> Bool? {
        let script = """
        tell application id "com.spotify.client"
            if not running then return ""
            return (repeating as string)
        end tell
        """
        guard let output = runOsascript(script) else { return nil }
        let value = output.lowercased()
        if value == "true" { return true }
        if value == "false" { return false }
        return nil
    }

    private static func setSpotifyRepeat(_ enabled: Bool) -> Bool {
        let script = """
        tell application id "com.spotify.client"
            set repeating to \(enabled ? "true" : "false")
            return "ok"
        end tell
        """
        return runOsascript(script) != nil
    }

    private static func readSpotifyLikeAX(pid: Int32) -> Bool? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        guard let element = findSpotifyLikeElement(in: app) else { return nil }
        return spotifyLikeState(of: element)
    }

    private static func pressSpotifyLikeAX(pid: Int32) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let app = AXUIElementCreateApplication(pid)
        guard let element = findSpotifyLikeElement(in: app) else { return false }
        return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    private static func spotifyLikeState(of element: AXUIElement) -> Bool? {
        let label = axText(element).lowercased()
        if label.contains("remove from your library")
            || label.contains("remove from liked")
            || label.contains("remove from your liked")
            || label.contains("unlike") {
            return true
        }
        if label.contains("save to your library")
            || label.contains("add to liked")
            || label.contains("save to your liked")
            || label.contains("add to your library") {
            return false
        }
        if let value = axAttribute(element, kAXValueAttribute) as? NSNumber {
            return value.boolValue
        }
        return nil
    }

    private static func findSpotifyLikeElement(in app: AXUIElement) -> AXUIElement? {
        if let windows = axAttribute(app, kAXWindowsAttribute) as? [AXUIElement],
           let main = windows.first {
            var budget = 600
            if let found = findAXElement(in: main, roles: [kAXButtonRole as String, kAXCheckBoxRole as String], budget: &budget, matching: { element in
                let text = axText(element).lowercased()
                return text.contains("liked songs")
                    || text.contains("save to your library")
                    || text.contains("remove from your library")
                    || text.contains("add to your library")
            }) {
                return found
            }
        }
        // Fallback: Spotify menu bar ("Save to Your Liked Songs" / "Remove from Your Liked Songs").
        if let menuBar = axAttribute(app, kAXMenuBarAttribute) {
            var budget = 250
            return findAXElement(in: menuBar as! AXUIElement, roles: [kAXMenuItemRole as String], budget: &budget) { element in
                let text = axText(element).lowercased()
                return text.contains("liked songs") || text.contains("your library")
            }
        }
        return nil
    }

    // MARK: - YouTube Music (Browser Tabs & Desktop Wrappers)

    private static let ytReadJS = """
    (() => {
      const like = document.querySelector('ytmusic-player-bar #like-button-renderer yt-button-shape button, ytmusic-player-bar tp-yt-paper-icon-button.like, ytmusic-player-bar [aria-label*="Like"]');
      const liked = like ? (like.getAttribute('aria-pressed') === 'true') : null;
      const rep = document.querySelector('ytmusic-player-bar tp-yt-paper-icon-button.repeat, ytmusic-player-bar .repeat button, ytmusic-player-bar [aria-label*="Repeat"]');
      const label = (rep?.getAttribute('aria-label') || rep?.getAttribute('title') || '').toLowerCase();
      let mode = 'unknown';
      if (rep) {
        if (label.includes('one')) mode = 'one';
        else if (label.includes('all') || label.includes('on')) mode = 'all';
        else mode = 'off';
      }
      return (liked === null ? 'unknown' : String(liked)) + '|' + mode;
    })()
    """

    private static let ytToggleLikeJS = """
    (() => {
      const like = document.querySelector('ytmusic-player-bar #like-button-renderer yt-button-shape button, ytmusic-player-bar tp-yt-paper-icon-button.like, ytmusic-player-bar [aria-label*="Like"]');
      if (!like) return '';
      const before = like.getAttribute('aria-pressed') === 'true';
      like.click();
      return String(!before);
    })()
    """

    private static let ytCycleRepeatJS = """
    (() => {
      const rep = document.querySelector('ytmusic-player-bar tp-yt-paper-icon-button.repeat, ytmusic-player-bar .repeat button, ytmusic-player-bar [aria-label*="Repeat"]');
      if (!rep) return '';
      rep.click();
      const label = (rep.getAttribute('aria-label') || rep.getAttribute('title') || '').toLowerCase();
      if (label.includes('one')) return 'one';
      if (label.includes('all') || label.includes('on')) return 'all';
      return 'off';
    })()
    """

    private static func parseYTMState(_ raw: String?) -> (liked: Bool?, repeatMode: NotchRepeatMode?)? {
        guard let raw, !raw.isEmpty else { return nil }
        let parts = raw.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        let liked: Bool? = parts[0] == "true" ? true : parts[0] == "false" ? false : nil
        let rep = NotchRepeatMode(rawValue: parts[1])
        guard liked != nil || rep != nil else { return nil }
        return (liked, rep)
    }

    private static func readSafariYouTubeMusic(bundleID: String) -> (liked: Bool?, repeatMode: NotchRepeatMode?)? {
        let js = AppleScriptRunner.literal(ytReadJS)
        let script = """
        tell application id \(AppleScriptRunner.literal(bundleID))
            if not running then return ""
            repeat with w in windows
                repeat with t in tabs of w
                    if URL of t contains "music.youtube.com" then
                        return do JavaScript \(js) in t
                    end if
                end repeat
            end repeat
            return ""
        end tell
        """
        return parseYTMState(runOsascript(script))
    }

    private static func toggleSafariYouTubeMusicLike(bundleID: String) -> Bool? {
        let js = AppleScriptRunner.literal(ytToggleLikeJS)
        let script = """
        tell application id \(AppleScriptRunner.literal(bundleID))
            repeat with w in windows
                repeat with t in tabs of w
                    if URL of t contains "music.youtube.com" then
                        return do JavaScript \(js) in t
                    end if
                end repeat
            end repeat
            return ""
        end tell
        """
        guard let out = runOsascript(script) else { return nil }
        return out == "true" ? true : out == "false" ? false : nil
    }

    private static func cycleSafariYouTubeMusicRepeat(bundleID: String) -> NotchRepeatMode? {
        let js = AppleScriptRunner.literal(ytCycleRepeatJS)
        let script = """
        tell application id \(AppleScriptRunner.literal(bundleID))
            repeat with w in windows
                repeat with t in tabs of w
                    if URL of t contains "music.youtube.com" then
                        return do JavaScript \(js) in t
                    end if
                end repeat
            end repeat
            return ""
        end tell
        """
        return runOsascript(script).flatMap(NotchRepeatMode.init(rawValue:))
    }

    private static func readChromiumYouTubeMusic(bundleID: String) -> (liked: Bool?, repeatMode: NotchRepeatMode?)? {
        let js = AppleScriptRunner.literal(ytReadJS)
        let script = """
        tell application id \(AppleScriptRunner.literal(bundleID))
            if not running then return ""
            repeat with w in windows
                repeat with t in tabs of w
                    if URL of t contains "music.youtube.com" then
                        return execute t javascript \(js)
                    end if
                end repeat
            end repeat
            return ""
        end tell
        """
        return parseYTMState(runOsascript(script))
    }

    private static func toggleChromiumYouTubeMusicLike(bundleID: String) -> Bool? {
        let js = AppleScriptRunner.literal(ytToggleLikeJS)
        let script = """
        tell application id \(AppleScriptRunner.literal(bundleID))
            repeat with w in windows
                repeat with t in tabs of w
                    if URL of t contains "music.youtube.com" then
                        return execute t javascript \(js)
                    end if
                end repeat
            end repeat
            return ""
        end tell
        """
        guard let out = runOsascript(script) else { return nil }
        return out == "true" ? true : out == "false" ? false : nil
    }

    private static func cycleChromiumYouTubeMusicRepeat(bundleID: String) -> NotchRepeatMode? {
        let js = AppleScriptRunner.literal(ytCycleRepeatJS)
        let script = """
        tell application id \(AppleScriptRunner.literal(bundleID))
            repeat with w in windows
                repeat with t in tabs of w
                    if URL of t contains "music.youtube.com" then
                        return execute t javascript \(js)
                    end if
                end repeat
            end repeat
            return ""
        end tell
        """
        return runOsascript(script).flatMap(NotchRepeatMode.init(rawValue:))
    }

    private static func readYouTubeMusicAX(pid: Int32) -> (liked: Bool?, repeatMode: NotchRepeatMode?)? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        guard let windows = axAttribute(app, kAXWindowsAttribute) as? [AXUIElement],
              let main = windows.first else { return nil }
        let roles = [kAXButtonRole as String, kAXCheckBoxRole as String]
        var likeBudget = 600
        let likeBtn = findAXElement(in: main, roles: roles, budget: &likeBudget) {
            let t = axText($0).lowercased()
            return t == "like" || t.contains("like this") || t.contains("remove like")
        }
        var repBudget = 600
        let repBtn = findAXElement(in: main, roles: roles, budget: &repBudget) {
            axText($0).lowercased().contains("repeat")
        }
        let liked: Bool? = likeBtn.flatMap { btn in
            let t = axText(btn).lowercased()
            if t.contains("remove") { return true }
            if let num = axAttribute(btn, kAXValueAttribute) as? NSNumber { return num.boolValue }
            return false
        }
        let repMode: NotchRepeatMode? = repBtn.map { btn in
            let t = axText(btn).lowercased()
            if t.contains("one") { return .one }
            if t.contains("all") || t.contains("on") { return .all }
            return .off
        }
        guard liked != nil || repMode != nil else { return nil }
        return (liked, repMode)
    }

    private static func pressYouTubeMusicLikeAX(pid: Int32) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let app = AXUIElementCreateApplication(pid)
        guard let windows = axAttribute(app, kAXWindowsAttribute) as? [AXUIElement],
              let main = windows.first else { return false }
        var budget = 600
        guard let btn = findAXElement(in: main, roles: [kAXButtonRole as String, kAXCheckBoxRole as String], budget: &budget, matching: {
            let t = axText($0).lowercased()
            return t == "like" || t.contains("like this") || t.contains("remove like")
        }) else { return false }
        return AXUIElementPerformAction(btn, kAXPressAction as CFString) == .success
    }

    private static func pressYouTubeMusicRepeatAX(pid: Int32) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let app = AXUIElementCreateApplication(pid)
        guard let windows = axAttribute(app, kAXWindowsAttribute) as? [AXUIElement],
              let main = windows.first else { return false }
        var budget = 600
        guard let btn = findAXElement(in: main, roles: [kAXButtonRole as String, kAXCheckBoxRole as String], budget: &budget, matching: {
            axText($0).lowercased().contains("repeat")
        }) else { return false }
        return AXUIElementPerformAction(btn, kAXPressAction as CFString) == .success
    }

    // MARK: - AX Helpers

    private static func axAttribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func axText(_ element: AXUIElement) -> String {
        let title = (axAttribute(element, kAXTitleAttribute) as? String) ?? ""
        let desc = (axAttribute(element, kAXDescriptionAttribute) as? String) ?? ""
        let help = (axAttribute(element, kAXHelpAttribute) as? String) ?? ""
        return [title, desc, help].filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func findAXElement(in root: AXUIElement, roles: [String], budget: inout Int,
                                      matching predicate: (AXUIElement) -> Bool) -> AXUIElement? {
        guard budget > 0 else { return nil }
        budget -= 1
        if let role = axAttribute(root, kAXRoleAttribute) as? String,
           roles.contains(role),
           predicate(root) {
            return root
        }
        guard let children = axAttribute(root, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        for child in children {
            if let found = findAXElement(in: child, roles: roles, budget: &budget, matching: predicate) { return found }
            if budget <= 0 { break }
        }
        return nil
    }
}
