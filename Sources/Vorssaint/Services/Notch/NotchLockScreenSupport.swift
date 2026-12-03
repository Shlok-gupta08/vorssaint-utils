// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation
import CoreGraphics

/// What the lock screen reads out under the clock, in the order the line
/// gives them up when it runs short.
enum NotchLockScreenActivity: String, CaseIterable, Identifiable {
    case timer, calendar, agents, downloads

    var id: String { rawValue }
}

enum NotchLockScreenSupport {
    /// The Space level macOS gives the notifications it shows over the lock
    /// screen, one step above the lock screen's own 300. A window in a Space
    /// at this level is drawn over the lock screen; the same window without
    /// it, even at the shielding window level, stays behind it.
    static let spaceLevel: Int32 = 400

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        NotchSupport.isEnabled(in: defaults) && defaults.bool(forKey: DefaultsKey.notchLockScreen)
    }

    static func playsSounds(in defaults: UserDefaults = .standard) -> Bool {
        NotchSupport.isEnabled(in: defaults) && defaults.bool(forKey: DefaultsKey.notchLockSounds)
    }

    /// Music follows the island's Music section, not its resting choice: an
    /// island that rests empty still has music to show when locked.
    static func showsMusic(in defaults: UserDefaults = .standard) -> Bool {
        NotchSupport.modules(in: defaults).contains(.music)
    }

    /// A paused song stays while the Mac is locked once it has played there,
    /// so it can be resumed; one paused long before never takes the screen.
    static func showsMusic(isPlaying: Bool, playedWhileLocked: Bool) -> Bool {
        isPlaying || playedWhileLocked
    }

    /// How long a paused track stays visible on the lock screen and screen
    /// saver after active playback ends (mirrors iOS Lock Screen Now Playing).
    /// Wall-clock based so sleeping or closing the lid automatically expires
    /// stale tracks before wake.
    static let pausedPersistenceTimeout: TimeInterval = 10 * 60

    /// Returns whether the lock screen / screen saver should display the music
    /// widget at `now`: always while actively playing (unless dismissed with
    /// the hover `×`), or while paused within `timeout` seconds of the most
    /// recent active playback.
    static func showsMusic(
        isPlaying: Bool,
        lastActivePlaybackAt: Date?,
        now: Date = Date(),
        dismissed: Bool = false,
        timeout: TimeInterval = pausedPersistenceTimeout
    ) -> Bool {
        guard !dismissed else { return false }
        if isPlaying { return true }
        guard let lastActivePlaybackAt, timeout > 0 else { return false }
        let elapsed = now.timeIntervalSince(lastActivePlaybackAt)
        return elapsed >= 0 && elapsed < timeout
    }

    /// Remaining seconds before a paused widget expires from the lock screen
    /// or screen saver, or `nil` if playing or already expired.
    static func remainingPausePersistence(
        isPlaying: Bool,
        lastActivePlaybackAt: Date?,
        now: Date = Date(),
        timeout: TimeInterval = pausedPersistenceTimeout
    ) -> TimeInterval? {
        guard !isPlaying, let lastActivePlaybackAt, timeout > 0 else { return nil }
        let elapsed = now.timeIntervalSince(lastActivePlaybackAt)
        guard elapsed >= 0 else { return nil }
        let remaining = timeout - elapsed
        return remaining > 0 ? remaining : nil
    }

    /// The timer is suspended while locked, so a countdown that reaches its
    /// end there is read as finished rather than stuck at zero.
    static func timerFinished(_ session: NotchTimerSession, at now: TimeInterval) -> Bool {
        session.completed || session.deadline.map { now >= $0 } == true
    }

    static func activities(timer: Bool, calendar: Bool, agents: Bool, downloads: Bool) -> [NotchLockScreenActivity] {
        NotchLockScreenActivity.allCases.filter {
            switch $0 {
            case .timer: return timer
            case .calendar: return calendar
            case .agents: return agents
            case .downloads: return downloads
            }
        }
    }

    /// A song's position, as the island's player shows it.
    static func timestamp(_ interval: TimeInterval) -> String {
        let seconds = interval.isFinite ? Int(min(604_800, max(0, interval))) : 0
        return seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    /// The padlock sounds macOS plays in its own settings. A release that
    /// moves them falls back to alert sounds rather than going quiet.
    static func soundURL(locking: Bool, fileManager: FileManager = .default) -> URL? {
        if let padlock = Bundle(path: "/System/Library/Frameworks/SecurityInterface.framework")?
            .url(forResource: locking ? "lock" : "unlock", withExtension: "aif") {
            return padlock
        }
        let alert = URL(fileURLWithPath: "/System/Library/Sounds/\(locking ? "Tink" : "Pop").aiff")
        return fileManager.fileExists(atPath: alert.path) ? alert : nil
    }
}

/// macOS draws the lock screen's date, clock and login controls in one window
/// over the whole display, so their room is kept by measure. On macOS 26 and
/// 27 the date and clock end 236 points from the top of a 956-point display,
/// and the name, picture, password field and hint take the lowest 218.
/// Activities read as a line under the clock, where a phone keeps its lock
/// screen widgets; music plays on its pane between that line and the login
/// controls.
enum NotchLockScreenLayout {
    /// A taller display draws a larger clock.
    static func clockBottom(screenHeight: CGFloat) -> CGFloat { max(236, screenHeight * 0.247) }
    static let rowGap: CGFloat = 18
    static let rowHeight: CGFloat = 30
    // Seats the player pane with clean breathing room right above the profile
    // picture / login controls while staying anchored in the lower third.
    static let loginClearance: CGFloat = 216
    /// The player's room, with space around its pane for the cover's glow.
    static let playerWidth: CGFloat = 460
    static let paneWidth: CGFloat = 404
    /// A title, the timeline and the buttons, the least the player shows.
    static let minimumPlayerHeight: CGFloat = 190

    private static func readable(_ screen: CGRect) -> Bool {
        [screen.minX, screen.minY, screen.width, screen.height].allSatisfy(\.isFinite)
            && screen.width >= playerWidth + 32 && screen.height > 0
    }

    /// The line of activities under the clock.
    static func rowFrame(in screen: CGRect) -> CGRect? {
        guard readable(screen) else { return nil }
        let width = min(screen.width - 64, 1000)
        let top = screen.maxY - clockBottom(screenHeight: screen.height) - rowGap
        guard top - rowHeight >= screen.minY + loginClearance else { return nil }
        return CGRect(x: (screen.midX - width / 2).rounded(), y: top - rowHeight, width: width, height: rowHeight)
    }

    /// The player's room: under the line of activities, over the login controls.
    static func playerFrame(in screen: CGRect) -> CGRect? {
        guard let row = rowFrame(in: screen) else { return nil }
        let bottom = screen.minY + loginClearance
        let height = row.minY - 10 - bottom
        guard height >= minimumPlayerHeight else { return nil }
        return CGRect(x: (screen.midX - playerWidth / 2).rounded(), y: bottom, width: playerWidth, height: height)
    }

    /// The island as it rests with something beside the camera: one wing on
    /// each side, the padlock in the first.
    static let islandWing: CGFloat = 44
    // The panel extends 8 pts above screen.maxY into the hardware notch bezel
    // so the NSHostingView safe-area inset is hidden behind the black fill
    // rather than appearing as a gap beneath the hardware notch.
    static let islandTopBleed: CGFloat = 8

    /// The locked island hung from the top of `screen`, around its camera.
    static func islandFrame(in screen: CGRect, cameraWidth: CGFloat, cameraHeight: CGFloat) -> CGRect? {
        guard [screen.width, screen.height, cameraWidth, cameraHeight].allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        let width = min(screen.width - 24, cameraWidth + islandWing * 2)
        guard width > cameraWidth else { return nil }
        // Centred on the camera to the half point: a notch only comes on Retina displays.
        return CGRect(x: screen.midX - width / 2, y: screen.maxY - cameraHeight, width: width, height: cameraHeight)
    }

    /// A display without a camera still gets the lock indicator, in the same
    /// floating capsule position used by its everyday island.
    static func capsuleFrame(in screen: CGRect, size: CGSize, drop: CGFloat) -> CGRect? {
        guard [screen.width, screen.height, size.width, size.height, drop].allSatisfy({ $0.isFinite }),
              screen.width > 0, screen.height > 0, size.width > 0, size.height > 0 else { return nil }
        let width = min(screen.width - 24, max(52, size.width))
        return CGRect(x: (screen.midX - width / 2).rounded(),
                      y: screen.maxY - max(4, drop) - size.height,
                      width: width, height: size.height)
    }
}
