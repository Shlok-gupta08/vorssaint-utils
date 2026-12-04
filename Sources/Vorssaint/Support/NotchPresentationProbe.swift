// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

#if VORSSAINT_DEVELOPMENT
import AppKit
import SwiftUI
import QuartzCore

/// Exercises the production window host without touching user preferences, files,
/// clipboard, keyboard input or hardware controls. Tests keep the window
/// invisible; the separate, explicitly requested notice preview is visible.
enum NotchPresentationProbe {
    /// Exercise the production backdrop, including its native glass rendering,
    /// without changing the app's preferences or making the test windows visible.
    private static func surface(_ presentation: NotchBackdropPresentation) -> AnyView {
        AnyView(NotchSurfaceBackground(presentation: presentation, glass: CommandLine.arguments.contains("--glass"))
            .environment(\.colorScheme, .dark))
    }

    /// The floating buttons take the same glass choice as `surface`. The suite
    /// is only registered, so nothing is written to disk.
    private static let glassDefaults: UserDefaults = {
        let defaults = UserDefaults(suiteName: "com.vorssaint.tests.notch-presentation")!
        defaults.register(defaults: [DefaultsKey.notchLiquidGlassEnabled: CommandLine.arguments.contains("--glass")])
        return defaults
    }()

    /// Reduce Transparency and Increase Contrast keep the buttons solid.
    private static var quickAccessGlass: Bool {
        guard #available(macOS 26, *) else { return false }
        let workspace = NSWorkspace.shared
        return CommandLine.arguments.contains("--glass") && !workspace.accessibilityDisplayShouldReduceTransparency
            && !workspace.accessibilityDisplayShouldIncreaseContrast
    }

    private static func quickAccess(_ motion: NotchQuickAccessMotion, _ backdrop: NotchBackdropPresentation) -> AnyView {
        AnyView(NotchQuickAccessView(service: .shared, motion: motion, backdrop: backdrop).defaultAppStorage(glassDefaults))
    }

    /// The glass gradient must follow the visible lip, not the larger reserved
    /// canvas, and content transitions must never cover or fade the backdrop.
    private static func checkBackdrop(_ host: NotchWindowHost, failures: inout [String]) {
        host.synchronizeBackdropProbe()
        let background = host.backdropProbeFrame
        if !host.backdropProbeFollowsSilhouette {
            failures.append("backdrop contour differs from the animated silhouette")
        }
        let visible = host.visibleFrame.size
        // A floating capsule's contour lies inside the surface it was drawn for.
        let drawn = host.silhouetteProbeFloatingGap.map {
            NotchLayout.capsuleBody(in: CGRect(origin: .zero, size: visible), gap: $0)
        } ?? CGRect(origin: .zero, size: visible)
        if abs(background.width - drawn.width) > 2 || abs(background.height - drawn.height) > 2
            || abs(background.minY - drawn.minY) > 0.5 {
            failures.append("backdrop detached from the animated silhouette: \(background), visible \(visible)")
        }
        if !host.backdropProbeIndependent {
            failures.append("content transition obscured the backdrop")
        }
    }

    private static func checkHiddenReveal(screen: NSScreen) -> [String] {
        var failures: [String] = []
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for (safeArea, silhouette): (CGFloat, NotchSilhouette) in [(0, .notch), (32, .notch), (0, .capsule)] {
            let geometry = NotchGeometry(screen: screen.frame, safeAreaTop: safeArea,
                                         cameraWidth: safeArea > 0 ? 210 : 0, silhouette: silhouette)
            let host = NotchWindowHost(content: AnyView(Color.clear), geometry: geometry, size: geometry.collapsed, background: surface,
                                      quickAccess: quickAccess)
            host.panel.alphaValue = 0
            host.panel.ignoresMouseEvents = true
            func advance(_ seconds: TimeInterval) {
                RunLoop.current.run(until: Date().addingTimeInterval(seconds))
            }
            // Reopen at the unchanged size, then interrupt a reveal and reopen
            // at another size. Neither may reuse the concealed, expanded mask.
            for (index, size) in [geometry.expanded, geometry.expanded, geometry.peek].enumerated() {
                host.panel.orderOut(nil)
                host.present(size: size, geometry: geometry, animated: true,
                             quickAccess: .initial, revealFromHidden: true, usesGlass: true)
                if host.quickAccessProbeInteractive && !reduceMotion {
                    failures.append("hidden reveal exposed floating controls before the island")
                }
                host.panel.orderFrontRegardless()
                advance(0.08)
                if !reduceMotion && !(host.visibleFrame.height > 0 && host.visibleFrame.height < size.height) {
                    failures.append("hidden reveal has no intermediate frames (opening \(index), safe area \(safeArea))")
                }
                if abs(host.panel.frame.maxY - screen.frame.maxY) > 0.5
                    || abs(host.contentTopOnScreen - screen.frame.maxY) > 0.5
                    || !host.containsHover(CGPoint(x: screen.frame.midX, y: screen.frame.maxY)) {
                    failures.append("hidden reveal detached from the screen edge or lost stationary hover")
                }
                if !reduceMotion && host.contains(CGPoint(x: screen.frame.midX, y: host.panel.frame.maxY - size.height + 2)) {
                    failures.append("hidden reveal accepted clicks in unrevealed content")
                }
                if index == 1 { continue }
                advance(1)
                if abs(host.visibleFrame.height - size.height) > 0.5 || !host.quickAccessProbeInteractive {
                    failures.append("hidden reveal failed to settle with usable floating controls")
                }
            }
            host.hide(animated: true)
            let closingResizes = host.resizeCount
            for _ in 0..<10 { host.hide(animated: true) }
            if !reduceMotion && host.resizeCount != closingResizes {
                failures.append("repeated hidden refreshes restarted the withdrawal")
            }
            advance(NotchQuickAccessLayout.withdrawalDuration + 0.08)
            checkBackdrop(host, failures: &failures)
            if !reduceMotion && (!host.panel.isVisible || host.visibleFrame.height <= 0
                                  || host.visibleFrame.height >= geometry.peek.height) {
                failures.append("hidden withdrawal has no intermediate frames")
            }
            if host.quickAccessProbeInteractive || !host.panel.ignoresMouseEvents {
                failures.append("departing island or floating controls retained mouse input")
            }
            host.present(size: geometry.expanded, geometry: geometry, animated: true,
                         quickAccess: .initial, revealFromHidden: true, usesGlass: true)
            host.panel.orderFrontRegardless()
            advance(1)
            if !host.panel.isVisible || abs(host.visibleFrame.height - geometry.expanded.height) > 0.5
                || !host.quickAccessProbeInteractive || !host.panel.ignoresMouseEvents {
                failures.append("reopening during withdrawal lost the island, controls or prior mouse policy")
            }
            host.hide(animated: true)
            advance(1)
            if host.panel.isVisible || host.quickAccessProbeInteractive || host.quickAccessProbeTrackingAreas != 0 {
                failures.append("settled withdrawal left a window or floating control active")
            }
            host.present(size: geometry.expanded, geometry: geometry, animated: true,
                         quickAccess: .initial, revealFromHidden: true, usesGlass: true)
            host.panel.orderFrontRegardless()
            advance(0.08)
            host.hide(animated: true)
            advance(1)
            if host.panel.isVisible { failures.append("closing during reveal failed to hide the island") }

            host.panel.orderOut(nil)
            host.present(size: geometry.expanded, geometry: geometry, animated: false, revealFromHidden: true, usesGlass: true)
            host.panel.orderFrontRegardless()
            advance(0.03)
            if host.visibleFrame.size != geometry.expanded {
                failures.append("nonanimated hidden reveal did not present its final size immediately")
            }
            host.panel.orderOut(nil)
            host.present(size: geometry.peek, geometry: geometry, animated: true, usesGlass: true)
            host.panel.orderFrontRegardless()
            advance(0.03)
            if host.visibleFrame.size != geometry.peek {
                failures.append("ordinary first presentation unexpectedly animated from a hidden panel")
            }
            // Opening a page into an ordered-out panel sizes the island at once,
            // as Reduce Motion does. The page waits for the surface beneath it
            // instead of showing in the resting shape.
            host.panel.orderOut(nil)
            host.present(size: geometry.expanded, geometry: geometry, animated: true,
                         transitionContent: .reveal, usesGlass: true)
            let fadeStarted = host.contentProbeAnimating
            if host.contentProbeBlurred || host.contentProbeGrowing {
                failures.append("a page opened at once blurred or grew as if the island moved")
            }
            host.panel.orderFrontRegardless()
            advance(0.02)
            if geometry.floats && (!fadeStarted || host.contentProbeOpacity < 0.7) {
                failures.append("a floating page waited before becoming legible")
            } else if !geometry.floats && (!fadeStarted || host.contentProbeOpacity > 0.01) {
                failures.append("a page opened at once showed before the island reached its size")
            }
            advance(0.3)
            if host.visibleFrame.size != geometry.expanded || host.contentProbeOpacity != 1 {
                failures.append("a page opened at once did not appear once the island reached its size")
            }
            host.hide(animated: true)
            host.hide(animated: false)
            if host.panel.isVisible { failures.append("nonanimated withdrawal did not hide the island immediately") }
            host.close()
        }
        return failures
    }

    private final class NoticePreviewModel: ObservableObject {
        @Published var notice: NotchNotice
        init(_ notice: NotchNotice) { self.notice = notice }
    }

    /// Exercises real compositor frames and Space reuse without locking the
    /// Mac, changing preferences or starting any media/device readers.
    private static func runCameraTransitionsAndExit() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        guard let screen = NSScreen.main else { print("CAMERA TRANSITIONS FAILED: no display"); exit(1) }
        var failures: [String] = []
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        func advance(_ duration: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(duration)) }
        for fit in [0.0, -10] {
            let geometry = NotchGeometry(screen: screen.frame, safeAreaTop: 45, cameraWidth: 250,
                                         cameraFit: NotchCameraFit(width: fit, height: 0))
            let rest = geometry.restingSize(showsContent: false)
            let host = NotchWindowHost(content: AnyView(Color.clear), geometry: geometry, size: rest)
            host.animatesContentArrival = false
            host.panel.alphaValue = 0.01
            host.panel.ignoresMouseEvents = true
            host.panel.orderFrontRegardless()
            advance(0.05)
            for opening in [true, false, true, false] {
                let target = opening ? geometry.underNotchLevelSize : rest
                host.present(size: target, geometry: geometry, animated: true,
                             transitionContent: opening ? .reveal : .depart)
                var intermediate = false
                var overlappingFade = false
                let origin = opening ? geometry.coveringPhysicalCamera(rest) : geometry.underNotchLevelSize
                let destination = geometry.coveringPhysicalCamera(target)
                for _ in 0..<40 {
                    advance(0.015)
                    let size = host.visibleFrame.size
                    let widthProgress = (size.width - origin.width) / (destination.width - origin.width)
                    let heightProgress = (size.height - origin.height) / (destination.height - origin.height)
                    if abs(widthProgress - heightProgress) > 0.03 {
                        failures.append("native width and height moved as separate stages")
                    }
                    if opening, size.height < target.height - 0.5, host.contentProbeOpacity > 0.01 {
                        overlappingFade = true
                    }
                    if size.width < 249.5 || host.panel.frame.width < 249.5 {
                        failures.append("a native frame narrowed through the physical camera (fit \(fit))")
                    }
                    if size.height > geometry.cameraHeight + 0.02 {
                        if let path = host.silhouetteProbePath {
                            let box = path.boundingBoxOfPath
                            let radius = NotchLayout.surfaceRadius(height: geometry.cameraHeight)
                            let shoulder = min(NotchLayout.shoulder(height: geometry.cameraHeight), max(0, (box.width - 250) / 2))
                            for y in [(shoulder + box.maxY - radius) / 2] {
                                if !path.contains(CGPoint(x: box.midX - 124.99, y: y))
                                    || !path.contains(CGPoint(x: box.midX + 124.99, y: y)) {
                                    failures.append("the meter's side walls narrowed inside the physical camera")
                                }
                            }
                        }
                    }
                    if host.contentProbeGrowing || host.contentProbeBlurred {
                        failures.append("a meter scaled or blurred separately from its silhouette")
                    }
                    if size.height > rest.height + 0.5 && size.height < geometry.underNotchLevelSize.height - 0.5 {
                        intermediate = true
                    }
                }
                if !reduced && !intermediate { failures.append("a level transition snapped instead of morphing") }
                if opening && !reduced && !overlappingFade { failures.append("the meter waited until the unfold finished before fading in") }
            }
            host.close()
        }
        if let space = NotchOverlaySpace(absoluteLevel: NotchLockScreenSupport.spaceLevel, initiallyVisible: false) {
            let panel = NSPanel(contentRect: CGRect(x: screen.frame.minX, y: screen.frame.minY, width: 2, height: 2),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.alphaValue = 0
            panel.ignoresMouseEvents = true
            for _ in 0..<4 {
                space.add(panel)
                space.setVisible(true)
                panel.orderFrontRegardless()
                if !space.probeHolds(panel) { failures.append("a reused overlay lost its private Space membership") }
                panel.orderOut(nil)
                space.remove(panel)
                space.setVisible(false)
                if space.probeHolds(panel) { failures.append("a retired panel remained attached to the cached Space") }
            }
            space.close()
        } else { failures.append("could not create the lock-screen overlay Space") }
        print(failures.isEmpty ? "CAMERA TRANSITIONS AND OVERLAY REUSE OK"
              : "CAMERA TRANSITIONS FAILED\n" + Array(Set(failures)).sorted().joined(separator: "\n"))
        exit(failures.isEmpty ? 0 : 1)
    }

    private struct NoticePreviewContent: View {
        @ObservedObject var model: NoticePreviewModel
        let geometry: NotchGeometry
        var body: some View { NotchNoticeView(notice: model.notice, geometry: geometry) }
    }

    /// An explicitly requested preview uses the real notice and animation host,
    /// with no connection, audio adjustment or preference change.
    private static func previewNoticeAndExit(title: String, levelEvent: NotchEvent? = nil) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        guard let screen = NSScreen.main else { print("NOTCH PREVIEW FAILED: no display"); exit(1) }
        let cameraWidth = screen.auxiliaryTopRightArea.flatMap { right in
            screen.auxiliaryTopLeftArea.map { max(0, right.minX - $0.maxX) }
        } ?? 0
        var measurements = NotchMenuBarMeasurements()
        let geometry = NotchGeometry(screen: screen.frame, safeAreaTop: screen.safeAreaInsets.top,
            cameraWidth: cameraWidth, menuBarHeight: measurements.height(
                displayID: screen.notchDisplayID, frame: screen.frame, visibleTop: screen.visibleFrame.maxY,
                scale: screen.backingScaleFactor, statusBarThickness: NSStatusBar.system.thickness))
        let notice = levelEvent.map {
            NotchNotice(event: $0, title: title, detail: "65%",
                        symbol: $0 == .brightness ? "sun.max.fill" : "speaker.wave.2.fill", level: 0.65)
        } ?? NotchNotice(event: .accessory, title: FeatureStrings.notchActivities(L10n.shared.language).connected,
                                detail: title, symbol: NotchAccessorySupport.symbol(name: title, majorClass: 0x04, minorClass: 0x06))
        let size = geometry.isNotched && notice.isLevelFeedback ? geometry.underNotchLevelSize
            : geometry.noticeSize(wingWidth: notice.preferredWingWidth)
        // Leave enough time to inspect a development-only level preview using
        // Accessibility without adjusting hardware or extending real feedback.
        let duration: TimeInterval = levelEvent == nil ? NotchEvent.accessory.duration : 12
        if levelEvent != nil { app.setActivationPolicy(.accessory) }
        let model = NoticePreviewModel(notice)
        let content = NoticePreviewContent(model: model, geometry: geometry)
            .frame(width: size.width, height: size.height).background(.black)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        let idle = geometry.restingSize(showsContent: false)
        let host = NotchWindowHost(content: AnyView(content), geometry: geometry, size: idle)
        host.animatesContentArrival = levelEvent == nil || !geometry.isNotched
        host.panel.ignoresMouseEvents = true
        host.panel.title = levelEvent == nil ? "Connection preview" : "Level preview"
        host.panel.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            host.present(size: size, geometry: geometry, animated: true, transitionContent: .reveal)
        }
        if let event = levelEvent {
            print("LEVEL PREVIEW physical=\(geometry.isNotched) camera=\(geometry.cameraWidth)x\(geometry.cameraHeight) surface=\(size)")
            for (index, level) in [0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 0.8, 0.7, 0.6, 0.5].enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3 + Double(index) * 0.15) {
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        model.notice = NotchNotice(event: event, title: title, detail: "\(Int(level * 100))%",
                                                   symbol: notice.symbol, level: level)
                    }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1 + duration) {
            host.present(size: idle, geometry: geometry, animated: true, transitionContent: .dismiss)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2 + duration) {
            host.close()
            print("NOTCH NOTICE PREVIEW OK")
            exit(0)
        }
        app.run()
        exit(1)
    }

    /// Reads the bounds the window server currently shows for a window; while
    /// Mission Control animates a frame change these trail the requested frame.
    private static func serverSize(of window: NSWindow) -> CGSize? {
        guard window.windowNumber > 0,
              let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(window.windowNumber))
                            as? [[String: Any]])?.first,
              let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
              let width = bounds["Width"], let height = bounds["Height"] else { return nil }
        return CGSize(width: width, height: height)
    }

    /// Opt-in: shows Mission Control on this Mac for a few seconds. Inside it
    /// the window server animates every frame change of a window on screen,
    /// smearing the island's settled pixels over its reserved bounds; the host
    /// must apply its frames there as immediately as it does on the desktop.
    private static func runMissionControlAndExit() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        guard let screen = NSScreen.main else { print("NOTCH MISSION CONTROL PROBE FAILED: no display"); exit(1) }
        var failures: [String] = []
        func advance(_ seconds: TimeInterval) {
            RunLoop.current.run(until: Date().addingTimeInterval(seconds))
        }
        func toggleMissionControl() {
            let launcher = Process()
            launcher.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            launcher.arguments = ["-b", "com.apple.exposelauncher"]
            do { try launcher.run() } catch { failures.append("could not toggle Mission Control: \(error)") }
        }
        let geometry = NotchGeometry(screen: screen.frame, safeAreaTop: screen.safeAreaInsets.top,
                                     cameraWidth: screen.safeAreaInsets.top > 0 ? 210 : 0)
        let host = NotchWindowHost(content: AnyView(Color.clear), geometry: geometry, size: geometry.collapsed, background: surface,
                                  quickAccess: quickAccess)
        let restingAlpha: CGFloat = 0.01
        host.panel.alphaValue = restingAlpha
        host.panel.ignoresMouseEvents = true
        host.panel.orderFrontRegardless()
        host.present(size: geometry.expanded, geometry: geometry, animated: false, quickAccess: .initial, usesGlass: true)
        // A plain window shows the mode itself: on the desktop its new size
        // reads back at once, in Mission Control the previous size lingers.
        let witness = NSWindow(contentRect: CGRect(x: screen.frame.minX, y: screen.frame.minY, width: 2, height: 2),
                               styleMask: [.borderless], backing: .buffered, defer: false)
        witness.isOpaque = false
        witness.backgroundColor = .clear
        witness.hasShadow = false
        witness.alphaValue = 0
        witness.ignoresMouseEvents = true
        witness.isReleasedWhenClosed = false
        witness.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let witnessContent = NSView(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
        witnessContent.wantsLayer = true
        witness.contentView = witnessContent
        witness.orderFrontRegardless()
        let idleProbeCount = host.missionControlFrameProbeCount
        advance(0.5)
        if host.missionControlFrameProbeCount != idleProbeCount {
            failures.append("the island probed window frames on the desktop")
        }
        func witnessLags() -> Bool {
            let side: CGFloat = witness.frame.width > 2 ? 2 : 40
            witness.setFrame(CGRect(x: screen.frame.minX, y: screen.frame.minY, width: side, height: side), display: false)
            witnessContent.layoutSubtreeIfNeeded()
            CATransaction.flush()
            return serverSize(of: witness).map { abs($0.width - side) > 0.5 } ?? false
        }
        if witnessLags() { failures.append("the desktop already animated a plain frame change") }
        if host.isConcealedForMissionControl { failures.append("the island hid on the desktop") }
        toggleMissionControl()
        advance(2)
        guard witnessLags() else {
            print("NOTCH MISSION CONTROL PROBE FAILED: Mission Control did not engage; nothing was verified")
            witness.orderOut(nil)
            host.close()
            exit(1)
        }
        if !host.isConcealedForMissionControl || host.panel.alphaValue != 0
            || host.containsHover(CGPoint(x: screen.frame.midX, y: screen.frame.maxY)) {
            failures.append("the island still covers desktop names or accepts hover in Mission Control")
        }
        for (size, access) in [(geometry.collapsed, nil), (geometry.expanded, NotchQuickAccessConfiguration.initial),
                               (geometry.collapsed, nil)] {
            let concealedBefore = host.concealedFrameChanges
            host.present(size: size, geometry: geometry, animated: true,
                         transitionContent: access == nil ? .dismiss : .reveal, quickAccess: access, usesGlass: access != nil)
            var settled = false
            host.whenSettled { settled = true }
            // The server must show the reserved frame throughout, and the
            // settled one the moment it is released.
            func smear() -> CGSize? {
                guard let shown = serverSize(of: host.panel),
                      abs(shown.width - host.panel.frame.width) > 0.5 || abs(shown.height - host.panel.frame.height) > 0.5
                else { return nil }
                return shown
            }
            var smeared: CGSize?
            let deadline = Date().addingTimeInterval(3)
            while !settled && smeared == nil && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.008))
                smeared = smear()
            }
            if smeared == nil { smeared = smear() }
            if let smeared {
                failures.append("Mission Control animated the island's frame to \(size): showing \(smeared), reserved \(host.panel.frame.size)")
            } else if !settled {
                failures.append("the island did not settle at \(size) inside Mission Control")
            }
            advance(0.7)
            if let smeared = smear() {
                failures.append("the settled island still shows \(smeared) for a frame of \(host.panel.frame.size)")
            }
            if !host.panel.isVisible { failures.append("the island stayed off screen after settling at \(size)") }
            if host.concealedFrameChanges == concealedBefore {
                failures.append("the host applied the frame change to \(size) on screen inside Mission Control")
            }
        }
        toggleMissionControl()
        advance(1.5)
        if host.isConcealedForMissionControl || abs(host.panel.alphaValue - restingAlpha) > 0.001
            || !host.panel.ignoresMouseEvents {
            failures.append("the island did not restore its prior visibility and input policy after Mission Control")
        }
        toggleMissionControl()
        advance(2)
        if !host.isConcealedForMissionControl { failures.append("the second Mission Control entry did not conceal the island") }
        host.panel.orderOut(nil)
        toggleMissionControl()
        advance(1.5)
        if host.isConcealedForMissionControl || abs(host.panel.alphaValue - restingAlpha) > 0.001 {
            failures.append("an ordered-out island did not restore without another hover event")
        }
        witness.orderOut(nil)
        host.close()
        print("NOTCH MISSION CONTROL PROBE \(failures.isEmpty ? "OK" : "FAILED")")
        failures.forEach { print($0) }
        exit(failures.isEmpty ? 0 : 1)
    }

    /// Asks the window server, not AppKit, where a click would land: a pixel
    /// it does not count as the window's own passes the click to the app
    /// behind even when the view would take it. Needs a visible window, so it
    /// is a separate, explicitly requested check.
    private static func runQuickAccessClicksAndExit() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        guard let screen = NSScreen.main else { print("QUICK ACCESS CLICKS FAILED: no display"); exit(1) }
        let geometry = NotchGeometry(screen: screen.frame, safeAreaTop: screen.safeAreaInsets.top,
                                     cameraWidth: screen.safeAreaInsets.top > 0 ? 210 : 0)
        let host = NotchWindowHost(content: AnyView(Color.clear), geometry: geometry, size: geometry.collapsed, background: surface,
                                   quickAccess: quickAccess)
        host.panel.orderFrontRegardless()
        var failures: [String] = []
        func lands(_ point: CGPoint) -> Bool {
            NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == host.panel.windowNumber
        }
        for side in NotchQuickAccessSide.allCases {
            let configuration = NotchQuickAccessConfiguration(side: side, actions: [.explore, .settings, .module(.timer)])
            host.present(size: geometry.expanded, geometry: geometry, animated: false, quickAccess: configuration, usesGlass: true)
            RunLoop.current.run(until: Date().addingTimeInterval(0.6))
            for point in host.quickAccessProbeCenters {
                let missed = (0..<16).first { step in
                    let angle = CGFloat(step) * .pi / 8
                    let radius = NotchQuickAccessLayout.diameter / 2 - 2
                    return !lands(CGPoint(x: point.x + cos(angle) * radius, y: point.y + sin(angle) * radius))
                }
                if let missed { failures.append("a \(side) control passed a click near its rim at \(missed * 45 / 2)° to the app behind") }
                let gap = side == .bottom ? CGPoint(x: point.x, y: point.y + 28)
                    : CGPoint(x: point.x + (side == .left ? 28 : -28), y: point.y)
                if lands(gap) { failures.append("the transparent gap beside a \(side) control kept a click from the app behind") }
            }
        }
        host.close()
        print(failures.isEmpty ? "QUICK ACCESS CLICKS OK glass=\(quickAccessGlass)"
              : "QUICK ACCESS CLICKS FAILED glass=\(quickAccessGlass)\n" + failures.joined(separator: "\n"))
        exit(failures.isEmpty ? 0 : 1)
    }

    /// Render the same deck row used by the live island, including asymmetric
    /// sides and a widened secondary. This catches overlap that size-only
    /// service tests cannot detect.
    private static func runSplitPillsAndExit() -> Never {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("build/pill-previews")
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let geometry = NotchGeometry(screen: CGRect(x: 0, y: 0, width: 1440, height: 900),
                                     safeAreaTop: 0, cameraWidth: 0, silhouette: .capsule)
        func pill(_ title: String, width: CGFloat, artwork: Bool = false) -> some View {
            HStack(spacing: 5) {
                if artwork {
                    RoundedRectangle(cornerRadius: 3).fill(.pink.gradient)
                        .frame(width: NotchCapsuleLayout.artworkSide(geometry),
                               height: NotchCapsuleLayout.artworkSide(geometry))
                }
                Text(title).font(.system(size: 10, weight: .medium)).lineLimit(1)
            }
            .foregroundStyle(.white)
            .frame(width: width, height: geometry.stripHeight)
            .background(NotchShape.island(height: geometry.stripHeight, geometry: geometry).fill(.black))
        }
        let compact = NotchPillActivityLayout.compactWidth(bodyHeight: geometry.stripBodyHeight,
                                                         shoulder: NotchCapsuleLayout.side(geometry))
        let agents = NotchCapsuleLayout.agentCompactSurface(providers: 2, reading: "12:34", geometry: geometry).width
        let call = NotchCallSession(id: UUID(), pid: 0, bundleID: "com.apple.FaceTime", appName: "FaceTime",
                                    phase: .active, firstSeen: Date().addingTimeInterval(-65),
                                    connectedAt: Date().addingTimeInterval(-65), muted: false,
                                    canAnswer: false, canEnd: true, canMute: true)
        for (name, left, right, primary, height): (String, [CGFloat], [CGFloat], CGFloat, CGFloat) in [
            ("two", [], [compact], 164, geometry.stripHeight),
            ("three", [agents], [68], 164, geometry.stripHeight),
            ("four", [agents], [68, compact], 164, geometry.stripHeight),
            ("wide-secondary", [142], [68], 164, geometry.stripHeight),
            ("centre-alert", [agents], [68], 240, geometry.stripHeight),
            ("centre-preview", [agents], [68], 280, 160),
            ("left-expanded", [360], [68], 164, 270),
            ("call-compact", [agents], [68], 230, geometry.stripHeight),
            ("call-expanded", [agents], [68], 420, 270)
        ] {
            func extent(_ widths: [CGFloat]) -> CGFloat {
                widths.reduce(0, +) + CGFloat(max(0, widths.count - 1)) * NotchPillActivityLayout.spacing
            }
            let side = max(extent(left), extent(right))
            let size = CGSize(width: primary + (side + NotchPillActivityLayout.spacing) * 2, height: height)
            let row = NotchPillDeckRow(size: size, primaryWidth: primary) {
                HStack(alignment: .top, spacing: NotchPillActivityLayout.spacing) {
                    ForEach(left.indices, id: \.self) { index in
                        if name == "left-expanded" {
                            VStack(spacing: 18) {
                                Text("AI agents").font(.headline)
                                Text("This card opens and closes at the side pill.").font(.subheadline)
                                Text("Claude    Codex    12:34").font(.system(.body, design: .monospaced))
                            }
                            .foregroundStyle(.white).frame(width: left[index], height: height)
                            .background(NotchShape.island(height: height, geometry: geometry).fill(.black))
                        } else if name != "wide-secondary" {
                            NotchPillAgentCompactContent(providers: [.claude, .codex], reading: "12:34", geometry: geometry)
                                .frame(width: left[index], height: geometry.stripHeight)
                                .background(NotchShape.island(height: geometry.stripHeight, geometry: geometry).fill(.black))
                        } else { pill("Agent · working", width: left[index]) }
                    }
                }
            } primary: {
                if name == "call-expanded" {
                    NotchCallPanel(service: .shared, snapshot: call)
                        .frame(width: primary, height: height)
                        .background(NotchShape.island(height: height, geometry: geometry).fill(.black))
                } else if name == "call-compact" {
                    NotchCallStrip(geometry: geometry, size: CGSize(width: primary, height: height), snapshot: call)
                        .background(NotchShape.island(height: height, geometry: geometry).fill(.black))
                } else if height > geometry.stripHeight && name != "left-expanded" {
                    Text("Notification preview\n\nOnly the centre expands.")
                        .font(.system(size: 12)).foregroundStyle(.white)
                        .frame(width: primary, height: height)
                        .background(NotchShape.island(height: height, geometry: geometry).fill(.black))
                } else {
                    pill(name == "centre-alert" ? "◖  Volume   ━━━  50%" : "Song title   ▥", width: primary, artwork: true)
                }
            } right: {
                HStack(spacing: NotchPillActivityLayout.spacing) {
                    ForEach(right.indices, id: \.self) { index in pill("◷  12:34", width: right[index]) }
                }
            }
            let view = row.padding(20).background(Color(red: 0.2, green: 0.25, blue: 0.3))
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: size.width + 40, height: size.height + 40),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            window.alphaValue = 0
            window.orderFrontRegardless()
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { exit(1) }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try! bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent(name + ".png"))
            window.orderOut(nil)
        }
        print("SPLIT PILL SNAPSHOTS OK: \(directory.path)")
        exit(0)
    }

    private static func checkPillCollapse(screen: NSScreen) -> [String] {
        var failures: [String] = []
        let geometry = NotchGeometry(screen: screen.frame, safeAreaTop: 0, cameraWidth: 0, silhouette: .capsule)
        let closed = CGSize(width: 260, height: geometry.stripHeight)
        let host = NotchWindowHost(content: AnyView(Color.clear), geometry: geometry,
                                   size: geometry.expanded, background: surface, quickAccess: quickAccess)
        host.panel.alphaValue = 0
        host.panel.ignoresMouseEvents = true
        host.present(size: geometry.expanded, geometry: geometry, animated: false, quickAccess: .initial)
        host.panel.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        host.setSeparatesPills(true)
        if !host.separatesPillsProbe { failures.append("returning to activities retained a giant unified backdrop") }
        let transitions = host.contentProbeTransitionCount
        host.present(size: closed, geometry: geometry, animated: true, transitionContent: .dismiss)
        RunLoop.current.run(until: Date().addingTimeInterval(0.06))
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            if host.contentProbeTransitionCount <= transitions { failures.append("central-panel dismissal skipped its activity crossfade") }
            host.setSeparatesPills(true)
            if !host.separatesPillsProbe { failures.append("a repeated refresh merged the returning pills") }
        }
        RunLoop.current.run(until: Date().addingTimeInterval(NotchActivityDeckPresentation.settlingDuration + 0.1))
        if !host.separatesPillsProbe || abs(host.visibleFrame.height - closed.height) > 0.5 {
            failures.append("pill closing did not restore independent compact pills")
        }
        // A reopen cancels the pending split, rather than letting an old
        // closing completion remove the newly expanded surface.
        host.setSeparatesPills(false)
        host.present(size: geometry.expanded, geometry: geometry, animated: false)
        host.setSeparatesPills(true)
        host.present(size: closed, geometry: geometry, animated: true)
        host.setSeparatesPills(false)
        host.present(size: geometry.expanded, geometry: geometry, animated: true, transitionContent: .reveal)
        RunLoop.current.run(until: Date().addingTimeInterval(0.06))
        let shellHeight = NotchLayout.capsuleBody(in: CGRect(origin: .zero, size: geometry.expanded),
            gap: geometry.floatingGap ?? 0).height
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           host.handoffShellProbeFrame.map({ abs($0.height - shellHeight) < 1 }) != true {
            failures.append("a central panel waited for settling before drawing its background")
        }
        RunLoop.current.run(until: Date().addingTimeInterval(NotchActivityDeckPresentation.settlingDuration + 0.1))
        if host.separatesPillsProbe || abs(host.visibleFrame.height - geometry.expanded.height) > 0.5 {
            failures.append("reopening a closing pill inherited a stale split completion")
        }
        if host.handoffShellProbeFrame != nil { failures.append("a temporary panel shell survived into normal native motion") }
        host.close()
        return failures
    }

    private static func checkIndependentPillResize(screen: NSScreen) -> [String] {
        var failures: [String] = []
        for (safeArea, silhouette): (CGFloat, NotchSilhouette) in [(0, .capsule), (0, .notch), (32, .notch)] {
        let geometry = NotchGeometry(screen: screen.frame, safeAreaTop: safeArea,
                                     cameraWidth: safeArea > 0 ? 210 : 0, silhouette: silhouette)
        let compact = CGSize(width: 400, height: geometry.stripHeight)
        let expanded = CGSize(width: min(screen.frame.width - 24, 1040), height: 280)
        let host = NotchWindowHost(content: AnyView(Color.clear), geometry: geometry, size: compact, background: surface)
        host.panel.alphaValue = 0
        host.panel.ignoresMouseEvents = true
        host.setSeparatesPills(true)
        host.present(size: compact, geometry: geometry, animated: false)
        host.panel.orderFrontRegardless()
        for target in [expanded, compact, expanded, compact] {
            let backdropTicks = host.backdropProbeTicks
            host.setSeparatesPills(true)
            host.present(size: target, geometry: geometry, animated: true)
            RunLoop.current.run(until: Date().addingTimeInterval(0.06))
            if !host.independentSurfaceProbe {
                failures.append("an individual activity resize created a unified island mask or backdrop")
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.7))
            if !host.independentSurfaceProbe {
                failures.append("settling an individual activity merged the side pills")
            }
            if host.backdropProbeTicks != backdropTicks || host.backdropProbeScheduled {
                failures.append("independent card resizing scheduled an unnecessary native backdrop redraw")
            }
        }
        host.close()
        }
        return failures
    }

    /// Camera and simulated-notch fixtures use the same deck layout, viewport
    /// and compact content as the running island, with deterministic readings.
    private static func runAttachedActivitiesAndExit() -> Never {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("build/notch-previews")
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for physical in [true, false] {
            let geometry = NotchGeometry(screen: CGRect(x: 0, y: 0, width: 1440, height: 900),
                safeAreaTop: physical ? 32 : 0, cameraWidth: physical ? 210 : 0, menuBarHeight: 32,
                compactSideRoom: 600, silhouette: .notch)
            let satellite = NotchAttachedActivityLayout.satelliteGeometry(geometry)
            for state in ["two", "three", "four", "wide-secondary", "centre-alert", "left-expanded", "centre-expanded", "footer"] {
                let musicGeometry = geometry.compactMusicGeometry
                let primary = CGSize(width: physical ? musicGeometry.compactActivitySize.width : 200,
                    height: state == "centre-expanded" ? 260 : state == "centre-alert" ? geometry.underNotchLevelSize.height
                        : state == "footer" && physical ? 64 : 32)
                let agentSize = CGSize(width: state == "left-expanded" ? 340 : state == "wide-secondary" ? 180
                    : physical ? NotchAttachedActivityLayout.compactWidth(reading: "12:34", providers: 2,
                        shoulder: NotchCapsuleLayout.side(satellite)) : 110,
                                       height: state == "left-expanded" ? 260 : 32)
                let layout = NotchActivityDeckPresentation(primary: .music, primarySize: primary,
                    left: state == "two" || state == "footer" ? [] : [(.agents, agentSize)],
                    right: state == "footer" ? [] : state == "four"
                        ? [(.timer, CGSize(width: physical ? NotchAttachedActivityLayout.compactWidth(reading: "12:34",
                            shoulder: NotchCapsuleLayout.side(satellite)) : 76, height: 32)), (.downloads, CGSize(width: 90, height: 32))]
                        : [(.timer, CGSize(width: physical ? NotchAttachedActivityLayout.compactWidth(reading: "12:34",
                            shoulder: NotchCapsuleLayout.side(satellite)) : 76, height: 32))])
                let deck = ZStack(alignment: .top) {
                    ForEach(layout.items) { item in
                        Group {
                            if item.activity == .music && state == "centre-alert" {
                                NotchNoticeView(notice: .init(event: .volume, title: "Volume", detail: "50%",
                                    symbol: "speaker.wave.2.fill", level: 0.5), geometry: geometry, size: item.size)
                            } else if item.size.height > 100 {
                                VStack(alignment: .leading, spacing: 18) {
                                    Text(item.activity == .agents ? "AI agents" : "Now playing").font(.headline)
                                    Text(item.activity == .agents ? "Claude    Codex        12:34" : "A song title    •    Album")
                                    Text("This tab expands and closes independently.").font(.caption)
                                }
                                .padding(24).padding(.top, item.activity == .music && physical ? 32 : 8)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            } else if item.activity == .music && physical {
                                NotchMusicStrip(service: .shared, displayGeometry: musicGeometry)
                            } else if item.activity == .agents {
                                if physical {
                                    NotchAttachedActivityContent(geometry: satellite) {
                                        HStack(spacing: 5) {
                                            ForEach([AgentProvider.claude, .codex]) { provider in
                                                NotchAgentGlyph(provider: provider, size: NotchAttachedActivityLayout.agentMarkSize)
                                                    .foregroundStyle(provider.tint)
                                            }
                                        }
                                    } signal: {
                                        Text("12:34").font(Font(NotchAttachedActivityLayout.readoutFont as CTFont))
                                            .foregroundStyle(.white.opacity(0.9))
                                    }
                                } else {
                                    NotchPillAgentCompactContent(providers: [.claude, .codex], reading: "12:34", geometry: satellite)
                                }
                            } else if physical && item.activity != .music {
                                NotchAttachedActivityContent(geometry: satellite) {
                                    Image(systemName: item.activity.symbol)
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(item.activity == .timer ? Color.orange : .white)
                                } signal: {
                                    Text(item.activity == .timer ? "12:34" : "52%")
                                        .font(Font(NotchAttachedActivityLayout.readoutFont as CTFont))
                                        .foregroundStyle(.white.opacity(0.9))
                                }
                            } else {
                                HStack(spacing: 7) {
                                    if item.activity == .music {
                                        RoundedRectangle(cornerRadius: 4).fill(.pink.gradient).frame(width: 22, height: 22)
                                        Text("A song title").lineLimit(1)
                                        Spacer(minLength: 3)
                                        Text("▥")
                                    } else {
                                        Image(systemName: item.activity.symbol)
                                        Text(item.activity == .timer ? "12:34" : "52%")
                                    }
                                }.font(.system(size: 11, weight: .medium)).padding(.horizontal, 12)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                        }
                        .modifier(NotchActivityViewport(size: item.size, x: item.x, geometry: item.activity == .music ? geometry : satellite,
                                                       focused: item.activity == .music,
                                                       cameraLevel: physical && item.activity == .music && state == "centre-alert"))
                    }
                    if physical {
                        // The actual hardware obscures this region; reproducing
                        // it makes any foreground crossing the camera visible.
                        RoundedRectangle(cornerRadius: 10).fill(.black).frame(width: 210, height: 32)
                            .overlay(alignment: .top) { Circle().fill(.white.opacity(0.12)).frame(width: 5, height: 5).offset(y: 12) }
                    }
                }
                .frame(width: layout.size.width, height: layout.size.height, alignment: .top)
                .foregroundStyle(.white).environment(\.colorScheme, .dark)
                let view = deck.padding(20).background(Color(red: 0.2, green: 0.25, blue: 0.3))
                let host = NSHostingView(rootView: view)
                let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: layout.size.width + 40, height: layout.size.height + 40),
                    styleMask: .borderless, backing: .buffered, defer: false)
                window.contentView = host
                window.alphaValue = 0
                window.orderFrontRegardless()
                host.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.12))
                guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { exit(1) }
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try! bitmap.representation(using: .png, properties: [:])!.write(to:
                    directory.appendingPathComponent((physical ? "hardware-" : "simulated-") + state + ".png"))
                window.orderOut(nil)
            }
        }
        print("ATTACHED ACTIVITY SNAPSHOTS OK: \(directory.path)")
        exit(0)
    }

    private final class ActivityMotionModel: ObservableObject {
        @Published var opened = false
        var frames: [CGRect] = []
    }

    private struct ActivityMotionFixture: View {
        @ObservedObject var model: ActivityMotionModel
        let geometry: NotchGeometry
        let side: NotchPillSide?
        var body: some View {
            let size = CGSize(width: model.opened ? 340 : 90, height: model.opened ? 260 : geometry.stripHeight)
            let target: NotchCompactActivity = side == nil ? .music : .agents
            let layout = NotchActivityDeckPresentation(primary: .music,
                primarySize: side == nil ? size : CGSize(width: 240, height: geometry.stripHeight),
                left: side == .left ? [(.agents, size)] : [],
                right: side == .right ? [(.agents, size)] : side == nil ? [(.timer, CGSize(width: 70, height: geometry.stripHeight))] : [])
            ZStack(alignment: .top) {
                ForEach(layout.items) { item in
                    ZStack(alignment: .top) {
                        if item.activity == target && model.opened {
                            VStack(spacing: 12) {
                                Text("AI agents").font(.headline)
                                Text("Claude    Codex        12:34")
                                Text("Expanded activity content").font(.caption)
                            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            Text("◷ 12:34").frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .modifier(viewport(item: item, target: target))
                }
            }
            .animation(.spring(response: NotchActivityDeckPresentation.duration, dampingFraction: 0.9), value: layout)
            .frame(width: layout.size.width, height: layout.size.height, alignment: .top)
            .transaction { $0.animation = nil }
            .frame(width: 1000, height: 400, alignment: .top)
            .coordinateSpace(name: "activityMotionStage")
        }

        private func viewport(item: NotchActivityDeckPresentation.Item, target: NotchCompactActivity) -> NotchActivityViewport {
            var viewport = NotchActivityViewport(size: item.size, x: item.x,
                geometry: item.activity == .music ? geometry : NotchAttachedActivityLayout.satelliteGeometry(geometry),
                showsQuickAccess: model.opened)
            if item.activity == target { viewport.motionProbe = { model.frames.append($0) } }
            return viewport
        }
    }

    /// Measure the real shared SwiftUI viewport, including its closing frames;
    /// a native-host-only probe cannot catch a view identity replacement.
    private static func checkActivityViewportMotion() -> [String] {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return [] }
        var failures: [String] = []
        for silhouette: NotchSilhouette in [.capsule, .notch] {
          for side: NotchPillSide? in [nil, .left, .right] {
            let geometry = NotchGeometry(screen: CGRect(x: 0, y: 0, width: 1440, height: 900),
                safeAreaTop: 0, cameraWidth: 0, menuBarHeight: 32, silhouette: silhouette)
            let model = ActivityMotionModel()
            let content = ActivityMotionFixture(model: model, geometry: geometry, side: side)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            let native = NotchWindowHost(content: AnyView(content), geometry: geometry,
                size: CGSize(width: 1000, height: 400), background: surface, quickAccess: quickAccess)
            native.setSeparatesPills(true)
            let window = native.panel
            window.alphaValue = 0.01
            window.ignoresMouseEvents = true
            window.orderFrontRegardless()
            window.contentView?.layoutSubtreeIfNeeded()
            native.present(size: CGSize(width: 1000, height: 400), geometry: geometry, animated: false)
            func present(_ opened: Bool) {
                // Some normal-panel entry paths suppress SwiftUI animation.
                // Activity motion must still use the native motion clock.
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    model.opened = opened
                }
                native.present(size: CGSize(width: opened ? 1100 : 1000, height: opened ? 450 : 400),
                    geometry: geometry, animated: true, quickAccess: opened ? .initial : nil,
                    quickAccessFrame: opened ? CGRect(x: (side.map { ($0 == .left ? -1.0 : 1.0) * 296 } ?? 0) - 170,
                        y: 0, width: 340, height: 260) : nil, usesGlass: opened)
            }
            func advance(_ seconds: TimeInterval) {
                let end = Date().addingTimeInterval(seconds)
                repeat {
                    window.contentView?.layoutSubtreeIfNeeded()
                    window.display()
                    RunLoop.current.run(until: min(end, Date().addingTimeInterval(1.0 / 120)))
                } while Date() < end
            }
            advance(0.1)
            for opened in [true, false, true, false] {
                model.frames.removeAll()
                present(opened)
                advance(0.12)
                if let early = model.frames.last {
                    if opened {
                        let progress = (early.width - 90) / 250
                        if progress < 0.03 || progress > 0.85 {
                            failures.append("live activity motion stalled or rushed through its opening at 120 ms")
                        }
                    } else if abs(early.width - 340) > 0.75 || abs(early.height - 260) > 0.75 {
                        failures.append("live activity shrank before its side controls finished withdrawing")
                    }
                }
                advance(NotchActivityDeckPresentation.settlingDuration - 0.12 + 0.05
                    + (opened ? 0 : NotchQuickAccessLayout.withdrawalDuration))
                if opened {
                    let activityX = geometry.screen.midX + (side.map { ($0 == .left ? -1.0 : 1.0) * 296 } ?? 0)
                    if !native.quickAccessProbeInteractive || native.quickAccessProbeCenters.isEmpty
                        || native.quickAccessProbeCenters.contains(where: { abs($0.x - activityX) > 300 }) {
                        failures.append("expanded live activity lost its side buttons or placed them around the whole deck")
                    }
                    if side == nil {
                        let centres = native.quickAccessProbeCenters
                        if centres.count != 5 || !centres.contains(where: { $0.x < activityX - 170 })
                            || !centres.contains(where: { $0.x > activityX + 170 }) {
                            failures.append("a side activity hid configured shortcuts on the expanded island")
                        }
                        if let first = centres.first, (native.quickAccessProbeOpacity(at: first) ?? 0) < 0.5 {
                            failures.append("the activity envelope clipped a visible free-side shortcut")
                        }
                    }
                }
                let intermediate = model.frames.filter { $0.width > 91 && $0.width < 339 && $0.height > geometry.stripHeight + 1 && $0.height < 259 }
                let final = CGSize(width: opened ? 340 : 90, height: opened ? 260 : geometry.stripHeight)
                if intermediate.count < 3 || model.frames.last.map({ abs($0.width - final.width) < 0.5 && abs($0.height - final.height) < 0.5 }) != true {
                    failures.append("\(silhouette.rawValue) viewport \(opened ? "opening" : "closing") skipped intermediate layout frames (\(intermediate.count), last \(String(describing: model.frames.last)))")
                }
                if model.frames.contains(where: { frame in
                    switch side {
                    case .left: return abs(frame.maxX - (500 - 120 - NotchPillActivityLayout.spacing)) > 0.75
                    case .right: return abs(frame.minX - (500 + 120 + NotchPillActivityLayout.spacing)) > 0.75
                    case nil: return abs(frame.midX - 500) > 0.75
                    }
                }) {
                    failures.append("a \(String(describing: side)) activity left its own anchor during \(opened ? "opening" : "closing"): first \(String(describing: model.frames.first)), last \(String(describing: model.frames.last))")
                }
            }
            present(true)
            advance(0.08)
            present(false)
            advance(NotchActivityDeckPresentation.settlingDuration + 0.05)
            if model.frames.last.map({ abs($0.width - 90) < 0.5 && abs($0.height - geometry.stripHeight) < 0.5 }) != true {
                failures.append("a rapidly reversed viewport failed to settle at its compact size")
            }
            native.close()
          }
        }
        return failures
    }

    private static func checkPillVisibility(screen: NSScreen) -> [String] {
        var failures: [String] = []
        let geometry = NotchGeometry(screen: screen.frame, safeAreaTop: 0, cameraWidth: 0, silhouette: .capsule)
        let size = CGSize(width: 280, height: geometry.stripHeight)
        let host = NotchWindowHost(content: AnyView(Color.clear), geometry: geometry, size: size, background: surface)
        host.panel.alphaValue = 0
        host.panel.ignoresMouseEvents = true
        host.setSeparatesPills(true)
        host.present(size: size, geometry: geometry, animated: false)
        host.panel.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(0.04))
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        host.hide(animated: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.04))
        let departing = host.contentProbeOpacity
        if !reduced && (departing <= 0 || departing >= 1) {
            failures.append("independent pills disappeared without an intermediate opacity")
        }
        host.present(size: size, geometry: geometry, animated: true, revealFromHidden: true)
        host.panel.orderFrontRegardless()
        let reversing = host.contentProbeOpacity
        RunLoop.current.run(until: Date().addingTimeInterval(0.06))
        if !reduced && host.contentProbeOpacity <= reversing && host.contentProbeOpacity < 1 {
            failures.append("a rapid fullscreen reversal kept fading out instead of returning (\(departing), \(reversing), \(host.contentProbeOpacity))")
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        if !host.panel.isVisible || host.contentProbeOpacity != 1 || host.departsContent {
            failures.append("a fullscreen reversal left independent pills hidden")
        }
        host.hide(animated: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        if host.panel.isVisible { failures.append("independent pills failed to withdraw") }
        host.present(size: size, geometry: geometry, animated: true, revealFromHidden: true)
        host.panel.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(0.04))
        if !reduced && (host.contentProbeOpacity <= 0 || host.contentProbeOpacity >= 1) {
            failures.append("independent pills returned without an intermediate opacity")
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        let resizes = host.resizeCount
        let transitions = host.contentProbeTransitionCount
        for _ in 0..<1000 {
            host.present(size: size, geometry: geometry, animated: true, revealFromHidden: true)
        }
        if host.resizeCount != resizes || host.contentProbeTransitionCount != transitions || host.contentProbeOpacity != 1 {
            failures.append("unchanged split-pill refreshes restarted presentation work (resizes \(resizes)/\(host.resizeCount), transitions \(transitions)/\(host.contentProbeTransitionCount))")
        }
        // A notice leaving a split deck swaps its content after the fade;
        // completing that handoff must restore both model opacity and travel.
        host.present(size: size, geometry: geometry, animated: true, transitionContent: .depart)
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        host.finishDeparture()
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        if host.contentProbeOpacity != 1 || abs(host.contentProbeTranslationY) > 0.5 || host.departsContent {
            failures.append("finishing a split-deck departure left a hidden or displaced activity")
        }
        // Interrupt a partial departure with different content, then switch
        // to a central panel before the deck's travel has finished.
        host.present(size: size, geometry: geometry, animated: true, transitionContent: .depart)
        RunLoop.current.run(until: Date().addingTimeInterval(0.04))
        host.present(size: size, geometry: geometry, animated: true, transitionContent: .replace)
        RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        host.setSeparatesPills(false)
        host.present(size: geometry.expanded, geometry: geometry, animated: true, transitionContent: .replace)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        if host.contentProbeOpacity != 1 || abs(host.contentProbeTranslationY) > 0.5 {
            failures.append("deck-to-panel interruption retained a departure transform")
        }
        host.close()
        return failures
    }

    private static func runCallReaderAndExit() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        guard AXIsProcessTrusted() else {
            print("CALL READER SKIPPED: Accessibility permission required")
            exit(0)
        }
        let end = NSButton(title: "End call", target: nil, action: nil)
        end.setAccessibilityLabel("End call")
        let mute = NSButton(title: "Mute microphone", target: nil, action: nil)
        mute.setAccessibilityLabel("Mute microphone")
        let host = NSStackView(views: [end, mute])
        host.orientation = .vertical
        let offscreen = (NSScreen.screens.map { $0.frame.minX }.min() ?? 0) - 400
        let window = NSWindow(contentRect: CGRect(x: offscreen, y: 100, width: 300, height: 160),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Call detector fixture"
        window.contentView = host
        window.alphaValue = 1
        window.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        var finished = false
        var valid = false
        NotchCallService.shared.readApplicationForProbe(.current) { value in
            valid = value?.phase == .active && value?.canEnd == true && value?.canMute == true
            finished = true
        }
        let deadline = Date().addingTimeInterval(3)
        while !finished && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        window.orderOut(nil)
        print(valid ? "CALL READER OK: verified native AX call controls" : "CALL READER FAILED: native fixture controls were not detected")
        exit(valid ? 0 : 1)
    }

    static func runAndExit() -> Never {
        if CommandLine.arguments.contains("--call-reader") { runCallReaderAndExit() }
        if CommandLine.arguments.contains("--split-pills") { runSplitPillsAndExit() }
        if CommandLine.arguments.contains("--attached-activities") { runAttachedActivitiesAndExit() }
        if CommandLine.arguments.contains("--camera-transitions") { runCameraTransitionsAndExit() }
        if CommandLine.arguments.contains("--media-layout") { NotchMediaPresentationProbe.runAndExit() }
        if CommandLine.arguments.contains("--mission-control") { runMissionControlAndExit() }
        if let index = CommandLine.arguments.firstIndex(of: "--preview-level"),
           CommandLine.arguments.indices.contains(index + 1) {
            let brightness = CommandLine.arguments[index + 1] == "brightness"
            previewNoticeAndExit(title: brightness ? "Brightness" : "Volume", levelEvent: brightness ? .brightness : .volume)
        }
        if let index = CommandLine.arguments.firstIndex(of: "--preview-notice"),
           CommandLine.arguments.indices.contains(index + 1) {
            previewNoticeAndExit(title: CommandLine.arguments[index + 1])
        }
        if CommandLine.arguments.contains("--profile-only") { runProfileAndExit() }
        if CommandLine.arguments.contains("--quick-access-clicks") { runQuickAccessClicksAndExit() }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        guard let screen = NSScreen.main else { print("NOTCH PROBE FAILED: no display"); exit(1) }
        if CommandLine.arguments.contains("--connected-displays") {
            app.finishLaunching()
            let failures = NotchService.checkConnectedDisplayNotices()
            print(failures.isEmpty ? "CONNECTED DISPLAY NOTICES OK" : "CONNECTED DISPLAY NOTICES FAILED\n" + failures.joined(separator: "\n"))
            exit(failures.isEmpty ? 0 : 1)
        }
        if CommandLine.arguments.contains("--viewport-motion") {
            app.finishLaunching()
            let failures = checkActivityViewportMotion()
            print(failures.isEmpty ? "ACTIVITY VIEWPORT MOTION OK" : "ACTIVITY VIEWPORT MOTION FAILED\n" + failures.joined(separator: "\n"))
            exit(failures.isEmpty ? 0 : 1)
        }
        if CommandLine.arguments.contains("--pill-lifecycle") {
            let failures = checkPillCollapse(screen: screen) + checkPillVisibility(screen: screen)
                + checkIndependentPillResize(screen: screen) + checkActivityViewportMotion()
            print(failures.isEmpty ? "PILL LIFECYCLE OK" : "PILL LIFECYCLE FAILED\n" + failures.joined(separator: "\n"))
            exit(failures.isEmpty ? 0 : 1)
        }
        // `--capsule` runs every check on this display as one without a
        // camera, where the island floats in the menu bar; `--capsule-fit`
        // with a capsule fitted wider, taller and lower.
        let fitted = CommandLine.arguments.contains("--capsule-fit")
        let capsule = fitted || CommandLine.arguments.contains("--capsule")
        let geometry = capsule
            ? NotchGeometry(screen: screen.frame, safeAreaTop: 0, cameraWidth: 0, silhouette: .capsule,
                            capsuleFit: fitted ? NotchCapsuleFit(width: 20, height: 6, drop: 8) : .zero)
            : NotchGeometry(screen: screen.frame, safeAreaTop: screen.safeAreaInsets.top,
                            cameraWidth: screen.safeAreaInsets.top > 0 ? 210 : 0)
        let host = NotchWindowHost(content: AnyView(Color.clear), geometry: geometry, size: geometry.collapsed, background: surface)
        host.panel.alphaValue = 0
        host.panel.ignoresMouseEvents = true
        host.panel.orderFrontRegardless()
        var failures = checkHiddenReveal(screen: screen)
        if capsule {
            failures += checkPillCollapse(screen: screen)
            failures += checkPillVisibility(screen: screen)
            failures += checkIndependentPillResize(screen: screen)
        }
        host.setOutline(enabled: true, color: .systemOrange)
        if host.outlineProbeOpacity != 1 || host.outlineProbeWidth != 2 {
            failures.append("the optional outline is not visible around the compact island")
        }
        if capsule ? !host.outlineProbeAllRound : !host.outlineProbeTopOpen {
            failures.append(capsule ? "the capsule's outline left a side undrawn"
                            : "the outline draws a line along the top of the screen")
        }
        host.setOutline(enabled: false, color: .white)
        if host.outlineProbeOpacity != 0 || host.outlineProbeWidth != 0.5 {
            failures.append("turning off the outline did not restore the compact island")
        }
        if host.panel.collectionBehavior.intersection([.managed, .transient, .stationary]) != .stationary
            || !host.panel.collectionBehavior.contains(.canJoinAllSpaces) {
            failures.append("the island must stay stationary when revealing the desktop, without a conflicting window motion policy")
        }
        if host.overlayProbeHolds == false {
            failures.append("the island is not held in a Space of its own, so a desktop swipe would slide it away")
        }
        if host.panel.level.rawValue <= NSWindow.Level.statusBar.rawValue
            || host.panel.level.rawValue >= NSWindow.Level.popUpMenu.rawValue {
            failures.append("top-edge activation must outrank status items while leaving native menus above the island")
        }
        if let path = host.silhouetteProbePath {
            if capsule {
                // Painted between its margins only, and still the island's above them.
                let box = path.boundingBoxOfPath
                if !path.contains(CGPoint(x: box.midX, y: box.midY)) || path.contains(CGPoint(x: box.midX, y: 0.5))
                    || box.minY < 0.5 || !host.contains(host.panel.convertPoint(toScreen: CGPoint(x: host.panel.frame.width / 2,
                                                                                                  y: host.panel.frame.height - 0.5))) {
                    failures.append("the capsule is not drawn inside the menu bar, or its top margin lost the island's clicks")
                }
            } else if !path.contains(CGPoint(x: 12, y: 1))
                || path.contains(CGPoint(x: 12, y: geometry.collapsed.height - 1)) {
                failures.append("physical silhouette is inverted")
            }
        }
        var nativeResizes = 0
        let resizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification,
                                                                     object: host.panel, queue: nil) { _ in
            nativeResizes += 1
        }
        defer { NotificationCenter.default.removeObserver(resizeObserver) }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        func matchesNativeFrame(_ actual: CGRect, _ expected: CGRect) -> Bool {
            // AppKit rounds window bounds even when the display's camera safe
            // area is fractional (for example, 37.5 pt). Keep subpoint tolerance.
            abs(actual.minX - expected.minX) <= 0.5 && abs(actual.minY - expected.minY) <= 0.5
                && abs(actual.width - expected.width) <= 0.5 && abs(actual.height - expected.height) <= 0.5
        }
        var samples = 0
        var maxAnchorError: CGFloat = 0
        var maxContentError: CGFloat = 0
        var canvasChangedSize = false
        var contentStage: CGSize?
        var stageChanged = false
        var noticeHeightLimit: CGFloat?
        var lostStationaryHover = false
        var hoverHosts = [host]
        // The openness of the last glass frame on the way to a black strip.
        var tracksClosingGlass = false
        var closingGlassOpenness: Double?
        // A fitted capsule hangs its distance below the top.
        let top = screen.frame.maxY - geometry.floatingDrop
        let stationaryPointer = CGPoint(x: screen.frame.midX - geometry.cameraWidth / 4, y: top)
        func sample() {
            samples += 1
            if tracksClosingGlass, host.backdropProbeUsesGlass {
                closingGlassOpenness = host.backdropProbeOpenness
            }
            if host.contentCanvasSize != host.panel.frame.size { canvasChangedSize = true }
            let stage = host.contentStageSize
            if let first = contentStage, first != stage { stageChanged = true }
            contentStage = stage
            if stage.width < host.panel.frame.width || stage.height < host.panel.frame.height { stageChanged = true }
            maxAnchorError = max(maxAnchorError, abs(host.panel.frame.maxY - top))
            maxContentError = max(maxContentError, abs(host.contentTopOnScreen - host.panel.frame.maxY))
            if abs(host.visibleFrame.maxY - host.panel.frame.maxY) > 0.5 {
                failures.append("visible silhouette detached from window top")
            }
            if !host.panel.frame.insetBy(dx: -0.5, dy: -0.5).contains(host.visibleFrame) {
                failures.append("visible silhouette exceeded its backing area")
            }
            if let noticeHeightLimit, host.visibleFrame.height > noticeHeightLimit + 0.5 {
                failures.append("horizontal feedback grew below the menu bar")
            }
            if !lostStationaryHover, hoverHosts.contains(where: { $0.panel.isVisible && !$0.containsHover(stationaryPointer) }) {
                lostStationaryHover = true
                failures.append("animation reported a stationary pointer at the screen top as outside the island")
            }
        }
        func advance(_ seconds: TimeInterval) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                RunLoop.current.run(until: min(end, Date().addingTimeInterval(0.008)))
                sample()
            }
        }
        let restingContour = host.backdropProbeContour
        host.present(size: geometry.expanded, geometry: geometry, animated: true, transitionContent: .reveal, usesGlass: true)
        // SwiftUI draws the new contour a frame later; a window grown to
        // open must not move what it already drew.
        if !reduceMotion, host.backdropProbeContour != restingContour {
            failures.append("growing the reserved area moved the drawn backdrop")
        }
        if !reduceMotion, !host.contentProbeAnimating {
            failures.append("opening content has no reveal transition")
        }
        if !reduceMotion, geometry.floats,
           host.contentProbeGrowing || host.contentProbeBlurred || host.contentProbeOpacity < 0.7 {
            failures.append("floating content retained the delayed blur/scale reveal")
        }
        if !reduceMotion, !geometry.floats, !host.contentProbeGrowing || !host.contentProbeBlurred {
            failures.append("opening content arrived without growing into focus")
        }
        if !reduceMotion, host.backdropProbeOpenness > 0.01 {
            failures.append("glass opened at full strength over the black strip it grows out of")
        }
        advance(0.09)
        let intermediate = host.visibleFrame
        if !reduceMotion && host.backdropProbeTicks == 0 {
            failures.append("backdrop display link did not advance during opening")
        }
        checkBackdrop(host, failures: &failures)
        if intermediate.height <= geometry.collapsed.height || intermediate.height >= geometry.expanded.height {
            if !reduceMotion { failures.append("opening has no intermediate frames") }
        }
        if !reduceMotion, host.contentProbeGrowthDrift > 0.5 {
            failures.append("growing content left the island's top centre: \(host.contentProbeGrowthDrift)")
        }
        if !reduceMotion {
            let reserved = NotchMotion.reservation(NotchMotion.envelope(from: geometry.collapsed, to: geometry.expanded),
                                                   centring: geometry.expanded)
            if !matchesNativeFrame(host.panel.frame, geometry.frame(for: reserved)) { failures.append("opening did not reserve its backing area") }
            let outside = CGPoint(x: host.panel.frame.minX + 12, y: host.panel.frame.minY + 4)
            if host.contains(outside) { failures.append("transparent transition area accepted an interaction") }
            if let canvas = host.panel.contentView {
                let point = host.panel.convertPoint(fromScreen: outside)
                if canvas.hitTest(point) != nil { failures.append("native hit testing escaped the animated silhouette") }
                let inside = CGPoint(x: intermediate.midX, y: intermediate.midY)
                if !host.contains(inside) || canvas.hitTest(host.panel.convertPoint(fromScreen: inside)) == nil {
                    failures.append("visible transition content could not receive an interaction")
                }
            }
        }
        var updatedGeometry = geometry
        updatedGeometry.compactSideRoom = 140
        let beforeMeasurement = host.resizeCount
        host.present(size: geometry.expanded, geometry: updatedGeometry, animated: true, usesGlass: true)
        if host.resizeCount != beforeMeasurement { failures.append("menu measurement restarted an unchanged presentation") }
        advance(0.52)
        if nativeResizes > 2 { failures.append("opening resized its native window every frame: \(nativeResizes)") }
        let openingResizes = nativeResizes
        if !reduceMotion, host.backdropProbeOpenness < 0.99 {
            failures.append("settled glass stayed partly closed")
        }
        if host.contentProbeBlurred || host.contentProbeGrowing {
            failures.append("arrived content kept its blur or growth")
        }
        tracksClosingGlass = true
        host.present(size: geometry.notice, geometry: geometry, animated: true, transitionContent: .dismiss)
        var completedActions = 0
        host.whenSettled { completedActions += 1 }
        if !reduceMotion, completedActions != 0 { failures.append("screen action ran before the closing transition finished") }
        let beforeBurst = host.resizeCount
        for _ in 0..<1000 { host.present(size: geometry.notice, geometry: geometry, animated: true) }
        if host.resizeCount != beforeBurst { failures.append("value burst restarted the resize") }
        advance(0.08)
        checkBackdrop(host, failures: &failures)
        if !reduceMotion, host.contentProbeOpacity > 0.01 {
            failures.append("closing left content visible under the moving clip")
        }
        if host.contentProbeAlpha != 1 {
            failures.append("closing disabled the hosting view's interaction frame")
        }
        advance(0.52)
        tracksClosingGlass = false
        if !reduceMotion, (closingGlassOpenness ?? 1) > 0.15 {
            failures.append("glass reached the black strip still open: \(closingGlassOpenness ?? 1)")
        }
        if !matchesNativeFrame(host.panel.frame, geometry.frame(for: geometry.notice)) { failures.append("notice did not settle") }
        if host.backdropProbeUsesGlass || host.backdropProbeScheduled {
            failures.append("compact notice retained glass or its frame scheduler after settling")
        }
        if host.contentProbeOpacity != 1 {
            failures.append("settled content remained hidden")
        }
        if host.contentProbeBlurred || host.contentProbeGrowing {
            failures.append("content settled after closing kept its blur or growth")
        }
        if completedActions != 1 { failures.append("transition completion did not run exactly once") }
        // A leaving notice stays drawn while the shape closes around it, and
        // is gone before the resting content returns.
        host.present(size: geometry.collapsed, geometry: geometry, animated: true, transitionContent: .depart)
        if !reduceMotion, !host.departsContent { failures.append("departing notice has no departure transition") }
        advance(0.04)
        if !reduceMotion, host.contentProbeOpacity < 0.3 {
            failures.append("departing notice vanished before the shape closed around it")
        }
        advance(NotchMotion.departureHidden - 0.04)
        if !reduceMotion, host.contentProbeOpacity > 0.01 {
            failures.append("departing notice was still visible when the view swapped it out")
        }
        advance(0.3)
        if !reduceMotion, host.contentProbeOpacity > 0.01 {
            failures.append("departing notice returned before the view swapped it out")
        }
        host.finishDeparture()
        advance(0.52)
        if host.contentProbeOpacity != 1 { failures.append("content stayed hidden after a notice departed") }
        host.present(size: geometry.notice, geometry: geometry, animated: false)
        // A compact download can exceed 64pt. Its material is a presentation
        // decision, independent of that height and of the animation envelope.
        let crowded = NotchGeometry(screen: screen.frame, safeAreaTop: 38, cameraWidth: 210,
                                    compactSideRoom: 0)
        let downloadHost = NotchWindowHost(content: AnyView(Color.clear), geometry: crowded,
                                          size: crowded.compactActivitySize, background: surface)
        downloadHost.panel.alphaValue = 0
        downloadHost.panel.ignoresMouseEvents = true
        downloadHost.panel.orderFrontRegardless()
        downloadHost.present(size: crowded.compactActivitySize, geometry: crowded, animated: false)
        if crowded.compactActivitySize.height <= 64 || downloadHost.backdropProbeUsesGlass {
            failures.append("tall compact download incorrectly selected glass")
        }
        downloadHost.present(size: crowded.expanded, geometry: crowded, animated: false, usesGlass: true)
        downloadHost.present(size: crowded.compactActivitySize, geometry: crowded, animated: true)
        advance(0.08)
        checkBackdrop(downloadHost, failures: &failures)
        if !reduceMotion && !downloadHost.backdropProbeUsesGlass {
            failures.append("closing dropped the previous glass before settling")
        }
        // Preferences sync without animation, and can do so while the island closes.
        downloadHost.present(size: crowded.compactActivitySize, geometry: crowded, animated: false)
        if !reduceMotion && !downloadHost.backdropProbeUsesGlass {
            failures.append("an unanimated refresh dropped the closing glass before settling")
        }
        advance(0.6)
        if downloadHost.backdropProbeUsesGlass || downloadHost.backdropProbeScheduled {
            failures.append("tall compact download retained the expanded material or scheduler")
        }
        downloadHost.present(size: crowded.expanded, geometry: crowded, animated: true, usesGlass: true)
        advance(0.6)
        if downloadHost.backdropProbeScheduled || !downloadHost.backdropProbeFollowsSilhouette {
            failures.append("settled expanded backdrop kept an intermediate contour or scheduler")
        }
        downloadHost.panel.orderOut(nil)
        let beforeContentTransition = nativeResizes
        host.present(size: geometry.notice, geometry: geometry, animated: true, transitionContent: .replace)
        if !reduceMotion, !host.contentProbeReplacing {
            failures.append("same-size content changes have no transition")
        }
        if nativeResizes != beforeContentTransition { failures.append("content transition resized the window") }
        for _ in 0..<6 {
            host.present(size: geometry.expanded, geometry: geometry, animated: true, usesGlass: true)
            advance(0.04)
            let beforeReverse = host.visibleFrame
            host.present(size: geometry.collapsed, geometry: geometry, animated: true)
            // The window is drawn with its new frame inside the call, and the
            // island keeps moving meanwhile, so the reversal is judged by
            // where its motion starts.
            if !reduceMotion, abs(beforeReverse.height - (host.motionProbeStart?.height ?? .infinity)) > 0.5 {
                failures.append("reversing the animation jumped to an endpoint")
            }
            advance(0.04)
        }
        advance(0.60)
        if !matchesNativeFrame(host.panel.frame, geometry.frame(for: geometry.collapsed)) { failures.append("interrupted motion did not settle") }
        noticeHeightLimit = geometry.notice.height
        for wing in [CGFloat(112), 190, 240] {
            let size = geometry.noticeSize(wingWidth: wing)
            host.present(size: size, geometry: geometry, animated: true, transitionContent: .reveal)
            advance(0.09)
            if !reduceMotion, host.visibleFrame.width <= geometry.collapsed.width || host.visibleFrame.width >= size.width {
                failures.append("horizontal reveal has no intermediate width")
            }
            let beforeUpdates = host.resizeCount
            for _ in 0..<1000 { host.present(size: size, geometry: geometry, animated: true) }
            if host.resizeCount != beforeUpdates { failures.append("horizontal value updates restarted the resize") }
            advance(0.55)
            if !matchesNativeFrame(host.panel.frame, geometry.frame(for: size)) { failures.append("horizontal feedback did not settle") }
            host.present(size: geometry.collapsed, geometry: geometry, animated: true, transitionContent: .dismiss)
            advance(0.55)
        }
        noticeHeightLimit = nil
        if maxAnchorError > 0.5 { failures.append("window detached from top: \(maxAnchorError)") }
        if canvasChangedSize { failures.append("content canvas escaped its stable native backing area") }
        // SwiftUI redraws a resized hosting view a frame late; the island's
        // content must never be resized with the window around it.
        if stageChanged { failures.append("the content stage changed with the window or did not cover it") }
        if maxContentError > 0.5 { failures.append("content detached from window top: \(maxContentError)") }
        let pasteboard = NSPasteboard.withUniqueName()
        let fixture = URL(fileURLWithPath: "/tmp/notch-presentation-probe.txt")
        pasteboard.writeObjects([fixture as NSURL])
        if host.beginProbeDrop(pasteboard) != [] { failures.append("disabled file target accepted a drop") }
        var entered = 0
        var accepted = 0
        host.setFileDropActions(NotchFileDropActions(
            canAccept: { $0.availableType(from: [.fileURL]) != nil },
            enter: { _ in entered += 1; host.present(size: geometry.expanded, geometry: geometry, animated: true, usesGlass: true) },
            accept: { board in
                guard board.string(forType: .fileURL) == fixture.absoluteString else { return false }
                accepted += 1
                return true
            }, exit: {}))
        if host.beginProbeDrop(pasteboard, localSource: true) != [] { failures.append("file target stole an internal reorder") }
        if host.beginProbeDrop(pasteboard) != .copy { failures.append("file URL was refused") }
        advance(0.07)
        if !host.finishProbeDrop(pasteboard) || accepted != 1 || entered != 1 {
            failures.append("drop was lost while the native window expanded")
        }
        if host.finishProbeDrop(pasteboard) { failures.append("one drag was accepted twice") }
        host.setFileDropActions(nil)
        if host.beginProbeDrop(pasteboard) != [] { failures.append("disabled target retained its drop handler") }
        pasteboard.releaseGlobally()
        host.present(size: geometry.peek, geometry: geometry, animated: false, usesGlass: true)
        if !matchesNativeFrame(host.panel.frame, geometry.frame(for: geometry.peek))
            || host.panel.contentView?.layer?.mask?.animation(forKey: "notch.resize") != nil {
            failures.append("immediate presentation retained an animation")
        }
        host.present(size: geometry.expanded, geometry: geometry, animated: true, usesGlass: true)
        advance(0.04)
        host.panel.contentView?.layer?.mask?.removeAnimation(forKey: "notch.resize")
        advance(0.04)
        if !matchesNativeFrame(host.panel.frame, geometry.frame(for: geometry.expanded)) {
            failures.append("an externally cancelled animation retained its reserved frame")
        }
        var activationCount = 0
        for size in [geometry.collapsed, geometry.expanded, geometry.collapsed] {
            let hasHeader = size == geometry.expanded
            host.present(size: size, geometry: geometry, animated: false)
            host.setActivationArea(geometry.activationArea(in: size, hasHeader: hasHeader, compactActivity: false),
                                   title: "Toggle", willPress: {}, activate: { activationCount += 1 })
            advance(0.02)
            for inset: CGFloat in [0, 0.5, 1] {
                let point = CGPoint(x: host.panel.frame.width / 2, y: host.panel.frame.height - inset)
                guard let button = host.panel.contentView?.hitTest(point) as? NSButton else {
                    failures.append("top activation failed at inset \(inset), size \(size), silhouette \(host.contains(host.panel.convertPoint(toScreen: point)))")
                    continue
                }
                if !button.acceptsFirstMouse(for: nil) { failures.append("the native activation target requires an initial focus click") }
                button.performClick(nil)
                if hasHeader {
                    let controls = CGPoint(x: point.x, y: host.panel.frame.height - geometry.safeContentTop - 10)
                    if host.panel.contentView?.hitTest(controls) === button { failures.append("top activation covered the content controls") }
                }
            }
            if host.panel.contentView?.trackingAreas.count != 1 { failures.append("main hover tracking duplicated during resizing") }
        }
        if activationCount != 9 { failures.append("native activation did not run once per click across opening and closing") }
        host.setActivationArea(.zero, title: "", willPress: {}, activate: {})
        host.present(size: geometry.expanded, geometry: geometry, animated: true, usesGlass: true)
        host.whenSettled { completedActions += 1 }
        // The desktop applies frames at once; only Mission Control warrants
        // ordering the island out around a frame change.
        if host.concealedFrameChanges != 0 { failures.append("the desktop concealed the island for \(host.concealedFrameChanges) frame changes") }
        host.close()
        advance(0.02)
        if completedActions != 2 || host.panel.isVisible { failures.append("closing the host lost a pending action or reopened the window") }
        let dropBounds = CGRect(x: 0, y: 0, width: 200, height: 160)
        for phase: CGFloat in [0.25, 0.5, 0.72, 0.9, 1] {
            for side in NotchQuickAccessSide.allCases {
                let path = NotchQuickAccessDrop(progress: phase, index: 0, edge: 86, top: 55, side: side).path(in: dropBounds)
                let center = NotchQuickAccessLayout.center(index: 0, progress: phase, edge: 86, top: 55, side: side)
                let insideConnection = side == .bottom ? CGPoint(x: center.x, y: center.y - 10)
                    : CGPoint(x: center.x + (side == .left ? 10 : -10), y: center.y)
                if !path.contains(center) || !path.contains(insideConnection) {
                    failures.append("the liquid connection cut a hole into its drop")
                }
            }
        }
        if !NotchQuickAccessDrop(progress: 0, index: 0, edge: 86, top: 55, side: .left).path(in: dropBounds).isEmpty {
            failures.append("a withdrawn drop left a painted fragment")
        }
        let bubbles = NotchWindowHost(content: AnyView(Color.clear), geometry: geometry, size: geometry.collapsed, background: surface,
                                      quickAccess: quickAccess)
        bubbles.panel.alphaValue = 0
        bubbles.panel.ignoresMouseEvents = true
        bubbles.panel.orderFrontRegardless()
        hoverHosts.append(bubbles)
        for side in NotchQuickAccessSide.allCases {
            let configuration = NotchQuickAccessConfiguration(side: side, actions: [.explore, .settings, .module(.timer)])
            bubbles.present(size: geometry.expanded, geometry: geometry, animated: false, quickAccess: configuration, usesGlass: true)
            advance(0.04)
            if bubbles.panel.frame.width != geometry.expanded.width + NotchQuickAccessLayout.gutter * 2
                || bubbles.contentCanvasSize.width != geometry.expanded.width
                || !screen.frame.contains(bubbles.panel.frame) {
                failures.append("floating controls changed the notch content width or escaped the display")
            }
            if abs(bubbles.contentTopOnScreen - bubbles.panel.frame.maxY) > 0.5 {
                failures.append("floating controls displaced the content below the top anchor")
            }
            if !bubbles.quickAccessProbeInteractive || bubbles.quickAccessProbeCenters.count != 3 {
                failures.append("settled floating controls did not become accessible")
            }
            if bubbles.quickAccessProbeTrackingAreas != 1 {
                failures.append("floating controls did not create exactly one hover corridor")
            }
            // Glass shades the circles like the island at the same height, and
            // like its lip below it. Sampled under the glyph.
            for point in bubbles.quickAccessProbeCenters {
                let sample = CGPoint(x: point.x, y: point.y - 15)
                let depth = min(1, (bubbles.panel.frame.maxY - sample.y) / geometry.expanded.height)
                let expected = quickAccessGlass ? 1 - 0.45 * pow(depth, 2.5) : 1
                let opacity = bubbles.quickAccessProbeOpacity(at: sample) ?? 0
                if abs(opacity - expected) > 0.04 {
                    failures.append("a floating control on the \(side) side drew opacity \(opacity), expected \(expected)")
                }
            }
            if quickAccessGlass && !reduceMotion {
                // A drop still inside the translucent island must not show through it.
                bubbles.present(size: geometry.expanded, geometry: geometry, animated: false, usesGlass: true)
                bubbles.present(size: geometry.expanded, geometry: geometry, animated: true, quickAccess: configuration, usesGlass: true)
                let inside = bubbles.quickAccessProbeCenters.map { point in
                    side == .bottom ? CGPoint(x: point.x, y: point.y + 38)
                        : CGPoint(x: point.x + (side == .left ? 38 : -38), y: point.y)
                }
                var covered = 0
                let deadline = Date().addingTimeInterval(1)
                while Date() < deadline {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.008))
                    covered += inside.filter { (bubbles.quickAccessProbeOpacity(at: $0) ?? 0) > 0.01 }.count
                }
                if covered > 0 { failures.append("an emerging drop showed through the glass island on the \(side) side") }
            }
            for point in bubbles.quickAccessProbeCenters {
                let local = bubbles.panel.convertPoint(fromScreen: point)
                if !bubbles.contains(point) || bubbles.panel.contentView?.hitTest(local) == nil {
                    failures.append("a floating control could not receive a click")
                }
                // The whole circle takes the click, up to just inside its rim.
                for step in 0..<16 {
                    let angle = CGFloat(step) * .pi / 8
                    let radius = NotchQuickAccessLayout.diameter / 2 - 2
                    let rim = CGPoint(x: point.x + cos(angle) * radius, y: point.y + sin(angle) * radius)
                    if !bubbles.contains(rim) || bubbles.panel.contentView?.hitTest(bubbles.panel.convertPoint(fromScreen: rim)) == nil {
                        failures.append("a floating control on the \(side) side missed a click near its rim")
                        break
                    }
                }
                let gap = side == .bottom ? CGPoint(x: point.x, y: point.y + 28)
                    : CGPoint(x: point.x + (side == .left ? 28 : -28), y: point.y)
                if bubbles.contains(gap) || bubbles.panel.contentView?.hitTest(bubbles.panel.convertPoint(fromScreen: gap)) != nil {
                    failures.append("the transparent gap beside a floating control accepted a click")
                }
                let overshoot = side == .bottom ? CGPoint(x: point.x, y: point.y - 34)
                    : CGPoint(x: point.x + (side == .left ? -34 : 34), y: point.y)
                if !bubbles.containsHover(gap) || !bubbles.containsHover(overshoot) || bubbles.contains(overshoot) {
                    failures.append("hover did not forgive travel around floating controls independently of clicks")
                }
            }
            bubbles.present(size: geometry.collapsed, geometry: geometry, animated: true)
            if bubbles.quickAccessProbeInteractive { failures.append("departing floating controls still accepted input") }
            if bubbles.quickAccessProbeTrackingAreas != 0 { failures.append("departing controls retained hover tracking") }
            advance(0.06)
            if !reduceMotion, abs(bubbles.visibleFrame.width - geometry.expanded.width) > 0.5
                || abs(bubbles.visibleFrame.height - geometry.expanded.height) > 0.5 {
                failures.append("the island withdrew before its floating controls could rejoin it")
            }
            advance(0.95)
            if !matchesNativeFrame(bubbles.panel.frame, geometry.frame(for: geometry.collapsed)) {
                failures.append("closing retained transparent space for the floating controls")
            }
            for _ in 0..<3 {
                bubbles.present(size: geometry.expanded, geometry: geometry, animated: true, quickAccess: configuration, usesGlass: true)
                advance(0.06)
                bubbles.present(size: geometry.collapsed, geometry: geometry, animated: true)
                advance(0.04)
            }
            bubbles.present(size: geometry.expanded, geometry: geometry, animated: true, quickAccess: configuration, usesGlass: true)
            advance(1.05)
            if !bubbles.quickAccessProbeInteractive || bubbles.quickAccessProbeTrackingAreas != 1
                || !bubbles.quickAccessProbeCenters.allSatisfy(bubbles.contains) {
                failures.append("reversing the floating animation lost its final hit targets")
            }
        }
        for layout: NotchSize in [.compact, .spacious] {
            let shortGeometry = NotchGeometry(screen: screen.frame, safeAreaTop: 32,
                                              cameraWidth: 210, layout: layout)
            let shortSize = shortGeometry.expandedSize(module: .system, systemCards: 3)
            for side: NotchQuickAccessSide in [.left, .right] {
                let access = NotchQuickAccessConfiguration(side: side, actions: [.explore, .settings, .pin])
                bubbles.present(size: shortSize, geometry: shortGeometry, animated: true, quickAccess: access)
                advance(0.8)
                if bubbles.visibleFrame.size != shortSize || bubbles.contentCanvasSize != shortSize {
                    failures.append("reserving space for side buttons enlarged a short page")
                }
                if !bubbles.quickAccessProbeInteractive || bubbles.quickAccessProbeCenters.count != 3 {
                    failures.append("a short page lost its side buttons")
                }
                for point in bubbles.quickAccessProbeCenters {
                    let radius = NotchQuickAccessLayout.diameter / 2
                    let circle = CGRect(x: point.x - radius, y: point.y - radius,
                                        width: radius * 2, height: radius * 2)
                    let lowerEdge = CGPoint(x: point.x, y: point.y - radius + 1)
                    let hoverEdge = CGPoint(x: point.x, y: point.y - radius - NotchQuickAccessLayout.hoverMargin + 1)
                    if !bubbles.panel.frame.contains(circle)
                        || !bubbles.contains(lowerEdge)
                        || bubbles.panel.contentView?.hitTest(bubbles.panel.convertPoint(fromScreen: lowerEdge)) == nil
                        || !bubbles.containsHover(hoverEdge) {
                        failures.append("a side button or its hover margin escaped a short page's backing window")
                    }
                }
                let resizes = bubbles.resizeCount
                bubbles.present(size: shortSize, geometry: shortGeometry, animated: false, quickAccess: access)
                if bubbles.resizeCount != resizes {
                    failures.append("unchanged side-button padding restarted a window resize")
                }
                bubbles.present(size: shortGeometry.collapsed, geometry: shortGeometry, animated: true)
                advance(0.95)
                if !matchesNativeFrame(bubbles.panel.frame, shortGeometry.frame(for: shortGeometry.collapsed))
                    || bubbles.quickAccessProbeInteractive || bubbles.quickAccessProbeTrackingAreas != 0 {
                    failures.append("closing a short page retained side-button space or hover tracking")
                }
            }
        }
        let mixed = NotchQuickAccessConfiguration(buttons: NotchQuickAccessSide.allCases.flatMap { side in
            [NotchQuickAction.explore, .settings, .pin].map { NotchQuickButton(action: $0, side: side) }
        })
        bubbles.present(size: geometry.expanded, geometry: geometry, animated: false, quickAccess: mixed, usesGlass: true)
        advance(0.04)
        if bubbles.quickAccessProbeCenters.count != 9 || bubbles.quickAccessProbeTrackingAreas != 3
            || !bubbles.quickAccessProbeCenters.allSatisfy(bubbles.contains)
            || !screen.frame.contains(bubbles.panel.frame) {
            failures.append("simultaneous left, right and bottom shortcuts lost geometry or hit targets")
        }
        bubbles.close()
        advance(0.05)
        if bubbles.panel.isVisible || bubbles.quickAccessProbeInteractive || bubbles.quickAccessProbeTrackingAreas != 0 {
            failures.append("closing left a floating control alive")
        }
        var timerTransitions = 0
        for barHeight: CGFloat in [32, 40, 64] {
            for downloads in [false, true] {
                var timerGeometry = NotchGeometry(screen: screen.frame, safeAreaTop: 32, cameraWidth: 179,
                                                  menuBarHeight: barHeight, compactSideRoom: 100)
                let initial = timerGeometry.compactTimerGeometry(showsDownloads: downloads)
                let timerHost = NotchWindowHost(content: AnyView(Color.clear), geometry: initial,
                                                size: initial.compactActivitySize, background: surface)
                timerHost.panel.alphaValue = 0
                timerHost.panel.ignoresMouseEvents = true
                timerHost.panel.orderFrontRegardless()
                for room: CGFloat? in [100, 27, nil, 80, 0, 72, 100] {
                    timerGeometry.compactSideRoom = room
                    let next = timerGeometry.compactTimerGeometry(showsDownloads: downloads)
                    timerHost.present(size: next.compactActivitySize, geometry: next, animated: true)
                    let deadline = Date().addingTimeInterval(0.07)
                    while Date() < deadline {
                        RunLoop.current.run(until: Date().addingTimeInterval(0.008))
                        if abs(timerHost.panel.frame.maxY - screen.frame.maxY) > 0.5
                            || abs(timerHost.panel.frame.height - next.stripHeight) > 0.5
                            || abs(timerHost.contentTopOnScreen - screen.frame.maxY) > 0.5 {
                            failures.append("compact timer moved below the camera during a menu-space transition")
                            break
                        }
                    }
                    timerTransitions += 1
                }
                timerHost.close()
            }
        }
        // Following the pointer moves the resting island to another display:
        // it lands at the top of that display at once and keeps its own Space.
        var displayMoves = 0
        if let other = NSScreen.screens.first(where: { $0.frame != screen.frame }) {
            let away = NotchGeometry(screen: other.frame, safeAreaTop: other.safeAreaInsets.top,
                                     cameraWidth: other.safeAreaInsets.top > 0 ? 210 : 0)
            let traveller = NotchWindowHost(content: AnyView(Color.clear), geometry: geometry,
                                            size: geometry.collapsed, background: surface)
            traveller.panel.alphaValue = 0
            traveller.panel.ignoresMouseEvents = true
            traveller.panel.orderFrontRegardless()
            for target in [away, geometry, away] {
                traveller.present(size: target.collapsed, geometry: target, animated: true)
                displayMoves += 1
                if !traveller.panel.isVisible || !target.screen.contains(traveller.panel.frame)
                    || !matchesNativeFrame(traveller.panel.frame, target.frame(for: target.collapsed)) {
                    failures.append("moving to another display left the island off that display's top")
                }
                if traveller.overlayProbeHolds == false {
                    failures.append("moving to another display took the island out of its own Space")
                }
            }
            traveller.close()
        }
        print("NOTCH PROBE \(failures.isEmpty ? "OK" : "FAILED") samples=\(samples) openingNativeResizes=\(openingResizes) repeatedUpdates=1000 fileDrops=\(accepted) topError=\(maxAnchorError) contentError=\(maxContentError) timerTransitions=\(timerTransitions) displayMoves=\(displayMoves)")
        failures.forEach { print($0) }
        exit(failures.isEmpty ? 0 : 1)
    }

    /// Checks native layout and animation only, without input or screen capture.
    private static func runProfileAndExit() -> Never {
        NSApplication.shared.setActivationPolicy(.prohibited)
        guard let screen = NSScreen.main else { print("NOTCH PROFILE PROBE FAILED: no display"); exit(1) }
        var failures = Set<String>()
        var samples = 0
        var transitions = 0
        for barHeight: CGFloat in [16, 22, 24, 32, 40, 64] {
            for (physical, silhouette): (Bool, NotchSilhouette) in [(false, .notch), (true, .notch), (false, .capsule)] {
                var geometry = NotchGeometry(screen: screen.frame, safeAreaTop: physical ? 32 : 0, cameraWidth: physical ? 180 : 0,
                                             menuBarHeight: barHeight, compactSideRoom: 64, silhouette: silhouette)
                geometry.quickAccessBottomInset = NotchQuickAccessLayout.gutter
                let host = NotchWindowHost(content: AnyView(Color.clear), geometry: geometry, size: geometry.collapsed, background: surface,
                                          quickAccess: { _, _ in AnyView(Color.clear) })
                host.panel.alphaValue = 0
                host.panel.ignoresMouseEvents = true
                host.panel.orderFrontRegardless()
                let music = geometry.compactMusicGeometry
                let timer = geometry.compactTimerGeometry(showsDownloads: true)
                let states: [(CGSize, Bool)] = [(geometry.collapsed, true), (music.compactActivitySize, true), (geometry.notice, true),
                    (geometry.expanded, false), (geometry.noticeSize(wingWidth: 190), true),
                    (timer.compactActivitySize, true), (geometry.peek, false), (geometry.restingSize(showsContent: false), true)]
                let shortcuts = NotchQuickAccessConfiguration(buttons: [
                    NotchQuickButton(action: .explore, side: .left),
                    NotchQuickButton(action: .settings, side: .right),
                    NotchQuickButton(action: .module(.timer), side: .bottom)])
                var previouslyCompact = true
                for animated in [false, true] {
                    for (size, compact) in states {
                        transitions += 1
                        let access = size == geometry.expanded ? shortcuts : nil
                        let from = host.targetSize
                        host.present(size: size, geometry: geometry, animated: animated, quickAccess: access)
                        var settled = false
                        host.whenSettled { settled = true }
                        let deadline = Date().addingTimeInterval(3)
                        repeat {
                            RunLoop.current.run(until: Date().addingTimeInterval(0.008))
                            samples += 1
                            let visible = host.visibleFrame
                            // A top-edge click goes by the shape the island is heading to: from the
                            // first frame it takes the edge it grows to and never the one it leaves.
                            if compact && previouslyCompact {
                                let to = geometry.frame(for: size), left = geometry.frame(for: from)
                                let top = screen.frame.maxY, margin = NotchLayout.shoulder + 2
                                if !host.containsDestination(CGPoint(x: to.midX, y: top))
                                    || (to.maxX > left.maxX + margin && !host.containsDestination(CGPoint(x: to.maxX - margin, y: top)))
                                    || (left.maxX > to.maxX + margin && host.containsDestination(CGPoint(x: left.maxX - 1, y: top))) {
                                    failures.insert("a top-edge click did not follow the shape the island is resizing to")
                                }
                            }
                            if !physical && compact && previouslyCompact && visible.height > barHeight + 0.5 {
                                failures.insert("a compact simulated transition grew below the menu bar")
                            }
                            if abs(visible.maxY - screen.frame.maxY) > 0.5 {
                                failures.insert("an opening, feedback or collapse frame detached from the screen edge")
                            }
                            if !screen.frame.insetBy(dx: -0.5, dy: -0.5).contains(host.panel.frame)
                                || !host.panel.frame.insetBy(dx: -0.5, dy: -0.5).contains(visible) {
                                failures.insert("an animated island or its shortcuts escaped the screen or backing window")
                            }
                            if abs(host.contentTopOnScreen - host.panel.frame.maxY) > 0.5
                                || !host.containsHover(CGPoint(x: screen.frame.midX, y: visible.maxY - 1)) {
                                failures.insert("resizing displaced content or lost a stationary pointer inside the notch")
                            }
                        } while !settled && Date() < deadline
                        let gutter = access == nil ? 0 : NotchQuickAccessLayout.gutter
                        let expected = geometry.frame(for: CGSize(width: size.width + gutter * 2,
                                                                   height: size.height + gutter))
                        let actual = host.panel.frame
                        if !settled || host.targetSize != size
                            || abs(actual.midX - expected.midX) > 0.5 || abs(actual.maxY - expected.maxY) > 0.5
                            || abs(actual.width - expected.width) > 1 || abs(actual.height - expected.height) > 1 {
                            failures.insert("a transition did not settle at its requested size and screen-edge position")
                        }
                        let resizes = host.resizeCount
                        for _ in 0..<10 {
                            host.present(size: size, geometry: geometry, animated: false, quickAccess: access)
                        }
                        if host.resizeCount != resizes {
                            failures.insert("pixel alignment caused unchanged presentations to resize repeatedly")
                        }
                        let visible = host.visibleFrame
                        if !physical && compact && visible.minY < screen.frame.maxY - barHeight - 0.5 {
                            failures.insert("a closed or compact simulated notch escaped the actual menu bar")
                        }
                        previouslyCompact = compact
                        if geometry.floats {
                            // Round or rounded ends between even margins, and
                            // the menu bar above the capsule still the island's.
                            let side = NotchLayout.shoulder(height: visible.height)
                            if !host.contains(CGPoint(x: visible.midX, y: visible.maxY - 0.25))
                                || !host.contains(CGPoint(x: visible.minX + side + 1, y: visible.midY))
                                || host.contains(CGPoint(x: visible.minX + side - 1, y: visible.midY)) {
                                failures.insert("a capsule lost its ends or the menu bar above it")
                            }
                            continue
                        }
                        let shoulder = min(NotchLayout.shoulder, visible.height * 0.28)
                        if !host.contains(CGPoint(x: visible.minX + shoulder, y: visible.maxY - 0.25))
                            || host.contains(CGPoint(x: visible.minX + shoulder, y: visible.minY + 0.25)) {
                            failures.insert("a physical or simulated notch lost its attached shoulders or rounded lower corners")
                        }
                    }
                }
                let position = host.panel.frame
                host.panel.setFrameOrigin(CGPoint(x: position.minX + 20, y: position.minY - 10))
                host.present(size: geometry.restingSize(showsContent: false), geometry: geometry, animated: false)
                if host.panel.frame != position {
                    failures.insert("an external window move was not restored to the notch's screen-edge position")
                }
                host.close()
                if host.panel.isVisible { failures.insert("closing left the test window visible") }
            }
        }
        print("NOTCH PROFILE PROBE \(failures.isEmpty ? "OK" : "FAILED") samples=\(samples) transitions=\(transitions) menuHeights=6")
        failures.sorted().forEach { print($0) }
        exit(failures.isEmpty ? 0 : 1)
    }
}
#endif
