// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import AudioToolbox
import Combine
import IOKit.pwr_mgt
import QuartzCore
import SwiftUI

/// The island over the lock screen: music on a pane of Liquid Glass between
/// the clock and the login controls, the activities as a line under the
/// clock, the padlock at the camera, and the padlock sounds. The
/// island drives it from its own session state, after it has handled the
/// same change. Music keeps its reader through that handoff, and the overlay
/// Space is reused so the system transition does not rebuild Space topology.
final class NotchLockScreenService {
    static let shared = NotchLockScreenService()

    private struct Frames: Equatable {
        struct Island: Equatable {
            let frame: CGRect
            let cameraWidth: CGFloat
            let floating: Bool
        }
        var player: CGRect?
        var row: CGRect?
        var island: Island?
    }

    private let model = NotchLockScreenModel()
    /// The player and the line of activities.
    private var scene: [NotchLockScreenPanel] = []
    private var artExpandPanel: NotchLockScreenPanel?
    private var artExpandDismissWork: DispatchWorkItem?
    private var unlockingArtExpandPanel: NotchLockScreenPanel?
    private var levelPanel: NotchLockScreenPanel?
    private var levelDismissWork: DispatchWorkItem?
    private var levelPanelHideWork: DispatchWorkItem?
    private var faceUnlockPanel: NotchLockScreenPanel?
    private var faceUnlockFillLightPanel: NotchLockScreenPanel?
    private var faceUnlockHideWork: DispatchWorkItem?
    private var faceUnlockHoverTimer: Timer?
    private var faceUnlockPolicy = NotchFaceUnlockTriggerPolicy()
    private var cursorWasInNotchZone = false
    private var wasSleepingOrDisplayOff = false
    private var musicPersistenceWork: DispatchWorkItem?
    private var displayWakeAssertion: IOPMAssertionID = 0
    private var displayWakeTimer: Timer?
    private var unlockWatchTimer: Timer?
    private var unlockAppObserver: NSObjectProtocol?
    private var unlockSpaceObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var systemWakeObserver: NSObjectProtocol?
    private var displaySleepObserver: NSObjectProtocol?
    private var sawLoginWindowOnScreen = false
    private var lastObservedPlaying = false
    private var lastObservedTrackID: NotchMusicIdentity?
    private var island: NotchLockScreenPanel?
    private var space: NotchOverlaySpace?
    /// Dedicated level-400 Space for the player widget, activity row, and
    /// expanded artwork so `sceneSpace.setVisible(false)` atomically hides
    /// all lock-screen widgets in 1 vsync on unlock while the padlock finishes.
    private var sceneSpace: NotchOverlaySpace?
    private var cachedSpace: NotchOverlaySpace?
    private var preparationWork: DispatchWorkItem?
    private var sceneWork: DispatchWorkItem?
    private var presentationGeneration = 0
    private var playbackSubscription: AnyCancellable?
    private var screenObserver: NSObjectProtocol?
    private var padlockWork: DispatchWorkItem?
    private var shownFrames = Frames()
    private var wasLocked = false
    private var isScreenSaver = false

    private init() {
        model.onArtworkExpandChanged = { [weak self] expanded in
            self?.setArtworkExpanded(expanded)
        }
        Task { @MainActor [weak self] in
            NotchFaceUnlockService.shared.onStageChanged = { [weak self] stage in
                self?.handleFaceUnlockStageChanged(stage)
            }
            NotchFaceUnlockService.shared.onFillLightChanged = { [weak self] active in
                self?.handleFaceUnlockFillLightChanged(active)
            }
        }
    }

    var isShowing: Bool { space != nil }

    /// Prepare the empty, hidden Space while the desktop is settled. No lock
    /// screen windows or background readers are started by this preparation.
    func prepare() {
        guard NotchLockScreenSupport.isEnabled() else {
            preparationWork?.cancel(); preparationWork = nil
            cachedSpace?.close(); cachedSpace = nil
            return
        }
        guard space == nil, cachedSpace == nil, preparationWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.preparationWork = nil
            guard NotchLockScreenSupport.isEnabled(), self.space == nil, self.cachedSpace == nil else { return }
            self.cachedSpace = NotchOverlaySpace(absoluteLevel: NotchLockScreenSupport.spaceLevel, initiallyVisible: false)
        }
        preparationWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    func sync(_ session: NotchSessionState) {
        let locking = session.locked && !wasLocked
        let startingScreenSaver = session.showsScreenSaver && !isScreenSaver
        let leavingFaceUnlockSurface = !(session.showsLockScreen || session.showsScreenSaver)
        let sleepingNow = session.sleeping || session.displaysSleeping
        let wakingFromSleepOrLid = (session.showsLockScreen || session.showsScreenSaver)
            && wasSleepingOrDisplayOff && !sleepingNow

        wasLocked = session.locked
        if sleepingNow {
            let enteringSleep = !wasSleepingOrDisplayOff
            wasSleepingOrDisplayOff = true
            faceUnlockPolicy.handleDisplaySleep()
            stopFaceUnlock(dismissPanel: true)
            if enteringSleep {
                MainActor.assumeIsolated { NotchFaceUnlockService.shared.invalidateCameraAfterSleep() }
            }
        } else {
            wasSleepingOrDisplayOff = false
        }

        if locking {
            faceUnlockPolicy.handleLock(displaysSleeping: sleepingNow)
            Task { @MainActor in NotchFaceUnlockService.shared.prewarmModel() }
        }
        if !session.locked {
            model.playedWhileLocked = false
        }
        if leavingFaceUnlockSurface {
            faceUnlockPolicy.handleUnlock()
            stopFaceUnlock(dismissPanel: true)
        }

        let lockFeatureEnabled = NotchLockScreenSupport.isEnabled() || NotchFaceUnlockSupport.isEnabled()
        let showLockScreen = session.showsLockScreen && lockFeatureEnabled
        let showScreenSaver = session.showsScreenSaver && lockFeatureEnabled

        if showScreenSaver || showLockScreen {
            let enteringScreenSaver = showScreenSaver && !showLockScreen
            isScreenSaver = enteringScreenSaver
            if space == nil {
                show(closingPadlock: locking && !enteringScreenSaver, screenSaver: enteringScreenSaver)
            } else {
                // Mirror lock screen and screen saver seamlessly without tearing
                // down the player widget, expanded artwork, activities, or HUD.
                if scene.isEmpty, sceneWork == nil, NotchLockScreenSupport.isEnabled() {
                    let frames = Self.frames()
                    let gates = currentGates()
                    if model.gates != gates { model.gates = gates }
                    scheduleScene(frames: frames, gates: gates)
                }
                syncMusicPersistenceTimer(for: NotchMusicService.shared.playback)
                syncLockScreenWakeAssertion()
            }
            startFaceUnlockHoverWatch()
            if startingScreenSaver {
                Task { @MainActor in NotchFaceUnlockService.shared.prewarmModel() }
            }
            if wakingFromSleepOrLid {
                MainActor.assumeIsolated { NotchFaceUnlockService.shared.prepareCameraAfterWake() }
                if faceUnlockPolicy.shouldAutoScanOnWake(isLocked: true, autoScanEnabled: NotchFaceUnlockSupport.autoScanOnWake()) {
                    triggerFaceUnlock(reason: .wake)
                }
            }
        } else {
            isScreenSaver = false
            hide(unlocking: !session.locked && session.canPresent, stopsSources: !session.canPresent)
        }
    }

    /// The island is off: nothing it started keeps running.
    func close() {
        preparationWork?.cancel(); preparationWork = nil
        wasLocked = false
        isScreenSaver = false
        model.playedWhileLocked = false
        hide(unlocking: false, stopsSources: true)
        cachedSpace?.close(); cachedSpace = nil
    }

    func playSound(locking: Bool) {
        guard let url = NotchLockScreenSupport.soundURL(locking: locking) else { return }
        var sound: SystemSoundID = 0
        guard AudioServicesCreateSystemSoundID(url as CFURL, &sound) == noErr else { return }
        // Asked for here, so it plays even with interface sound effects off
        // in System Settings. The alert volume and the sound effects output
        // still apply, as they do to the Mac's own sounds.
        var interface: UInt32 = 0
        AudioServicesSetProperty(kAudioServicesPropertyIsUISound, UInt32(MemoryLayout<SystemSoundID>.size), &sound,
                                 UInt32(MemoryLayout<UInt32>.size), &interface)
        AudioServicesPlaySystemSoundWithCompletion(sound) { AudioServicesDisposeSystemSoundID(sound) }
    }

    /// Where each part goes on the displays as they are now.
    private static func frames() -> Frames {
        var frames = Frames()
        // macOS draws the clock and the password field on the main display.
        let main = CGMainDisplayID()
        if let screen = (NSScreen.screens.first(where: { $0.notchDisplayID == main }) ?? NSScreen.screens.first)?.frame {
            frames.player = NotchLockScreenLayout.playerFrame(in: screen)
            frames.row = NotchLockScreenLayout.rowFrame(in: screen)
        }
        // The island's own reading of its camera, with the fit the person set.
        let geometry = NotchService.shared.geometry
        if geometry.isNotched,
           NSScreen.screens.contains(where: { $0.frame == geometry.screen && $0.safeAreaInsets.top > 0 }),
           let frame = NotchLockScreenLayout.islandFrame(in: geometry.screen,
                                                         cameraWidth: geometry.bareCutout.width,
                                                         cameraHeight: geometry.bareCutout.height) {
            frames.island = Frames.Island(frame: frame, cameraWidth: geometry.bareCutout.width, floating: false)
        } else if NSScreen.screens.contains(where: { $0.frame == geometry.screen }),
                  let frame = NotchLockScreenLayout.capsuleFrame(
                    in: geometry.screen, size: geometry.restingSize(showsContent: false), drop: geometry.floatingDrop) {
            frames.island = Frames.Island(frame: frame, cameraWidth: 0, floating: true)
        }
        return frames
    }

    private func show(closingPadlock: Bool, screenSaver: Bool = false) {
        guard space == nil,
              let space = cachedSpace ?? NotchOverlaySpace(absoluteLevel: NotchLockScreenSupport.spaceLevel, initiallyVisible: false) else { return }
        preparationWork?.cancel(); preparationWork = nil
        cachedSpace = nil
        presentationGeneration += 1
        let generation = presentationGeneration
        let frames = Self.frames()
        // Settled before any view reads it, so a padlock about to close is
        // drawn open from its first frame.
        padlockWork?.cancel()
        model.resetPresentation(resetDismissal: true)
        lastObservedPlaying = NotchMusicService.shared.playback?.isPlaying == true
        lastObservedTrackID = NotchMusicService.shared.playback.map(NotchMusicIdentity.init)
        model.padlockOpen = closingPadlock
        model.islandRetracted = closingPadlock
        let gates = currentGates()
        if model.gates != gates { model.gates = gates }
        let island = frames.island.map { placement in
            // Extend the panel 8 pts above screen.maxY (islandTopBleed) so the
            // black background covers the NSHostingView safe-area inset that
            // would otherwise leave a gap between the capsule and the bezel.
            let frame = placement.frame
            let bleed = placement.floating ? 0 : NotchLockScreenLayout.islandTopBleed
            let panelFrame = CGRect(x: frame.minX, y: frame.minY,
                                    width: frame.width, height: frame.height + bleed)
            return Self.makePanel(frame: panelFrame, content: NotchLockScreenIsland(
                model: model, size: frame.size, cameraWidth: placement.cameraWidth, floating: placement.floating))
        }
        let panels = [island].compactMap { $0 }
        guard !panels.isEmpty || frames.row != nil || (gates.music && frames.player != nil) else {
            recycle(space); return
        }
        // Joined before they are first shown, the windows belong to this
        // Space alone and are drawn over the lock screen and screen saver.
        for panel in panels { space.add(panel) }
        space.setVisible(true)
        self.space = space
        self.scene = []
        self.island = island
        self.isScreenSaver = screenSaver
        shownFrames = frames
        syncMusicPersistenceTimer(for: NotchMusicService.shared.playback)
        if NotchLockScreenSupport.isEnabled() {
            scheduleScene(frames: frames, gates: gates)
        }
        if closingPadlock {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self, self.presentationGeneration == generation, self.space != nil else { return }
                withAnimation(VorssaintMotion.openSpring) {
                    self.model.islandRetracted = false
                }
            }
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.presentationGeneration == generation, self.space != nil else { return }
                withAnimation(VorssaintMotion.microSpring) {
                    self.model.padlockOpen = false
                }
            }
            padlockWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: work)
        }
        for panel in panels {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.24
                context.timingFunction = VorssaintMotion.smoothTiming
                panel.animator().alphaValue = 1
            }
        }
        playbackSubscription = NotchMusicService.shared.$playback
            .receive(on: DispatchQueue.main)
            .sink { [weak self] playback in
                guard let self else { return }
                let nowPlaying = playback?.isPlaying == true
                let trackID = playback.map(NotchMusicIdentity.init)
                if nowPlaying, !self.model.playedWhileLocked {
                    self.model.playedWhileLocked = true
                }
                // If the user dismissed the compact player via its hover `×`,
                // bring it right back when playback resumes (e.g. keyboard Play)
                // or a new playing track begins.
                if self.model.playerDismissed, nowPlaying,
                   (!self.lastObservedPlaying || trackID != self.lastObservedTrackID) {
                    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                    withAnimation(VorssaintMotion.spring(VorssaintMotion.expandSpring, reduced: reduceMotion)) {
                        self.model.playerDismissed = false
                    }
                }
                self.lastObservedPlaying = nowPlaying
                self.lastObservedTrackID = trackID
                self.syncMusicPersistenceTimer(for: playback)
                self.syncLockScreenWakeAssertion()
            }
        startEarlyUnlockWatch()
        startFaceUnlockHoverWatch()
        let wsCenter = NSWorkspace.shared.notificationCenter
        wakeObserver = wsCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.space != nil else { return }
                // Re-evaluate wall-clock pause timeout immediately on wake so
                // tracks paused before sleep never linger on the lock screen.
                self.syncMusicPersistenceTimer(for: NotchMusicService.shared.playback)
                if self.wasLocked || self.isScreenSaver {
                    MainActor.assumeIsolated { NotchFaceUnlockService.shared.prepareCameraAfterWake() }
                    self.startFaceUnlockHoverWatch()
                    if self.faceUnlockPolicy.shouldAutoScanOnWake(isLocked: true, autoScanEnabled: NotchFaceUnlockSupport.autoScanOnWake()) {
                        self.triggerFaceUnlock(reason: .wake)
                    }
                }
            }
        systemWakeObserver = wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.space != nil, self.wasLocked || self.isScreenSaver else { return }
                MainActor.assumeIsolated { NotchFaceUnlockService.shared.prepareCameraAfterWake() }
                self.startFaceUnlockHoverWatch()
                if self.faceUnlockPolicy.shouldAutoScanOnWake(isLocked: true, autoScanEnabled: NotchFaceUnlockSupport.autoScanOnWake()) {
                    self.triggerFaceUnlock(reason: .wake)
                }
            }
        displaySleepObserver = wsCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                let enteringSleep = !self.wasSleepingOrDisplayOff
                self.wasSleepingOrDisplayOff = true
                self.faceUnlockPolicy.handleDisplaySleep()
                self.stopFaceUnlock(dismissPanel: true)
                if enteringSleep {
                    MainActor.assumeIsolated { NotchFaceUnlockService.shared.invalidateCameraAfterSleep() }
                }
            }
        // A display attached or rearranged while locked moves the clock, the
        // login controls and the camera; the scene and the padlock follow.
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.space != nil, Self.frames() != self.shownFrames else { return }
                let currentScreenSaver = self.isScreenSaver
                self.hide(unlocking: false, stopsSources: false)
                self.show(closingPadlock: false, screenSaver: currentScreenSaver)
            }
    }

    private func currentGates() -> NotchLockScreenModel.Gates {
        NotchLockScreenModel.Gates(
            music: NotchLockScreenSupport.showsMusic(), timer: NotchTimerSupport.isEnabled(),
            agents: NotchAgentSupport.showsLiveActivity(),
            downloads: NotchSupport.routes(.download), countdown: NotchCalendarSupport.showsCountdown(),
            timeLeft: NotchCalendarSupport.showsTimeLeft())
    }

    /// Mirrors iOS's timed Now Playing persistence: keeps paused controls
    /// accessible for `pausedPersistenceTimeout` after active playback, then
    /// smoothly fades them out so stale tracks aren't exposed later on wake.
    private func syncMusicPersistenceTimer(for playback: NotchPlayback?) {
        musicPersistenceWork?.cancel()
        musicPersistenceWork = nil
        guard let playback else {
            model.musicPersistenceExpired = false
            return
        }
        if playback.isPlaying {
            if model.musicPersistenceExpired {
                let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                withAnimation(VorssaintMotion.spring(VorssaintMotion.expandSpring, reduced: reduce)) {
                    model.musicPersistenceExpired = false
                }
            }
            return
        }
        if let remaining = NotchLockScreenSupport.remainingPausePersistence(
            isPlaying: false,
            lastActivePlaybackAt: NotchMusicService.shared.lastActivePlaybackAt
        ) {
            if model.musicPersistenceExpired {
                model.musicPersistenceExpired = false
            }
            let generation = presentationGeneration
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.presentationGeneration == generation, self.space != nil else { return }
                self.musicPersistenceWork = nil
                guard NotchMusicService.shared.playback?.isPlaying != true else { return }
                let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                withAnimation(VorssaintMotion.spring(VorssaintMotion.collapseSpring, reduced: reduce)) {
                    self.model.musicPersistenceExpired = true
                }
                if self.model.artworkExpanded {
                    self.model.collapseArtwork()
                }
            }
            musicPersistenceWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
        } else {
            if !model.musicPersistenceExpired {
                model.musicPersistenceExpired = true
            }
            if model.artworkExpanded {
                model.collapseArtwork()
            }
        }
    }

    /// Keep hosting-view creation, glass layout and source discovery away
    /// from the first frames of macOS's wallpaper/login transition.
    private func scheduleScene(frames: Frames, gates: NotchLockScreenModel.Gates) {
        sceneWork?.cancel()
        let generation = presentationGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.presentationGeneration == generation,
                  let space = self.space, self.wasLocked || self.isScreenSaver else { return }
            self.sceneWork = nil
            self.showScene(in: space, frames: frames, gates: gates)
        }
        sceneWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func ensureSceneSpace() -> NotchOverlaySpace? {
        if let sceneSpace {
            sceneSpace.setVisible(true)
            return sceneSpace
        }
        let created = NotchOverlaySpace(absoluteLevel: NotchLockScreenSupport.spaceLevel, initiallyVisible: true)
        sceneSpace = created
        return created ?? space
    }

    private func showScene(in space: NotchOverlaySpace, frames: Frames, gates: NotchLockScreenModel.Gates) {
        var newScene: [NotchLockScreenPanel] = []
        if gates.music, let frame = frames.player {
            newScene.append(Self.makePanel(frame: frame, interactive: true,
                                           content: NotchLockScreenPlayer(model: model, size: frame.size)))
        }
        if let frame = frames.row {
            newScene.append(Self.makePanel(frame: frame, content: NotchLockScreenActivities(model: model, size: frame.size)))
        }
        guard !newScene.isEmpty else { return }
        let targetSpace = ensureSceneSpace() ?? space
        startSources(gates)
        for panel in newScene {
            targetSpace.add(panel)
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.26
                context.timingFunction = VorssaintMotion.smoothTiming
                panel.animator().alphaValue = 1
            }
        }
        self.scene = newScene
        self.shownFrames = frames
    }

    private func setArtworkExpanded(_ expanded: Bool) {
        artExpandDismissWork?.cancel()
        artExpandDismissWork = nil
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if expanded {
            guard let space else { model.resetPresentation(); return }
            let main = CGMainDisplayID()
            guard let screenFrame = (NSScreen.screens.first(where: { $0.notchDisplayID == main }) ?? NSScreen.screens.first)?.frame else {
                model.resetPresentation(); return
            }
            if let existing = artExpandPanel {
                existing.alphaValue = 1
                existing.orderFrontRegardless()
            } else {
                let panel = Self.makePanel(
                    frame: screenFrame,
                    interactive: true,
                    content: NotchLockScreenArtExpandView(model: model, size: screenFrame.size)
                )
                // Keep expanded artwork/lyrics in the primary lock Space rather
                // than `sceneSpace` so unlocking smoothly dissolves it out over
                // the desktop while compact lock-screen widgets still vanish in 1 vsync.
                space.add(panel)
                panel.alphaValue = 1
                panel.orderFrontRegardless()
                artExpandPanel = panel
            }
            // Keep the top notch padlock + equalizer and any active level HUD
            // above the full-screen backdrop.
            island?.orderFrontRegardless()
            levelPanel?.orderFrontRegardless()
            faceUnlockPanel?.orderFrontRegardless()
            syncLockScreenWakeAssertion()
            for panel in scene {
                panel.ignoresMouseEvents = true
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = reduceMotion ? 0 : 0.24
                    context.timingFunction = VorssaintMotion.smoothTiming
                    panel.animator().alphaValue = 0
                }
            }
        } else {
            releaseLockScreenWakeAssertion()
            for (index, panel) in scene.enumerated() {
                // Player panel is first when gates.music is true; keep row click-through.
                if index == 0, model.gates.music { panel.ignoresMouseEvents = false }
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = reduceMotion ? 0 : 0.30
                    context.timingFunction = VorssaintMotion.smoothTiming
                    panel.animator().alphaValue = 1
                }
            }
            guard let panel = artExpandPanel else { return }
            let delay: TimeInterval = reduceMotion ? 0 : 0.44
            let generation = presentationGeneration
            let work = DispatchWorkItem { [weak self, weak panel] in
                guard let self, self.presentationGeneration == generation,
                      let panel, self.artExpandPanel === panel, !self.model.artworkExpanded else { return }
                self.artExpandDismissWork = nil
                self.artExpandPanel = nil
                panel.orderOut(nil)
                self.space?.remove(panel)
                Task { @MainActor in NotchLyricsStore.shared.hide() }
            }
            artExpandDismissWork = work
            if delay > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            } else {
                work.perform()
            }
        }
    }

    /// Keeps the display awake past macOS's 10-second lock-screen blanking
    /// timeout while the user is enjoying the expanded music/lyrics view.
    /// Released immediately on collapse, pause, unlock, or screen saver.
    private func syncLockScreenWakeAssertion() {
        let shouldHold = space != nil && model.artworkExpanded
            && NotchMusicService.shared.playback?.isPlaying == true
        if shouldHold {
            if displayWakeAssertion == 0 {
                var id: IOPMAssertionID = 0
                let result = IOPMAssertionCreateWithName(
                    kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    "Vorssaint Lock Screen Music View" as CFString,
                    &id
                )
                if result == kIOReturnSuccess { displayWakeAssertion = id }
            }
            if displayWakeTimer == nil {
                declareLockScreenDisplayActivity()
                let timer = Timer.scheduledTimer(withTimeInterval: 7.0, repeats: true) { [weak self] _ in
                    self?.declareLockScreenDisplayActivity()
                }
                timer.tolerance = 1.0
                displayWakeTimer = timer
            }
        } else {
            releaseLockScreenWakeAssertion()
        }
    }

    private func declareLockScreenDisplayActivity() {
        var activityID: IOPMAssertionID = 0
        _ = IOPMAssertionDeclareUserActivity(
            "Vorssaint Lock Screen Music View" as CFString,
            kIOPMUserActiveLocal,
            &activityID
        )
    }

    private func releaseLockScreenWakeAssertion() {
        displayWakeTimer?.invalidate()
        displayWakeTimer = nil
        if displayWakeAssertion != 0 {
            IOPMAssertionRelease(displayWakeAssertion)
            displayWakeAssertion = 0
        }
    }

    /// Presents Vorssaint's Volume, Brightness, or Keyboard Backlight HUD
    /// directly inside the lock screen's level-400 Space so macOS's stock HUD
    /// never appears over the lock screen clock.
    @discardableResult
    func showLevelFeedback(_ notice: NotchNotice) -> Bool {
        guard let space else { return false }
        let geometry = NotchService.shared.geometry
        let isNotched = geometry.isNotched
            && NSScreen.screens.contains(where: { $0.frame == geometry.screen && $0.safeAreaInsets.top > 0 })
        let bleed: CGFloat = isNotched ? NotchLockScreenLayout.islandTopBleed : 0
        let restingSize = shownFrames.island?.frame.size ?? geometry.restingSize(showsContent: false)
        let islandWidth = shownFrames.island?.frame.width ?? 0
        let cameraWidth = shownFrames.island?.cameraWidth ?? geometry.bareCutout.width
        let cameraHeight = geometry.bareCutout.height
        let expandedHeight = geometry.underNotchLevelSize.height
        // Add the shoulder growth delta so the vertical body sides and padlock/
        // equalizer wings stay at the exact same screen X coordinates as `island`.
        let shoulderDelta = max(0, NotchLayout.shoulder(height: expandedHeight) - NotchLayout.shoulder(height: cameraHeight))
        let hudSize = isNotched
            ? CGSize(width: max(geometry.underNotchLevelSize.width, islandWidth + shoulderDelta * 2),
                     height: expandedHeight)
            : geometry.notice
        let panelFrame: CGRect
        if isNotched {
            let x = geometry.screen.midX - hudSize.width / 2
            let y = geometry.screen.maxY - hudSize.height
            panelFrame = CGRect(x: x, y: y, width: hudSize.width, height: hudSize.height + bleed)
        } else {
            let shadowPad: CGFloat = 18
            let frameW = max(hudSize.width, restingSize.width) + shadowPad * 2
            let frameH = max(hudSize.height, restingSize.height) + shadowPad * 2
            let x = (geometry.screen.midX - frameW / 2).rounded()
            let y = geometry.screen.maxY - max(4, geometry.floatingDrop) - frameH
            panelFrame = CGRect(x: x, y: y, width: frameW, height: frameH)
        }

        levelPanelHideWork?.cancel()
        levelPanelHideWork = nil
        levelDismissWork?.cancel()
        levelDismissWork = nil

        let newlyCreated = levelPanel == nil
        if levelPanel == nil {
            let panel = Self.makePanel(
                frame: panelFrame,
                interactive: false,
                content: NotchLockScreenLevelHUD(
                    model: model,
                    geometry: geometry,
                    floating: !isNotched,
                    restingSize: restingSize,
                    width: hudSize.width,
                    cameraWidth: cameraWidth,
                    bleed: bleed
                )
            )
            space.add(panel)
            panel.alphaValue = 1
            panel.orderFrontRegardless()
            panel.contentView?.layoutSubtreeIfNeeded()
            levelPanel = panel
        } else if let panel = levelPanel {
            if panel.frame != panelFrame { panel.setFrame(panelFrame, display: false) }
            panel.alphaValue = 1
            panel.orderFrontRegardless()
        }
        // Hide the resting padlock island (both notched and floating capsule)
        // while the unified HUD panel owns the top silhouette.
        island?.alphaValue = 0

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let applyNotice = { [weak self] in
            guard let self else { return }
            withAnimation(VorssaintMotion.spring(VorssaintMotion.openSpring, reduced: reduceMotion)) {
                self.model.levelNotice = notice
            }
        }
        if newlyCreated && !reduceMotion {
            DispatchQueue.main.async(execute: applyNotice)
        } else {
            applyNotice()
        }

        let generation = presentationGeneration
        let dismiss = DispatchWorkItem { [weak self] in
            guard let self, self.presentationGeneration == generation else { return }
            self.levelDismissWork = nil
            let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            withAnimation(VorssaintMotion.spring(VorssaintMotion.closeSpring, reduced: reduce)) {
                self.model.levelNotice = nil
            }
            let hideDelay: TimeInterval = reduce ? 0 : 0.36
            let hide = DispatchWorkItem { [weak self] in
                guard let self, self.presentationGeneration == generation, self.model.levelNotice == nil else { return }
                self.levelPanelHideWork = nil
                self.island?.alphaValue = 1
                if let panel = self.levelPanel {
                    self.levelPanel = nil
                    panel.alphaValue = 0
                    panel.orderOut(nil)
                    self.space?.remove(panel)
                }
            }
            self.levelPanelHideWork = hide
            if hideDelay > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + hideDelay, execute: hide)
            } else {
                hide.perform()
            }
        }
        levelDismissWork = dismiss
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: dismiss)
        return true
    }

    private func dismissLevelFeedbackImmediately() {
        levelDismissWork?.cancel()
        levelDismissWork = nil
        levelPanelHideWork?.cancel()
        levelPanelHideWork = nil
        model.levelNotice = nil
        if !model.faceUnlockStage.isActive {
            island?.alphaValue = 1
        }
        guard let panel = levelPanel else { return }
        levelPanel = nil
        panel.alphaValue = 0
        panel.orderOut(nil)
        space?.remove(panel)
    }

    // MARK: - Convenience Face Unlock (Dynamic Island Drop-Down & Triggers)

    @discardableResult
    func triggerFaceUnlock(reason: NotchFaceUnlockTriggerReason) -> Bool {
        guard space != nil, wasLocked || isScreenSaver, NotchFaceUnlockSupport.isEnabled() else { return false }
        dismissLevelFeedbackImmediately()
        return MainActor.assumeIsolated {
            NotchFaceUnlockService.shared.startUnlockScan()
        }
    }

    private func handleFaceUnlockStageChanged(_ stage: NotchFaceUnlockStage) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if stage.isActive {
            guard let space else { return }
            faceUnlockHideWork?.cancel()
            faceUnlockHideWork = nil
            ensureFaceUnlockPanel(in: space)
            // Hide the resting padlock island on both notched and floating displays
            // so the Face ID overlay morphs cleanly from the exact same silhouette.
            island?.alphaValue = 0
            let apply = { [weak self] in
                guard let self else { return }
                withAnimation(VorssaintMotion.spring(VorssaintMotion.openSpring, reduced: reduceMotion)) {
                    self.model.faceUnlockStage = stage
                }
            }
            // Wait 1 runloop tick on newly created panel so SwiftUI animates from
            // resting notch height smoothly down into the expanded Face ID square.
            if !model.faceUnlockStage.isActive && !reduceMotion {
                DispatchQueue.main.async(execute: apply)
            } else {
                apply()
            }
        } else {
            faceUnlockPolicy.recordScanEnded()
            withAnimation(VorssaintMotion.spring(VorssaintMotion.closeSpring, reduced: reduceMotion)) {
                model.faceUnlockStage = .idle
            }
            let generation = presentationGeneration
            let hideDelay: TimeInterval = reduceMotion ? 0 : 0.36
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.presentationGeneration == generation, !self.model.faceUnlockStage.isActive else { return }
                self.faceUnlockHideWork = nil
                if self.levelPanel == nil {
                    self.island?.alphaValue = 1
                }
                if let panel = self.faceUnlockPanel {
                    self.faceUnlockPanel = nil
                    panel.alphaValue = 0
                    panel.orderOut(nil)
                    self.space?.remove(panel)
                }
            }
            faceUnlockHideWork = work
            if hideDelay > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + hideDelay, execute: work)
            } else {
                work.perform()
            }
        }
    }

    private func ensureFaceUnlockPanel(in space: NotchOverlaySpace) {
        let geometry = NotchService.shared.geometry
        let isNotched = geometry.isNotched
            && NSScreen.screens.contains(where: { $0.frame == geometry.screen && $0.safeAreaInsets.top > 0 })
        let bleed: CGFloat = isNotched ? NotchLockScreenLayout.islandTopBleed : 0
        let restingSize = shownFrames.island?.frame.size ?? geometry.restingSize(showsContent: false)
        let cameraWidth = shownFrames.island?.cameraWidth ?? geometry.bareCutout.width
        let cameraHeight = geometry.bareCutout.height
        let expandedHeight: CGFloat = isNotched ? (cameraHeight + 142) : 176
        let expandedShoulder = isNotched ? NotchLayout.shoulder(height: expandedHeight) : 0
        let restingWidth = shownFrames.island?.frame.width ?? (cameraWidth + NotchLockScreenLayout.islandWing * 2)
        let targetBodyWidth = isNotched ? max(cameraWidth + 30, 184) : 176
        let panelWidth = isNotched ? max(restingWidth, targetBodyWidth + expandedShoulder * 2) : max(restingSize.width, 176)
        // Add horizontal room for the subtle ±9pt failure shake + shadow without clipping.
        let shakeMargin: CGFloat = 20
        let frameWidth = panelWidth + shakeMargin * 2

        let panelFrame: CGRect
        if isNotched {
            let x = geometry.screen.midX - frameWidth / 2
            let y = geometry.screen.maxY - expandedHeight - 28
            panelFrame = CGRect(x: x, y: y, width: frameWidth, height: expandedHeight + bleed + 28)
        } else {
            let x = (geometry.screen.midX - frameWidth / 2).rounded()
            let y = geometry.screen.maxY - max(4, geometry.floatingDrop) - expandedHeight - 28
            panelFrame = CGRect(x: x, y: y, width: frameWidth, height: expandedHeight + 28)
        }

        if let existing = faceUnlockPanel {
            if existing.frame != panelFrame { existing.setFrame(panelFrame, display: false) }
            existing.alphaValue = 1
            existing.orderFrontRegardless()
            return
        }

        let panel = Self.makePanel(
            frame: panelFrame,
            interactive: false,
            content: NotchFaceUnlockOverlayView(
                model: model,
                geometry: geometry,
                floating: !isNotched,
                restingSize: restingSize,
                panelWidth: panelWidth,
                expandedHeight: expandedHeight,
                cameraWidth: cameraWidth,
                bleed: bleed
            )
        )
        space.add(panel)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        panel.contentView?.layoutSubtreeIfNeeded()
        faceUnlockPanel = panel
    }

    private func startFaceUnlockHoverWatch() {
        guard faceUnlockHoverTimer == nil, NotchFaceUnlockSupport.isEnabled() else { return }
        cursorWasInNotchZone = isCursorInNotchTriggerZone()
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self, self.space != nil, self.wasLocked || self.isScreenSaver else { return }
            let inside = self.isCursorInNotchTriggerZone()
            if inside && !self.cursorWasInNotchZone {
                self.cursorWasInNotchZone = true
                if self.faceUnlockPolicy.shouldScanOnNotchHover(
                    isLocked: self.wasLocked || self.isScreenSaver,
                    stage: self.model.faceUnlockStage
                ) {
                    self.triggerFaceUnlock(reason: .notchHover)
                }
            } else if !inside {
                self.cursorWasInNotchZone = false
            }
        }
        timer.tolerance = 0.015
        RunLoop.main.add(timer, forMode: .common)
        faceUnlockHoverTimer = timer
    }

    private func isCursorInNotchTriggerZone() -> Bool {
        let mouse = NSEvent.mouseLocation
        let geometry = NotchService.shared.geometry
        let screen = geometry.screen
        guard screen.width > 0, screen.height > 0 else { return false }
        if let islandFrame = shownFrames.island?.frame {
            // Works identically on notched MacBooks and non-notched floating
            // capsules: expands around the padlock island and extends flush to
            // the top edge of the display so flicking the cursor up activates Face ID.
            let expandedWidth = max(islandFrame.width + 160, 360)
            let minY = islandFrame.minY - 40
            let zone = CGRect(
                x: islandFrame.midX - expandedWidth / 2,
                y: minY,
                width: expandedWidth,
                height: (screen.maxY + 12) - minY
            )
            return zone.contains(mouse)
        }
        let zoneWidth: CGFloat = 360
        let zoneHeight = max(geometry.bareCutout.height + 48, 84)
        let zone = CGRect(
            x: screen.midX - zoneWidth / 2,
            y: screen.maxY - zoneHeight,
            width: zoneWidth,
            height: zoneHeight + 12
        )
        return zone.contains(mouse)
    }

    private func handleFaceUnlockFillLightChanged(_ active: Bool) {
        guard active, let space else {
            dismissFaceUnlockFillLightPanel()
            return
        }
        if faceUnlockFillLightPanel != nil { return }
        let geometry = NotchService.shared.geometry
        let screen = geometry.screen
        guard screen.width > 0, screen.height > 0 else { return }
        let panel = Self.makePanel(
            frame: screen,
            interactive: false,
            content: NotchFaceUnlockFillLightOverlayView()
        )
        space.add(panel)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        // Keep the Dynamic Island Face ID overlay visually on top of the white screen fill.
        faceUnlockPanel?.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
        faceUnlockFillLightPanel = panel
    }

    private func dismissFaceUnlockFillLightPanel() {
        guard let panel = faceUnlockFillLightPanel else { return }
        faceUnlockFillLightPanel = nil
        panel.alphaValue = 0
        panel.orderOut(nil)
        space?.remove(panel)
    }

    private func stopFaceUnlock(dismissPanel: Bool, fadeOutOnUnlock: Bool = false) {
        dismissFaceUnlockFillLightPanel()
        faceUnlockHoverTimer?.invalidate()
        faceUnlockHoverTimer = nil
        cursorWasInNotchZone = false
        faceUnlockHideWork?.cancel()
        faceUnlockHideWork = nil
        MainActor.assumeIsolated {
            NotchFaceUnlockService.shared.stopAll(notify: !dismissPanel)
        }
        if dismissPanel {
            let panelToRetire = faceUnlockPanel
            faceUnlockPanel = nil
            // When unlocking smoothly while expanded artwork/lyrics are dissolving,
            // fade the Face ID checkmark out gently and avoid mutating `@Published`
            // `model.faceUnlockStage` mid-frame so SwiftUI doesn't re-render overlays.
            if fadeOutOnUnlock, let panelToRetire, let currentSpace = space,
               !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                Self.fadeOut(panelToRetire, after: 0) { [weak self] in
                    currentSpace.remove(panelToRetire)
                    if self?.faceUnlockPanel == nil {
                        self?.model.faceUnlockStage = .idle
                    }
                }
            } else {
                if model.faceUnlockStage != .idle {
                    model.faceUnlockStage = .idle
                }
                if let panelToRetire {
                    panelToRetire.alphaValue = 0
                    panelToRetire.orderOut(nil)
                    space?.remove(panelToRetire)
                }
            }
            if levelPanel == nil {
                island?.alphaValue = 1
            }
        }
    }

    /// Detects lock-screen unlock at the very start of macOS's unlock dissolve
    /// (watching `CGSSessionScreenIsLocked`, `loginwindow`'s lock-screen window
    /// alpha/presence at 30Hz, active Space change, and foreground app change)
    /// and atomically hides `sceneSpace` via `CGSHideSpaces` so the widget
    /// never ghosts over the unlocked desktop for even a single frame.
    private func startEarlyUnlockWatch() {
        stopEarlyUnlockWatch()
        sawLoginWindowOnScreen = Self.isLoginWindowFullScreenOpaque()

        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self, self.space != nil else { return }
            if self.wasLocked {
                let sessionLocked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool
                if sessionLocked == false {
                    self.dismissSceneForUnlock()
                    return
                }
            }
            guard !self.isScreenSaver else { return }
            // The saver-to-login transition and Face ID password submission
            // can briefly hide loginwindow. Keep the scan alive until the
            // actual session unlock instead of treating that flicker as one.
            if self.model.faceUnlockStage.isActive {
                return
            }
            let loginOpaque = Self.isLoginWindowFullScreenOpaque()
            if loginOpaque {
                self.sawLoginWindowOnScreen = true
            } else if self.sawLoginWindowOnScreen {
                // loginwindow's lock surface just began dissolving or vanished.
                self.dismissSceneForUnlock()
            }
        }
        timer.tolerance = 0.008
        RunLoop.main.add(timer, forMode: .common)
        unlockWatchTimer = timer

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        unlockAppObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self, self.space != nil, !self.isScreenSaver else { return }
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.bundleIdentifier != "com.apple.loginwindow" else { return }
            if self.model.faceUnlockStage.isActive, NotchFaceUnlockService.isScreenLocked() { return }
            self.dismissSceneForUnlock()
        }
        unlockSpaceObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.space != nil, !self.isScreenSaver else { return }
            if self.model.faceUnlockStage.isActive, NotchFaceUnlockService.isScreenLocked() { return }
            if !Self.isLoginWindowFullScreenOpaque() {
                self.dismissSceneForUnlock()
            }
        }
    }

    private static func isLoginWindowFullScreenOpaque() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let mainHeight = NSScreen.screens.first?.frame.height ?? 600
        for info in list {
            guard let owner = info[kCGWindowOwnerName as String] as? String,
                  owner == "loginwindow" else { continue }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard layer >= 200 else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            guard alpha >= 0.99 else { continue }
            if let bounds = info[kCGWindowBounds as String] as? [String: Any],
               let h = (bounds["Height"] as? NSNumber)?.doubleValue,
               h >= Double(mainHeight) * 0.7 {
                return true
            }
        }
        return false
    }

    private func stopEarlyUnlockWatch() {
        unlockWatchTimer?.invalidate()
        unlockWatchTimer = nil
        sawLoginWindowOnScreen = false
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        if let unlockAppObserver {
            workspaceCenter.removeObserver(unlockAppObserver)
            self.unlockAppObserver = nil
        }
        if let unlockSpaceObserver {
            workspaceCenter.removeObserver(unlockSpaceObserver)
            self.unlockSpaceObserver = nil
        }
    }

    private func dismissSceneForUnlock() {
        stopEarlyUnlockWatch()
        stopFaceUnlock(dismissPanel: true, fadeOutOnUnlock: artExpandPanel != nil)
        sceneWork?.cancel(); sceneWork = nil
        releaseLockScreenWakeAssertion()
        artExpandDismissWork?.cancel(); artExpandDismissWork = nil
        levelDismissWork?.cancel(); levelDismissWork = nil
        levelPanelHideWork?.cancel(); levelPanelHideWork = nil
        // Hide the compact widget Space atomically in 1 vsync so the small
        // card and activity row never ghost over the unlocked desktop.
        sceneSpace?.setVisible(false)
        let retiringScene = scene
        let retiringArt = artExpandPanel
        let retiringLevel = levelPanel
        scene = []
        artExpandPanel = nil
        levelPanel = nil

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for panel in retiringScene {
            panel.alphaValue = 0
            panel.orderOut(nil)
            (sceneSpace ?? space)?.remove(panel)
        }
        if let retiringLevel {
            retiringLevel.alphaValue = 0
            retiringLevel.orderOut(nil)
            space?.remove(retiringLevel)
        }
        CATransaction.commit()
        CATransaction.flush()

        if let retiringArt, let space {
            // Smoothly dissolve the full-screen artwork / lyrics view into the
            // unlocked desktop instead of hard-cutting in a single frame.
            beginArtExpandUnlockDissolve(panel: retiringArt, in: space, completion: nil)
        } else if model.artworkExpanded || model.lyricsExpanded || model.levelNotice != nil {
            model.resetPresentation()
            NotchLyricsStore.shared.hide()
        }
    }

    private func beginArtExpandUnlockDissolve(
        panel: NotchLockScreenPanel,
        in space: NotchOverlaySpace,
        completion: (() -> Void)?
    ) {
        unlockingArtExpandPanel = panel
        panel.ignoresMouseEvents = true

        // Keep the SwiftUI artwork/lyrics tree completely frozen during the
        // unlock dissolve (zero @Published writes, zero layout, zero lyricsSlide,
        // zero re-blur on the main thread) and drive a pure 120Hz WindowServer
        // GPU layer fade + subtle zoom-through straight into the unlocked desktop.
        let finish: () -> Void = { [weak self, weak panel] in
            if let panel {
                panel.orderOut(nil)
                space.remove(panel)
                if self?.unlockingArtExpandPanel === panel {
                    self?.unlockingArtExpandPanel = nil
                }
            }
            if let self {
                self.model.lyricsExpanded = false
                self.model.artworkExpanded = false
                self.model.levelNotice = nil
            }
            NotchLyricsStore.shared.hide()
            completion?()
        }

        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard !reduce else {
            panel.alphaValue = 0
            finish()
            return
        }

        Self.gpuDissolveOut(panel, duration: 0.36, completion: finish)
    }

    private func dismissArtExpandImmediately() {
        releaseLockScreenWakeAssertion()
        artExpandDismissWork?.cancel()
        artExpandDismissWork = nil
        if model.artworkExpanded || model.lyricsExpanded {
            model.resetPresentation()
            Task { @MainActor in NotchLyricsStore.shared.hide() }
        }
        guard let panel = artExpandPanel else { return }
        artExpandPanel = nil
        panel.alphaValue = 0
        panel.orderOut(nil)
        space?.remove(panel)
    }

    private func startSources(_ gates: NotchLockScreenModel.Gates) {
        if gates.music { NotchMusicService.shared.start() }
        if gates.downloads { NotchDownloadService.shared.syncWithPreferences() }
        // An event chosen from its menu counts down with the countdown for every event off.
        if gates.countdown || gates.timeLeft || !NotchCalendarSupport.chosenCountdowns().isEmpty {
            NotchCalendarService.shared.syncWithPreferences()
        }
        if gates.agents { AgentUsageService.shared.syncWithPreferences() }
    }

    private func hide(unlocking: Bool, stopsSources: Bool) {
        stopEarlyUnlockWatch()
        stopFaceUnlock(dismissPanel: true, fadeOutOnUnlock: unlocking && (artExpandPanel != nil || unlockingArtExpandPanel != nil))
        sceneWork?.cancel(); sceneWork = nil
        musicPersistenceWork?.cancel(); musicPersistenceWork = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        if let systemWakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(systemWakeObserver) }
        systemWakeObserver = nil
        if let displaySleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(displaySleepObserver) }
        displaySleepObserver = nil
        if stopsSources {
            if !scene.isEmpty {
                NotchDownloadService.shared.stop()
                NotchCalendarService.shared.stop()
                AgentUsageService.shared.pause()
            }
            NotchMusicService.shared.stop()
        }
        playbackSubscription = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        padlockWork?.cancel()
        padlockWork = nil
        isScreenSaver = false
        guard let space else { return }
        presentationGeneration += 1
        let generation = presentationGeneration
        let scene = scene, island = island, artExpand = artExpandPanel, level = levelPanel
        let inFlightUnlockArt = unlockingArtExpandPanel
        let retiringSceneSpace = sceneSpace
        releaseLockScreenWakeAssertion()
        artExpandDismissWork?.cancel()
        artExpandDismissWork = nil
        levelDismissWork?.cancel()
        levelDismissWork = nil
        levelPanelHideWork?.cancel()
        levelPanelHideWork = nil
        let shouldSmoothDissolveArt = unlocking && artExpand != nil
        if !shouldSmoothDissolveArt && inFlightUnlockArt == nil,
           (model.artworkExpanded || model.lyricsExpanded || model.levelNotice != nil
            || model.playerDismissed || model.musicPersistenceExpired) {
            model.resetPresentation(resetDismissal: true)
            NotchLyricsStore.shared.hide()
        } else if shouldSmoothDissolveArt {
            model.playerDismissed = false
            model.musicPersistenceExpired = false
        }
        self.scene = []
        self.artExpandPanel = nil
        self.levelPanel = nil
        self.island = nil
        self.space = nil
        self.sceneSpace = nil
        // Immediately hide the compact widget Space atomically so the small
        // player card and activity row never ghost over the unlocked desktop.
        retiringSceneSpace?.setVisible(false)
        let retiringImmediateArt = unlocking ? [] : [artExpand, inFlightUnlockArt].compactMap { $0 }
        if !unlocking { self.unlockingArtExpandPanel = nil }
        let retiringAll = scene + retiringImmediateArt + [level].compactMap { $0 }
        if !retiringAll.isEmpty {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            scene.forEach {
                $0.alphaValue = 0
                $0.orderOut(nil)
                (retiringSceneSpace ?? space).remove($0)
            }
            retiringImmediateArt.forEach {
                $0.alphaValue = 0
                $0.orderOut(nil)
                space.remove($0)
            }
            if let level {
                level.alphaValue = 0
                level.orderOut(nil)
                space.remove(level)
            }
            CATransaction.commit()
            CATransaction.flush()
        }
        retiringSceneSpace?.close()

        if shouldSmoothDissolveArt, let artExpand {
            if island == nil {
                beginArtExpandUnlockDissolve(panel: artExpand, in: space) { [weak self] in
                    self?.recycle(space)
                }
                return
            } else {
                beginArtExpandUnlockDissolve(panel: artExpand, in: space, completion: nil)
            }
        }

        guard unlocking, let island else {
            island?.orderOut(nil)
            if let island { space.remove(island) }
            if !unlocking || inFlightUnlockArt == nil {
                recycle(space)
            } else {
                // Keep Space alive briefly until the in-flight unlock dissolve finishes.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.38) { [weak self] in
                    self?.recycle(space)
                }
            }
            return
        }
        withAnimation(VorssaintMotion.microSpring) {
            model.padlockOpen = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
            guard let self, self.presentationGeneration == generation, self.space == nil else { return }
            withAnimation(VorssaintMotion.closeSpring) {
                self.model.islandRetracted = true
            }
        }
        Self.fadeOut(island, after: 0.36) { [weak self] in
            space.remove(island)
            self?.recycle(space)
        }
    }

    private func recycle(_ space: NotchOverlaySpace) {
        space.setVisible(false)
        guard NotchLockScreenSupport.isEnabled(), cachedSpace == nil else { space.close(); return }
        cachedSpace = space
    }

    private static func fadeOut(_ panel: NSPanel, after delay: TimeInterval, completion: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.20
                context.timingFunction = VorssaintMotion.smoothTiming
                panel.animator().alphaValue = 0
            }, completionHandler: {
                panel.orderOut(nil)
                completion()
            })
        }
    }

    /// Pure Core Animation GPU compositor dissolve (rasterizes the frozen
    /// full-screen layer once, then animates opacity + subtle 1.0 → 1.045
    /// zoom-through on the WindowServer GPU at locked 120Hz with zero SwiftUI
    /// main-thread redraws).
    private static func gpuDissolveOut(_ panel: NSPanel, duration: TimeInterval, completion: @escaping () -> Void) {
        guard let contentView = panel.contentView else {
            panel.alphaValue = 0
            completion()
            return
        }
        contentView.wantsLayer = true
        guard let layer = contentView.layer else {
            panel.alphaValue = 0
            completion()
            return
        }

        let timing = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        var finished = false
        let completeOnce = {
            guard !finished else { return }
            finished = true
            completion()
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Re-anchor to center without shifting frame so scale expands symmetrically.
        let frame = layer.frame
        layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer.position = CGPoint(x: frame.midX, y: frame.midY)
        layer.shouldRasterize = true
        layer.rasterizationScale = panel.backingScaleFactor
        CATransaction.commit()

        CATransaction.begin()
        CATransaction.setCompletionBlock {
            DispatchQueue.main.async(execute: completeOnce)
        }

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = layer.presentation()?.opacity ?? layer.opacity
        fade.toValue = Float(0.0)
        fade.duration = duration
        fade.timingFunction = timing
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 1.0
        scale.toValue = 1.045
        scale.duration = duration
        scale.timingFunction = timing
        scale.fillMode = .forwards
        scale.isRemovedOnCompletion = false

        layer.opacity = 0
        layer.transform = CATransform3DMakeScale(1.045, 1.045, 1)
        layer.add(fade, forKey: "unlock.fade")
        layer.add(scale, forKey: "unlock.scale")
        CATransaction.commit()

        // Hard safety fallback in case Core Animation completion is dropped on space change.
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.06, execute: completeOnce)
    }

    private static func makePanel<Content: View>(frame: CGRect, interactive: Bool = false,
                                                 content: Content) -> NotchLockScreenPanel {
        let panel = NotchLockScreenPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                         backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.level = NotchPanel.normalLevel
        // Keep lock-screen panels bound exclusively to their level-400 overlay
        // Space (never `.canJoinAllSpaces`), so they cannot leak onto desktop
        // Spaces during unlock transitions.
        panel.collectionBehavior = [.stationary, .ignoresCycle, .fullScreenAuxiliary]
        // Only the player's pane takes clicks, where it draws. Left unset, a
        // window lets clicks through its clear pixels, so the room around the
        // pane and a player with no song pass them to the lock screen beneath.
        // Set to false, the whole frame would take them even with nothing shown.
        if !interactive { panel.ignoresMouseEvents = true }
        let container = NSView(frame: CGRect(origin: .zero, size: frame.size))
        container.wantsLayer = true
        container.autoresizingMask = [.width, .height]
        let host = NotchLockScreenHostingView(rootView: AnyView(content))
        host.sizingOptions = []
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        panel.contentView = container
        panel.setFrame(frame, display: false)
        return panel
    }
}

/// Never key and never main: while the Mac is locked every keystroke belongs
/// to the password field, and a click on the player must not take it away.
final class NotchLockScreenPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    // A window that never holds key focus would otherwise draw its glass as
    // an inactive window does, flat and dull.
    @objc func _hasActiveAppearanceIgnoringKeyFocus() -> Bool { true }
    override func accessibilitySubrole() -> NSAccessibility.Subrole? { .unknown }

    /// Borderless non-activating panels inside the menu bar / notch area are
    /// otherwise constrained by AppKit to sit below the menu bar, which drops
    /// the island down from the camera and leaves a gap beneath the bezel.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

private final class NotchLockScreenHostingView: NSHostingView<AnyView> {
    // The panel is never key, so a button has to answer the first click.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
