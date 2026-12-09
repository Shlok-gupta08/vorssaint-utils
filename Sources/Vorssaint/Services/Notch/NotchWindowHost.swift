// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import SwiftUI
import QuartzCore

struct NotchFileDropActions {
    let canAccept: (NSPasteboard) -> Bool
    let enter: (NSPasteboard) -> Void
    let accept: (NSPasteboard) -> Bool
    let exit: () -> Void
    var update: ((CGPoint) -> Bool)? = nil
}

/// `depart` keeps the leaving content on screen while the shape closes
/// around it, fading out before the next content takes its place.
enum NotchContentTransition { case none, reveal, dismiss, depart, replace }

/// The window reserves the transition's bounds once. Core Animation moves
/// the silhouette independently of SwiftUI layout and the application run loop.
final class NotchWindowHost: NSObject, CAAnimationDelegate {
    let panel: NotchPanel
    private let canvas: NotchCanvas
    private let quickAccessContainer: NotchQuickAccessContainer?
    private var quickAccessConfiguration: NotchQuickAccessConfiguration?
    private var quickAccessNotchSize = CGSize.zero
    private var quickAccessActivityFrame: CGRect?
    private var quickAccessAnimate = false
    private var changesActivityMode = false
    private var currentGeometry: NotchGeometry
    private var appliedFrame = CGRect.zero
    private var animationGeneration = 0
    private var isAnimating = false
    private var hidesWhenSettled = false
    private var targetUsesGlass = false
    private var targetSeparatesPills = false
    private var mouseEventsBeforeHide: Bool?
    private var frameProbe: NotchFrameProbe?
    private var missionControlTimer: Timer?
    private var concealedForMissionControl = false
    private var missionControlAlpha: CGFloat = 1
    private var missionControlMouseEvents = false
    private var desktopReadings = 0
    private var lastMissionControlCheck: TimeInterval = -.infinity
    private var lastMissionControlProbe: TimeInterval = -.infinity
    private var overviewWasVisible = false
    private var restoringFromMissionControl = false
    var missionControlDidRestore: (() -> Void)?
    private let overlaySpace = NotchOverlaySpace()
    private var concealedForFrameChange = false
    private var restoresKeyAfterFrameChange = false
    private var settledActions: [() -> Void] = []
    private(set) var targetSize: CGSize
    /// Level feedback is revealed by the silhouette itself. Scaling its row
    /// independently makes it appear to emerge from behind the camera.
    var animatesContentArrival = true
    private(set) var resizeCount = 0
    private(set) var concealedFrameChanges = 0
    private(set) var missionControlFrameProbeCount = 0

    init(content: AnyView, geometry: NotchGeometry, size: CGSize,
         background: (NotchBackdropPresentation) -> AnyView = { _ in AnyView(Color.black) },
         quickAccess: ((NotchQuickAccessMotion, NotchBackdropPresentation) -> AnyView)? = nil) {
        let size = geometry.coveringPhysicalCamera(size)
        targetSize = size
        currentGeometry = geometry
        panel = NotchPanel(contentRect: geometry.frame(for: size),
                           styleMask: [.borderless, .nonactivatingPanel],
                           backing: .buffered, defer: false)
        let mainCanvas = NotchCanvas(content: content, background: background, size: size)
        canvas = mainCanvas
        quickAccessContainer = quickAccess.map { NotchQuickAccessContainer(canvas: mainCanvas, content: $0) }
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.level = NotchPanel.normalLevel
        // Stationary keeps the island in place when the desktop is revealed,
        // where files are dragged onto it; a transient overlay is swept away
        // with the windows. The two behaviors are mutually exclusive, and the
        // stationary one also slides with the desktop between Spaces; the
        // island's own Space, joined before it first shows, holds it in place.
        panel.collectionBehavior = NotchPanel.overlayCollectionBehavior
        panel.contentView = quickAccessContainer ?? canvas
        panel.setFrame(pixelAligned(geometry.frame(for: size)), display: false)
        canvas.islandMinX = { [weak self] size in self?.islandMinX(size) }
        canvas.stageCentreX = { [weak self] in
            guard let self else { return nil }
            return self.currentGeometry.screen.midX - self.panel.frame.minX - self.canvas.convert(CGPoint.zero, to: nil).x
        }
        canvas.setFloatingGap(geometry.floatingGap)
        canvas.minimumSurfaceWidth = geometry.physicalCameraWidth
        canvas.layoutSubtreeIfNeeded()
        appliedFrame = panel.frame
        overlaySpace?.add(panel)
        panel.visibilityDidChange = { [weak self] in self?.syncMissionControlMonitoring() }
    }

    /// Whether leaving content is fading out with the shape rather than hidden at once.
    var departsContent: Bool { canvas.departsContent }

    /// The view has swapped out the departed content; the next one fades in.
    func finishDeparture() { canvas.finishDeparture() }

    /// Visible, or ordered out for the few milliseconds of a concealed frame change.
    private var isPresented: Bool { panel.isVisible || concealedForFrameChange }
    var isConcealedForMissionControl: Bool {
        // Media-key taps can ask from a worker thread. Never touch AppKit or
        // run the frame probe there; a panel being hidden cannot show feedback.
        guard Thread.isMainThread else { return concealedForMissionControl || hidesWhenSettled }
        // A hidden panel needs on-demand checks to detect Mission Control;
        // once concealed, its timer keeps watching for the desktop to return.
        if !panel.isVisible && !concealedForFrameChange { refreshMissionControlState() }
        return concealedForMissionControl
    }

    func blocksHoverReveal() -> Bool {
        // Check again at the hover deadline: Mission Control can start while
        // the pointer is waiting over the island's activation area.
        refreshMissionControlState(now: true)
        return concealedForMissionControl
    }

    func setMouseEventsIgnored(_ ignored: Bool) {
        // Capture controls can change their click-through policy while the
        // island is concealed or on its way out. Keep that policy for restore.
        if concealedForMissionControl { missionControlMouseEvents = ignored }
        if mouseEventsBeforeHide != nil { mouseEventsBeforeHide = ignored }
        let effective = ignored || concealedForMissionControl || hidesWhenSettled
        if panel.ignoresMouseEvents != effective { panel.ignoresMouseEvents = effective }
    }

    func setOutline(enabled: Bool, color: NSColor) {
        canvas.setOutline(enabled: enabled, color: color)
    }

    func setSeparatesPills(_ enabled: Bool) {
        let changesMode = enabled != targetSeparatesPills
        targetSeparatesPills = enabled
        // Never rip off the animated silhouette mask mid-close (e.g. entering
        // fullscreen or switching desktops while the island is closing): doing
        // so stops Core Animation and freezes the panel until settle().
        if enabled, isAnimating, !canvas.backdropPresentation.separatesPills,
           targetSize.height > currentGeometry.stripHeight {
            return
        }
        if changesMode && isPresented {
            changesActivityMode = true
            if enabled { canvas.removeActivityHandoffShell() }
            canvas.setSeparatesPills(true)
            return
        }
        if !enabled, (changesActivityMode || isAnimating), canvas.backdropPresentation.separatesPills { return }
        // Closing an expanded page still needs its painted, masked contour.
        // Removing it now would make the native shrink animation invisible.
        if !enabled || !isPresented || (!isAnimating && targetSize.height <= currentGeometry.stripHeight) {
            canvas.setSeparatesPills(enabled)
        }
    }

    /// A dictation shortcut owns the surface immediately. Invalidate pending
    /// completions and release pill separation so the native silhouette springs
    /// smoothly from the resting contour into the dictation panel.
    func interruptForDictation() {
        animationGeneration += 1
        isAnimating = false
        hidesWhenSettled = false
        changesActivityMode = false
        targetSeparatesPills = false
        canvas.stopMotion()
        canvas.setSeparatesPills(false)
        canvas.removeActivityHandoffShell()
        canvas.restoreContent()
        quickAccessContainer?.motion.setVisible(false, animated: false)
    }

    func hide(animated: Bool, transitionContent: NotchContentTransition = .dismiss) {
        guard isPresented else { return }
        let animate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard !hidesWhenSettled || !animate else { return }
        present(size: CGSize(width: currentGeometry.collapsed.width, height: 0), geometry: currentGeometry,
                animated: animate, transitionContent: .depart,
                hideWhenSettled: true)
    }

    func present(size: CGSize, geometry: NotchGeometry, animated: Bool, transitionContent: NotchContentTransition = .none,
                 quickAccess: NotchQuickAccessConfiguration? = nil, quickAccessFrame: CGRect? = nil, revealFromHidden: Bool = false,
                 hideWhenSettled: Bool = false, usesGlass: Bool = false) {
        let size = geometry.coveringPhysicalCamera(size)
        canvas.minimumSurfaceWidth = geometry.physicalCameraWidth
        let levelMotion = geometry.isNotched && (!animatesContentArrival
            || (canvas.cameraProfileHeight != nil && (isAnimating || targetSize.height > geometry.cameraHeight)
                && size.height <= geometry.cameraHeight))
        canvas.cameraProfileHeight = levelMotion ? geometry.cameraHeight : nil
        // Choosing the capsule or the notch redraws the island at once, even
        // at a size it already has.
        canvas.setFloatingGap(geometry.floatingGap)
        let restoringVisibility = hidesWhenSettled && !hideWhenSettled
        hidesWhenSettled = hideWhenSettled
        if hideWhenSettled {
            if mouseEventsBeforeHide == nil {
                mouseEventsBeforeHide = concealedForMissionControl ? missionControlMouseEvents : panel.ignoresMouseEvents
            }
            // The departing surface must already release the menu bar below it.
            panel.ignoresMouseEvents = true
        } else if let previous = mouseEventsBeforeHide {
            panel.ignoresMouseEvents = previous
            mouseEventsBeforeHide = nil
        }
        if concealedForMissionControl { panel.ignoresMouseEvents = true }
        canvas.updateContrast()
        let revealing = revealFromHidden && !isPresented
        if isPresented || revealing {
            // Settle the probe on screen ahead of its first reading: a window
            // ordered in and sized in one flush has no previous bounds to animate from.
            let probe = frameProbe ?? NotchFrameProbe(collectionBehavior: panel.collectionBehavior)
            frameProbe = probe
            probe.attach(level: panel.level, screen: geometry.screen)
        }
        let canAnimate = animated && (isPresented || revealing) && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let swapsActivityMode = changesActivityMode
        changesActivityMode = false
        let previousGutter = quickAccessConfiguration == nil ? 0 : NotchQuickAccessLayout.gutter
        let previousBottom = quickAccessBottomInset(for: targetSize, geometry: currentGeometry)
        let previousFrame = currentGeometry.frame(for: CGSize(width: targetSize.width + previousGutter * 2, height: targetSize.height + previousBottom))
        let withdrawing = !revealing && quickAccessConfiguration != nil && quickAccess == nil
        if revealing { quickAccessContainer?.motion.setVisible(false, animated: false) }
        quickAccessConfiguration = quickAccessContainer == nil ? nil : quickAccess
        quickAccessActivityFrame = quickAccessFrame
        quickAccessAnimate = canAnimate
        if quickAccessConfiguration != nil { quickAccessNotchSize = size }
        if withdrawing { quickAccessContainer?.motion.setVisible(false, animated: canAnimate) }
        let gutter = quickAccessConfiguration == nil ? 0 : NotchQuickAccessLayout.gutter
        let bottom = quickAccessBottomInset(for: size, geometry: geometry)
        let frame = geometry.frame(for: CGSize(width: size.width + gutter * 2, height: size.height + bottom))
        let changesFrame = swapsActivityMode || revealing || (hideWhenSettled && !canAnimate) || size != targetSize
            || frame != previousFrame || (!isAnimating && panel.frame != appliedFrame)
        targetUsesGlass = usesGlass
        if canvas.backdropPresentation.stripHeight != geometry.stripHeight {
            canvas.backdropPresentation.stripHeight = geometry.stripHeight
        }
        if canAnimate && changesFrame && (usesGlass || canvas.usesGlass) {
            // Glass closing into a black strip shuts as its page leaves, so the
            // empty shell never shows the windows beneath it; opening out of one
            // lets the glass in over the last stretch, as the page fades in.
            let start = revealing ? 0 : canvas.visibleSize?.height ?? targetSize.height
            canvas.backdropPresentation.planFade(from: start, to: size.height, endsInGlass: usesGlass)
            canvas.updateCanvasBlack()
        }
        // A shape still moving keeps its glass until it settles, even when an
        // unanimated refresh lands meanwhile: a click in Settings closes the
        // island and the option it changes syncs preferences mid-close.
        canvas.setUsesGlass(usesGlass || (((canAnimate && changesFrame) || isAnimating) && canvas.usesGlass))
        guard changesFrame || transitionContent != .none else {
            currentGeometry = geometry
            configureQuickAccess()
            if !isAnimating { quickAccessContainer?.motion.setVisible(quickAccessConfiguration != nil, animated: canAnimate) }
            return
        }
        let sameScreen = geometry.screen == currentGeometry.screen
        // Leaving a live-activity pill deck for ANY unified surface (either
        // contracting back to the resting strip OR expanding to the App Panel /
        // metric detail via the menu bar) hands off to the native Core Animation
        // silhouette spring so the island expands and contracts fluidly.
        let exitsDeckToUnifiedSurface = swapsActivityMode && !targetSeparatesPills
            && canvas.backdropPresentation.separatesPills
        let effectiveTransition: NotchContentTransition = exitsDeckToUnifiedSurface
            ? (size.height > geometry.stripHeight ? .reveal : (transitionContent == .depart ? .depart : .replace))
            : (swapsActivityMode && transitionContent != .depart)
            ? .replace
            : (revealing || restoringVisibility) ? .reveal : transitionContent
        let usesDeckShortcut = sameScreen && canvas.backdropPresentation.separatesPills
            && !exitsDeckToUnifiedSurface && !revealing && !restoringVisibility && !hideWhenSettled
        let deferredToNativeMotion = canAnimate && changesFrame && !usesDeckShortcut && (sameScreen || revealing)
        if !deferredToNativeMotion {
            if canAnimate {
                canvas.transitionContent(effectiveTransition,
                                         animatesArrival: animatesContentArrival, revealsHidden: revealing,
                                         replacementDuration: swapsActivityMode ? 0.32 : 0.18)
            } else if animated && changesFrame && (revealing || transitionContent == .reveal) {
                // Reduce Motion, or a panel that was ordered out, puts the island
                // at its new size at once. Shown at once, the page reached the
                // screen in the resting shape, flushed ahead of the resize, or
                // ahead of the surface drawn beneath it. A fade is not motion.
                canvas.transitionContent(.reveal, shapeSnaps: true)
            } else { canvas.restoreContent() }
        }
        guard changesFrame else { configureQuickAccess(); return }
        // An ordered-out panel still has its last expanded shape. Start the
        // reveal at the screen edge, even when reopening at that same size.
        let previousWidth = revealing ? geometry.collapsed.width : canvas.bounds.width
        let previousPath = revealing
            ? NotchShape(attached: true, radius: 0, floatingGap: geometry.floatingGap)
                .path(in: CGRect(x: 0, y: 0, width: previousWidth, height: 0)).cgPath
            : canvas.visiblePath
        animationGeneration += 1
        let generation = animationGeneration
        let previousSize = targetSize
        targetSize = size
        currentGeometry = geometry
        resizeCount += 1
        if canAnimate, usesDeckShortcut {
            // Independent cards already animate their own stable viewports.
            // A second native path animation/display link only redraws an
            // invisible backdrop and competes with the foreground animation.
            isAnimating = false
            canvas.stopMotion()
            let envelope = NotchMotion.reservation(
                CGSize(width: max(canvas.bounds.width, size.width + NotchMotion.overshootLimit * 2),
                       height: max(canvas.bounds.height, size.height + NotchMotion.overshootLimit)),
                centring: size)
            let reservedGutter = max(previousGutter, gutter)
            let reservedBottom = max(previousBottom, bottom)
            let concealed = concealForFrameChange(to: reservedFrame(mainSize: envelope, gutter: reservedGutter, bottom: reservedBottom),
                                                  generation: generation)
            defer { if concealed { reinstateAfterFrameChange() } }
            guard generation == animationGeneration else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            canvas.setContentSize(size)
            setFrame(mainSize: envelope, gutter: reservedGutter, bottom: reservedBottom)
            configureQuickAccess()
            canvas.layoutSubtreeIfNeeded()
            // The foreground no longer paints an opaque final-size shell:
            // that covered the native contour on ordinary panel motion.
            // On deck-to-resting contraction (e.g. paused music fading back) OR
            // closing a unified expanded surface (e.g. App Panel opened via the
            // menu bar) back down to a live-activity pill deck, animate the
            // handoff shell smoothly from previousSize -> size so the island
            // shrinks fluidly without disturbing the split pill cards.
            if swapsActivityMode && !targetSeparatesPills {
                canvas.showActivityHandoffShell(from: size.height <= currentGeometry.stripHeight ? previousSize : nil)
            } else if swapsActivityMode && targetSeparatesPills
                        && previousSize.height > currentGeometry.stripHeight
                        && size.height <= currentGeometry.stripHeight {
                canvas.showActivityHandoffShell(from: previousSize, fadesOut: true)
            }
            CATransaction.commit()
            guard generation == animationGeneration else { return }
            quickAccessContainer?.motion.setVisible(quickAccessConfiguration != nil, animated: canAnimate,
                                                    delay: NotchMotion.arrivalTime(from: previousSize, to: size))
            isAnimating = true
            CATransaction.flush()
            let withdrawal = withdrawing ? NotchQuickAccessLayout.withdrawalDuration : 0
            let settling = withdrawal + max(NotchMotion.settlingTime(from: previousSize, to: size), 0.42) + 0.08
            DispatchQueue.main.asyncAfter(deadline: .now() + settling) { [weak self] in
                guard let self, self.animationGeneration == generation, self.isAnimating else { return }
                self.settle()
            }
            return
        }
        guard canAnimate, sameScreen || revealing, let previousPath else {
            if deferredToNativeMotion {
                canvas.transitionContent(effectiveTransition,
                                         animatesArrival: animatesContentArrival, revealsHidden: revealing,
                                         replacementDuration: swapsActivityMode ? 0.32 : 0.18)
            }
            settle()
            return
        }

        if exitsDeckToUnifiedSurface {
            canvas.setSeparatesPills(false)
            canvas.removeActivityHandoffShell()
        }
        let start = exitsDeckToUnifiedSurface ? previousSize
            : revealing ? canvas.surfaceSize(of: previousPath)
            : canvas.visibleSize ?? canvas.surfaceSize(of: previousPath)
        // Compute velocity-preserving motion when reversing mid-flight, or exact
        // standard spring frames when starting from rest.
        let motion: (sizes: [CGSize], keyTimes: [Double], duration: TimeInterval)
        let activeChannels: (width: NotchSpringChannel, height: NotchSpringChannel)?
        if levelMotion {
            motion = NotchLevelMotion.frames(from: start, to: size)
            activeChannels = nil
        } else if !revealing, let channels = canvas.retargetChannels(to: size, fallbackStart: start) {
            motion = NotchMotion.frames(width: channels.width, height: channels.height)
            activeChannels = channels
        } else {
            motion = NotchMotion.frames(from: start, to: size)
            var w = NotchSpringChannel(start.width)
            w.retarget(size.width, at: 0, spring: NotchMotion.spring(from: start.width, to: size.width, width: true))
            var h = NotchSpringChannel(start.height)
            h.retarget(size.height, at: 0, spring: NotchMotion.spring(from: start.height, to: size.height, width: false))
            activeChannels = (w, h)
        }
        // Room for the swing past a larger target, including momentum reversals,
        // and for everything already reserved.
        var envelope = NotchMotion.envelope(from: start, to: size)
        if let maxWidth = motion.sizes.map(\.width).max(), let maxHeight = motion.sizes.map(\.height).max() {
            envelope = CGSize(width: max(envelope.width, maxWidth.rounded(.up)),
                              height: max(envelope.height, maxHeight.rounded(.up)))
        }
        if !revealing {
            envelope = CGSize(width: max(envelope.width, canvas.bounds.width), height: max(envelope.height, canvas.bounds.height))
        }
        envelope = NotchMotion.reservation(envelope, centring: size)
        let reservedGutter = max(quickAccessContainer?.gutter ?? 0, gutter)
        let reservedBottom = max(quickAccessContainer?.bottomInset ?? 0, bottom)
        // The probe flushes the layer tree; the departing animation stays
        // installed until then, so no frame shows its bare model path.
        let concealed = concealForFrameChange(to: reservedFrame(mainSize: envelope, gutter: reservedGutter, bottom: reservedBottom),
                                              generation: generation)
        defer { if concealed { reinstateAfterFrameChange() } }
        guard generation == animationGeneration else { return }
        isAnimating = false
        // The window is drawn as its frame changes, before the motion is
        // installed. Until then the silhouette and its material keep the
        // shape on screen instead of showing the target for a frame.
        canvas.motionStart = start
        defer { canvas.motionStart = nil }
        canvas.stopMotion()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        canvas.setContentSize(size)
        setFrame(mainSize: envelope, gutter: reservedGutter, bottom: reservedBottom)
        // Updating the hosting view can synchronously report a newer content
        // size. Only the latest request may install an animation or settle it.
        guard generation == animationGeneration else { CATransaction.commit(); return }
        configureQuickAccess()
        canvas.layoutSubtreeIfNeeded()
        guard generation == animationGeneration else { CATransaction.commit(); return }
        // Each frame is the island's own silhouette at that size, so its
        // corners and shoulders stay true while the sides swing apart.
        let paths = motion.sizes.map(canvas.silhouettePath)
        // The floating controls emerge once the island reaches its size, while it still swings.
        if quickAccessConfiguration != nil {
            quickAccessContainer?.motion.setVisible(true, animated: canAnimate,
                                                    delay: NotchMotion.arrivalTime(from: start, to: size))
        }
        let animation = CAKeyframeAnimation(keyPath: "path")
        animation.values = paths
        animation.keyTimes = motion.keyTimes.map { NSNumber(value: $0) }
        animation.calculationMode = .linear
        animation.duration = motion.duration
        // Anchor beginTime AFTER synchronous SwiftUI layoutSubtreeIfNeeded() so
        // first-frame view construction never eats the opening frames of the
        // spring. Controls rejoin the expanded surface before it contracts,
        // using the same short withdrawal on attached and floating islands.
        let now = CACurrentMediaTime()
        let growing = size.width > start.width + 1 || size.height > start.height + 1 || revealing
        let mediaBegin: CFTimeInterval
        if withdrawing {
            mediaBegin = now + NotchQuickAccessLayout.withdrawalDuration
        } else if growing {
            mediaBegin = now + 0.004
        } else {
            mediaBegin = now
        }
        animation.beginTime = mediaBegin
        if mediaBegin > now {
            animation.fillMode = .backwards
        }
        animation.delegate = self
        animation.setValue(generation, forKey: "notchGeneration")
        isAnimating = true
        if deferredToNativeMotion {
            canvas.transitionContent(effectiveTransition,
                                     animatesArrival: animatesContentArrival, revealsHidden: revealing,
                                     replacementDuration: swapsActivityMode ? 0.32 : 0.18,
                                     synchronizedMediaBegin: mediaBegin)
        }
        canvas.animate(animation, from: paths.first, motion: (start, size), levelMotion: levelMotion, channels: activeChannels)
        CATransaction.commit()
        // The window already has its new frame; its layers go out at once,
        // not at the end of this turn of the run loop, so the screen never
        // shows the new frame with the layers laid out for the old one.
        CATransaction.flush()
    }

    func animationDidStop(_ anim: CAAnimation, finished flag: Bool) {
        // AppKit may cancel a layer animation when the panel resigns key.
        // Internal reversals have already changed the generation; a cancelled
        // current animation must still release its reserved window bounds.
        guard isAnimating, anim.value(forKey: "notchGeneration") as? Int == animationGeneration else { return }
        settle()
    }

    private func settle() {
        let generation = animationGeneration
        if hidesWhenSettled, canvas.remainingContentDepartureTime > 1.0 / 120 {
            // The silhouette and independent cards can settle at different
            // times. Never order the panel out while its content is fading.
            canvas.stopMotion()
            let remaining = canvas.remainingContentDepartureTime
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { [weak self] in
                guard let self, self.animationGeneration == generation, self.isAnimating else { return }
                self.settle()
            }
            return
        }
        let gutter: CGFloat = quickAccessConfiguration == nil ? 0 : NotchQuickAccessLayout.gutter
        let bottom = quickAccessBottomInset(for: targetSize, geometry: currentGeometry)
        // A departing island is ordered out below; its released bounds are never shown.
        let concealed = !hidesWhenSettled
            && concealForFrameChange(to: reservedFrame(mainSize: targetSize, gutter: gutter, bottom: bottom), generation: generation)
        defer { if concealed { reinstateAfterFrameChange() } }
        guard generation == animationGeneration else { return }
        isAnimating = false
        canvas.stopMotion()
        canvas.setUsesGlass(targetUsesGlass)
        // Settled glass is fully open, whatever a cut-short transition planned.
        if targetUsesGlass { canvas.backdropPresentation.openFully() }
        canvas.updateCanvasBlack()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        canvas.setContentSize(targetSize)
        setFrame(mainSize: targetSize, gutter: gutter, bottom: bottom)
        guard generation == animationGeneration else { CATransaction.commit(); return }
        configureQuickAccess()
        canvas.layoutSubtreeIfNeeded()
        guard generation == animationGeneration else { CATransaction.commit(); return }
        canvas.setSeparatesPills(targetSeparatesPills)
        canvas.removeActivityHandoffShell()
        CATransaction.commit()
        CATransaction.flush()
        quickAccessContainer?.motion.setVisible(quickAccessConfiguration != nil, animated: quickAccessAnimate)
        if hidesWhenSettled {
            panel.orderOut(nil)
            concealedForFrameChange = false
            restoresKeyAfterFrameChange = false
        }
        runSettledActions()
    }

    private func reservedFrame(mainSize: CGSize, gutter: CGFloat, bottom: CGFloat) -> CGRect {
        pixelAligned(currentGeometry.frame(for: CGSize(width: mainSize.width + gutter * 2, height: mainSize.height + bottom)))
    }

    /// Frames snap to the display's pixels here, not later inside AppKit, so
    /// the island's place within any reserved area can be snapped the same way.
    /// The pixels are those of the island's display, which the window may not
    /// have reached yet when it moves to another one.
    private func pixelAligned(_ rect: CGRect) -> CGRect {
        let scale = NSScreen.screens.first { $0.frame == currentGeometry.screen }?.backingScaleFactor
            ?? panel.backingScaleFactor
        func snap(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        let minX = snap(rect.minX), minY = snap(rect.minY)
        return CGRect(x: minX, y: minY, width: snap(rect.maxX) - minX, height: snap(rect.maxY) - minY)
    }

    /// Where the island of `size` starts inside the canvas: on the pixel it
    /// occupies at rest, whatever area is reserved around it. Centred by
    /// arithmetic, half a point of odd margin moved it a pixel on a
    /// standard-resolution display as a transition began or settled.
    private func islandMinX(_ size: CGSize) -> CGFloat {
        pixelAligned(currentGeometry.frame(for: size)).minX - panel.frame.minX - canvas.convert(CGPoint.zero, to: nil).x
    }

    /// Short pages may end above the last side button. Keep its circle and
    /// hover margin inside the window without enlarging the island's surface.
    private func quickAccessBottomInset(for size: CGSize, geometry: NotchGeometry) -> CGFloat {
        guard let configuration = quickAccessConfiguration else { return 0 }
        let sideCount = max(configuration.buttons.filter { $0.side == .left }.count,
                            configuration.buttons.filter { $0.side == .right }.count)
        let sideBottom = sideCount > 0
            ? geometry.quickAccessCenterY + CGFloat(sideCount - 1) * NotchQuickAccessLayout.rowSpacing
                + NotchQuickAccessLayout.diameter / 2 + NotchQuickAccessLayout.hoverMargin
            : 0
        return max(configuration.hasBottom ? NotchQuickAccessLayout.gutter : 0, sideBottom - size.height)
    }

    /// Mission Control switches the window server into a mode where every
    /// change to an on-screen window's frame is animated by the server itself,
    /// over about half a second, stretching the window's current pixels across
    /// its previous bounds. The island only changes its frame at the ends of a
    /// resize, so the settled island would smear over the reserved area. A
    /// frame changed while the panel is ordered out is applied as is; the
    /// panel returns a few milliseconds later, at the new bounds. Returns
    /// whether this call concealed the panel; only that call reinstates it.
    private func concealForFrameChange(to frame: CGRect, generation: Int) -> Bool {
        // Ordering out ends an attached sheet; that dialog outranks a smooth resize.
        guard !concealedForFrameChange, panel.isVisible, panel.attachedSheet == nil,
              !NotchFrameProbe.matches(frame, panel.frame), let frameProbe else { return false }
        // Reading the probe resizes a window of its own and flushes the layer
        // tree mid-change; on the desktop, now and then, the island left the
        // screen for that frame as it opened or settled. Only an overview on
        // screen is reason to ask.
        guard concealedForMissionControl || NotchFrameProbe.overviewIsVisible(on: currentGeometry.screen) else { return false }
        // Flushing the probe can report a newer content size synchronously.
        guard frameProbe.serverAnimatesFrames(level: panel.level, screen: currentGeometry.screen),
              generation == animationGeneration, panel.isVisible else { return false }
        concealedForFrameChange = true
        concealedFrameChanges += 1
        restoresKeyAfterFrameChange = panel.isKeyWindow
        panel.orderOut(nil)
        CATransaction.flush()
        return true
    }

    private func reinstateAfterFrameChange() {
        guard concealedForFrameChange else { return }
        concealedForFrameChange = false
        panel.orderFrontRegardless()
        CATransaction.flush()
        if restoresKeyAfterFrameChange { panel.makeKey() }
        restoresKeyAfterFrameChange = false
    }

    private func setFrame(mainSize: CGSize, gutter: CGFloat, bottom: CGFloat) {
        quickAccessContainer?.gutter = gutter
        quickAccessContainer?.bottomInset = bottom
        panel.setFrame(reservedFrame(mainSize: mainSize, gutter: gutter, bottom: bottom), display: false)
        // A media measurement can arrive during AppKit layout. A nested
        // layoutSubtreeIfNeeded is then deferred, so reserve the actual canvas
        // and hosting view now, before the animated mask can expose new pixels.
        quickAccessContainer?.updateFrames()
        canvas.updateGeometry()
        panel.contentView?.layoutSubtreeIfNeeded()
        // AppKit aligns the backing window to pixels; its accepted frame is
        // the baseline for detecting a later move by the window server.
        appliedFrame = panel.frame
    }

    private func configureQuickAccess() {
        guard let container = quickAccessContainer else { return }
        container.quickView.isHidden = quickAccessConfiguration == nil && container.gutter == 0 && container.bottomInset == 0
        guard let configuration = quickAccessConfiguration else {
            container.setHoverRects([])
            return
        }
        // The silhouette's shoulders sit outside its vertical body.
        let activity = quickAccessActivityFrame ?? CGRect(x: -quickAccessNotchSize.width / 2, y: 0,
            width: quickAccessNotchSize.width, height: quickAccessNotchSize.height)
        let shoulder = NotchLayout.shoulder(height: activity.height)
        // Placed on the controls' own stage, so a resized window leaves them be.
        let islandX = canvas.convert(CGPoint(x: islandMinX(quickAccessNotchSize), y: 0), to: container.quickView).x
        let body = CGRect(x: islandX + quickAccessNotchSize.width / 2 + activity.minX + shoulder, y: 0,
                          width: activity.width - shoulder * 2, height: activity.height)
        container.motion.configure(configuration, body: body,
                                   headerTop: currentGeometry.quickAccessCenterY,
                                   animated: quickAccessAnimate)
        container.setHoverRects(container.motion.hoverRects.map {
            container.convert($0, from: container.quickView).intersection(container.bounds)
        })
    }

    func setHoverHandler(_ handler: @escaping (Bool) -> Void) {
        canvas.hoverChanged = handler
        quickAccessContainer?.hoverChanged = handler
    }

    func containsHover(_ screenPoint: CGPoint) -> Bool {
        guard isPresented, !concealedForMissionControl else { return false }
        // Hover follows the destination bounds, not a transient mask edge.
        // A resize must never turn a stationary pointer into an exit.
        if currentGeometry.contains(screenPoint, in: targetSize) { return true }
        guard let container = quickAccessContainer else { return false }
        let point = container.convert(panel.convertPoint(fromScreen: screenPoint), from: nil)
        return container.hoverRects.contains { $0.contains(point) }
    }

    func whenSettled(_ action: @escaping () -> Void) {
        settledActions.append(action)
        if !isAnimating { runSettledActions() }
    }

    private func runSettledActions() {
        let actions = settledActions
        settledActions.removeAll()
        for action in actions { DispatchQueue.main.async(execute: action) }
    }

    /// The stationary island must stay on Show Desktop for file drops, but it
    /// covers desktop names in Mission Control. A full-screen overview window
    /// is the cheap hint, and the frame probe, which waits on the window
    /// server, runs only while one is up or the island is concealed.
    private func syncMissionControlMonitoring() {
        updateMissionControlTimer()
        if panel.isVisible { refreshMissionControlState(now: true) }
    }

    private var missionControlCheckInterval: TimeInterval {
        overviewWasVisible || concealedForMissionControl ? 0.08 : 0.25
    }

    private func updateMissionControlTimer() {
        guard panel.isVisible || concealedForMissionControl else {
            missionControlTimer?.invalidate()
            missionControlTimer = nil
            return
        }
        let interval = missionControlCheckInterval
        if missionControlTimer?.timeInterval != interval {
            missionControlTimer?.invalidate()
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
                self?.refreshMissionControlState()
            }
            timer.tolerance = interval / 2
            missionControlTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func refreshMissionControlState(now immediate: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard immediate || now - lastMissionControlCheck >= missionControlCheckInterval else { return }
        lastMissionControlCheck = now
        // Most of the time no overview is up. Poll less often then, but keep
        // the original restore cadence and immediate checks before revealing.
        defer { updateMissionControlTimer() }
        let overview = NotchFrameProbe.overviewIsVisible(on: currentGeometry.screen)
        let appeared = overview && !overviewWasVisible
        overviewWasVisible = overview
        // The window list costs a fraction of a millisecond; a probe reading
        // waits up to a frame for the window server. Without an overview the
        // desktop needs no reading at all. While one stays up the reading is
        // repeated slowly, and once it closes the desktop is confirmed promptly.
        guard overview || concealedForMissionControl else { return }
        let interval = concealedForMissionControl && !overview ? 0.08 : 0.5
        guard immediate || appeared || now - lastMissionControlProbe >= interval else { return }
        lastMissionControlProbe = now
        sampleMissionControl()
    }

    private func sampleMissionControl() {
        missionControlFrameProbeCount += 1
        let probe = frameProbe ?? NotchFrameProbe(collectionBehavior: panel.collectionBehavior)
        frameProbe = probe
        if probe.serverAnimatesFrames(level: panel.level, screen: currentGeometry.screen) {
            desktopReadings = 0
            guard !concealedForMissionControl else { panel.ignoresMouseEvents = true; return }
            concealedForMissionControl = true
            // Reopened during the fade back in, the panel is still on its way
            // to the alpha kept from the first entry.
            if !restoringFromMissionControl { missionControlAlpha = panel.alphaValue }
            missionControlMouseEvents = mouseEventsBeforeHide ?? panel.ignoresMouseEvents
            panel.ignoresMouseEvents = true
            if panel.isVisible { fadeMissionControl(to: 0) }
            else {
                panel.alphaValue = 0
                syncMissionControlMonitoring()
            }
        } else if concealedForMissionControl {
            desktopReadings += 1
            guard desktopReadings >= 3 else { return }
            restoreFromMissionControl()
        }
    }

    private func restoreFromMissionControl() {
        concealedForMissionControl = false
        desktopReadings = 0
        panel.ignoresMouseEvents = hidesWhenSettled ? true : missionControlMouseEvents
        if panel.isVisible {
            restoringFromMissionControl = true
            fadeMissionControl(to: missionControlAlpha) { [weak self] in self?.restoringFromMissionControl = false }
        } else {
            panel.alphaValue = missionControlAlpha
            syncMissionControlMonitoring()
        }
        missionControlDidRestore?()
    }

    private func fadeMissionControl(to alpha: CGFloat, completion: (() -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.16
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
            panel.animator().alphaValue = alpha
        }, completionHandler: completion)
    }

    var visibleFrame: CGRect {
        currentGeometry.frame(for: canvas.visibleSize ?? targetSize)
    }

    /// The island's own surface, without the floating controls beside it.
    func containsSurface(_ screenPoint: CGPoint) -> Bool {
        guard isPresented, !concealedForMissionControl else { return false }
        return canvas.containsVisiblePoint(canvas.convert(panel.convertPoint(fromScreen: screenPoint), from: nil))
    }

    /// Whether the silhouette the island is settling into contains a screen
    /// point. The hover pulse resizes the island under a pointer that has not
    /// moved; the shape still in motion would reject a click it is growing to cover.
    func containsDestination(_ screenPoint: CGPoint) -> Bool {
        guard isPresented, !concealedForMissionControl else { return false }
        return canvas.containsDestinationPoint(canvas.convert(panel.convertPoint(fromScreen: screenPoint), from: nil))
    }

    func contains(_ screenPoint: CGPoint) -> Bool {
        if containsSurface(screenPoint) { return true }
        guard isPresented, !concealedForMissionControl, let container = quickAccessContainer else { return false }
        return container.motion.contains(container.quickView.convert(panel.convertPoint(fromScreen: screenPoint), from: nil))
    }

    func setFileDropActions(_ actions: NotchFileDropActions?) { canvas.setFileDropActions(actions) }

    func setActivationArea(_ rect: CGRect, title: String, willPress: @escaping () -> Void, activate: @escaping () -> Void) {
        canvas.setActivationArea(rect, title: title, willPress: willPress, activate: activate)
    }

#if VORSSAINT_DEVELOPMENT
    func probePresentDuringLayout(size: CGSize, geometry: NotchGeometry) -> Bool {
        guard let container = quickAccessContainer else { return false }
        var backingReady = false
        container.nextProbeLayout = { [weak self] in
            guard let self else { return }
            self.present(size: size, geometry: geometry, animated: true, quickAccess: .initial)
            backingReady = self.contentCanvasSize.height + 0.5 >= size.height
        }
        container.needsLayout = true
        container.layoutSubtreeIfNeeded()
        return backingReady
    }

    var contentProbeOpacity: Float { canvas.contentProbeOpacity }
    var separatesPillsProbe: Bool { canvas.backdropPresentation.separatesPills }
    var independentSurfaceProbe: Bool { canvas.backdropPresentation.separatesPills && canvas.layer?.mask == nil }
    var handoffShellProbeFrame: CGRect? { canvas.handoffShellProbeFrame }
    var contentProbeTranslationY: CGFloat { canvas.contentProbeTranslationY }
    var contentProbeAnimating: Bool { canvas.contentProbeAnimating }
    var contentProbeTransitionCount: Int { canvas.contentTransitionCount }
    var contentProbeAlpha: CGFloat { canvas.contentProbeAlpha }
    var contentProbeReplacing: Bool { canvas.contentProbeReplacing }
    var contentProbeBlurred: Bool { canvas.contentProbeBlurred }
    var contentProbeGrowing: Bool { canvas.contentProbeGrowing }
    var contentProbeGrowthDrift: CGFloat { canvas.contentProbeGrowthDrift }
    var backdropProbeFrame: CGRect { canvas.backdropProbeFrame }
    var backdropProbeIndependent: Bool { canvas.backdropProbeIndependent }
    var backdropProbeFollowsSilhouette: Bool { canvas.backdropProbeFollowsSilhouette }
    var silhouetteProbePath: CGPath? { canvas.visiblePath }
    var silhouetteProbeFloatingGap: CGFloat? { canvas.floatingGap }
    var outlineProbeAllRound: Bool { canvas.outlineProbeAllRound }
    /// The size the running resize started from.
    var motionProbeStart: CGSize? { canvas.motionProbeStart }
    var backdropProbeContour: Path { canvas.backdropPresentation.contour }
    var backdropProbeUsesGlass: Bool { canvas.usesGlass }
    var backdropProbeOpenness: Double { canvas.backdropPresentation.openness }
    var outlineProbeOpacity: Float { canvas.outlineProbeOpacity }
    var outlineProbeWidth: CGFloat { canvas.outlineProbeWidth }
    var outlineProbeTopOpen: Bool { canvas.outlineProbeTopOpen }
    /// Nil where this macOS has no overlay Spaces to offer.
    var overlayProbeHolds: Bool? { overlaySpace.map { $0.probeHolds(panel) } }
    var backdropProbeScheduled: Bool { canvas.backdropDisplayLink != nil }
    var backdropProbeTicks: Int { canvas.backdropTicks }
    func synchronizeBackdropProbe() { canvas.synchronizeBackdrop() }

    var quickAccessProbeTrackingAreas: Int { quickAccessContainer?.trackingAreas.count ?? 0 }
    var quickAccessProbeInteractive: Bool { quickAccessContainer?.motion.interactive == true }
    var quickAccessProbeCenters: [CGPoint] {
        guard let container = quickAccessContainer else { return [] }
        let motion = container.motion
        return motion.placements.map { placement in
            panel.convertPoint(toScreen: container.quickView.convert(placement.center(progress: 1), to: nil))
        }
    }

    /// The floating layer's opacity at a screen point, drawn offscreen.
    func quickAccessProbeOpacity(at screenPoint: CGPoint) -> CGFloat? {
        guard let view = quickAccessContainer?.quickView,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let point = view.convert(panel.convertPoint(fromScreen: screenPoint), from: nil)
        let scale = CGFloat(bitmap.pixelsWide) / max(1, view.bounds.width)
        // Bitmap rows run from the top.
        let row = view.isFlipped ? point.y : view.bounds.height - point.y
        return bitmap.colorAt(x: Int(point.x * scale), y: Int(row * scale))?.alphaComponent
    }

    func beginProbeDrop(_ pasteboard: NSPasteboard, localSource: Bool = false) -> NSDragOperation {
        canvas.beginDrop(pasteboard, localSource: localSource)
    }
    func finishProbeDrop(_ pasteboard: NSPasteboard) -> Bool { canvas.finishDrop(pasteboard) }
#endif

    /// The area reserved for the island inside the window.
    var contentCanvasSize: CGSize { canvas.bounds.size }
    /// The fixed stage the island's content is laid out on.
    var contentStageSize: CGSize { canvas.hostedSize }

    var contentTopOnScreen: CGFloat {
        panel.convertPoint(toScreen: canvas.contentTopInWindow).y
    }

    func close() {
        missionControlTimer?.invalidate()
        missionControlTimer = nil
        panel.visibilityDidChange = nil
        animationGeneration += 1
        isAnimating = false
        concealedForFrameChange = false
        canvas.stopMotion()
        quickAccessContainer?.motion.setVisible(false, animated: false)
        quickAccessContainer?.setHoverRects([])
        panel.orderOut(nil)
        panel.contentView = nil
        overlaySpace?.close()
        frameProbe?.close()
        frameProbe = nil
        runSettledActions()
    }
}

/// SwiftUI lays out and draws a hosting view a frame after it is resized, so
/// a view sized with the island's reserved area showed its content, its
/// material and its floating controls a frame out of place whenever the
/// window grew or shrank around a transition. Each hosting view instead
/// keeps one stage, as large as the largest display and centred on the
/// island, which no resize of the window changes.
enum NotchStage {
    /// Generous fixed upper bound that comfortably contains every expanded
    /// island, quick-access gutter, and spring overshoot without allocating a
    /// full 4K/5K display offscreen texture on `host` and `backdrop`.
    private static let defaultMaxWidth: CGFloat = 1080
    private static let defaultMaxHeight: CGFloat = 680

    static func size(including size: CGSize) -> CGSize {
        let largest = NSScreen.screens.reduce(CGSize.zero) {
            CGSize(width: max($0.width, $1.frame.width), height: max($0.height, $1.frame.height))
        }
        let targetWidth = largest.width > 0 ? min(largest.width, defaultMaxWidth) : defaultMaxWidth
        let targetHeight = largest.height > 0 ? min(largest.height, defaultMaxHeight) : defaultMaxHeight
        return CGSize(width: max(size.width, targetWidth), height: max(size.height, targetHeight))
    }

    /// A stage of `stage` size centred on the top of `bounds`.
    static func frame(_ stage: CGSize, in bounds: CGRect) -> CGRect {
        CGRect(x: bounds.midX - stage.width / 2, y: bounds.minY, width: stage.width, height: stage.height)
    }
}

/// Nothing announces the window server's animated mode. An invisible two-point
/// window resized right before the island's own frame change tells whether the
/// server applies frames immediately: outside Mission Control the new size
/// reads back at once, inside it the previous size is still reported while the
/// server animates. Only a size change is applied synchronously, once the
/// layer tree is flushed; a move is deferred and would read back stale anywhere.
private final class NotchFrameProbe {
    private let window: NotchPanel
    private var grown = false

    init(collectionBehavior: NSWindow.CollectionBehavior) {
        window = NotchPanel(contentRect: CGRect(x: 0, y: 0, width: 2, height: 2),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.collectionBehavior = collectionBehavior
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
        content.wantsLayer = true
        window.contentView = content
    }

    /// AppKit aligns window bounds to pixels; sub-point differences are no change.
    static func matches(_ frame: CGRect, _ other: CGRect) -> Bool {
        abs(frame.minX - other.minX) <= 0.5 && abs(frame.minY - other.minY) <= 0.5
            && abs(frame.width - other.width) <= 0.5 && abs(frame.height - other.height) <= 0.5
    }

    /// On macOS 27 Mission Control and App Exposé cover the display with a
    /// WindowManager window at layer 19; Show Desktop uses layer 18 and keeps
    /// the island, and its own transition would read as animated. Earlier
    /// systems had Dock's overview window at layer 18. This is only a reason
    /// to run the frame probe, never a visibility decision by itself, and the
    /// size check leaves Stage Manager's strip out.
    static func overviewIsVisible(on screen: CGRect) -> Bool {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
                as? [[String: Any]] else { return false }
        return windows.contains { window in
            let owner = window[kCGWindowOwnerName as String] as? String
            let layer = window[kCGWindowLayer as String] as? Int
            if owner == "Dock" { return layer == 18 }
            guard owner == "WindowManager", layer == 19,
                  let bounds = window[kCGWindowBounds as String] as? [String: CGFloat] else { return false }
            return (bounds["Width"] ?? 0) >= screen.width - 1 && (bounds["Height"] ?? 0) >= screen.height - 1
        }
    }

    /// Keeps the probe on the island's display, below its menu bar so the
    /// space measurements never count it, at the island's own level.
    func attach(level: NSWindow.Level, screen: CGRect) {
        if window.level != level { window.level = level }
        let side: CGFloat = grown ? 40 : 2
        let frame = CGRect(x: screen.minX, y: screen.minY, width: side, height: side)
        if !Self.matches(frame, window.frame) { window.setFrame(frame, display: false) }
        if !window.isVisible { window.orderFrontRegardless() }
    }

    /// Whether a frame set on an on-screen window right now would be animated.
    /// Unknown geometry reads as immediate, keeping the ordinary resize, and so
    /// does a flush that could not commit: inside an AppKit layout pass or an
    /// explicit transaction the layer tree stays pending, the server still
    /// shows the old size, and that lag would pass for Mission Control on the
    /// desktop. The probe's presentation layer trails its model exactly then.
    /// The reading waits for the server to apply the flushed commit, up to a
    /// frame (5 ms median, 15 ms at the 90th percentile in the presentation
    /// checks); a direct window-server query waits just the same.
    func serverAnimatesFrames(level: NSWindow.Level, screen: CGRect) -> Bool {
        if !window.isVisible {
            // A panel created directly in hidden-until-hover mode has not
            // primed this probe. Give the server a settled initial frame.
            attach(level: level, screen: screen)
            window.contentView?.layoutSubtreeIfNeeded()
            CATransaction.flush()
        }
        grown.toggle()
        attach(level: level, screen: screen)
        window.contentView?.layoutSubtreeIfNeeded()
        CATransaction.flush()
        guard let layer = window.contentView?.layer, let committed = layer.presentation()?.bounds.size,
              abs(committed.width - layer.bounds.width) <= 0.5, abs(committed.height - layer.bounds.height) <= 0.5,
              window.windowNumber > 0,
              let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(window.windowNumber))
                            as? [[String: Any]])?.first,
              let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
              let width = bounds["Width"], let height = bounds["Height"] else { return false }
        return abs(width - window.frame.width) > 0.5 || abs(height - window.frame.height) > 0.5
    }

    func close() { window.orderOut(nil) }
}

final class NotchPanel: NSPanel {
    static let overlayCollectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle
    ]
    // Status items own the screen edge at their level, even when our view's
    // hit test includes it. Keep the island above them, below native menus.
    static let normalLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
    static let fullscreenLevel = NSWindow.Level.floating
    var acceptsKeyFocus = false
    var handleScroll: ((NSEvent) -> Bool)?
    var visibilityDidChange: (() -> Void)?
    override var canBecomeKey: Bool { acceptsKeyFocus }
    override var canBecomeMain: Bool { false }
    // Liquid Glass swaps to a flat, blurred stand-in in a window that looks
    // inactive, and a non-activating panel only looks active while it holds
    // key focus: an island opened by hover stayed dull until clicked. Like
    // the menu bar it hangs from, the island always looks active, without
    // taking the keyboard from the app in front. AppKit's own glass windows
    // answer this private question the same way.
    @objc func _hasActiveAppearanceIgnoringKeyFocus() -> Bool { true }
    // AppKit describes a non-activating panel as a system dialog, which tiling
    // window managers then track and list on whichever space is current; the
    // borderless overlays they leave alone are undescribed windows.
    override func accessibilitySubrole() -> NSAccessibility.Subrole? { .unknown }

    // Ordering out a window detaches its sheet without ever running the
    // sheet's completion, which would leave a dialog opened inside the island
    // waiting forever after a lock, sleep or teardown. End it first.
    override func orderOut(_ sender: Any?) {
        if let sheet = attachedSheet { endSheet(sheet, returnCode: .cancel) }
        super.orderOut(sender)
        visibilityDidChange?()
    }

    override func orderFrontRegardless() {
        super.orderFrontRegardless()
        visibilityDidChange?()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .scrollWheel,
           LevelScrollInput.handle(event) || handleScroll?(event) == true || HorizontalWheelScrolling.handle(event) { return }
        super.sendEvent(event)
    }
}

/// The notch keeps its existing masked canvas. A separate, transparent sibling
/// holds the drops, so both surfaces share one window, focus and capture policy.
private final class NotchQuickAccessContainer: NSView {
    let canvas: NotchCanvas
    let motion: NotchQuickAccessMotion
    let quickView: NSHostingView<AnyView>
    private(set) var hoverRects: [CGRect] = []
    private var hoverTrackingAreas: [NSTrackingArea] = []
    var hoverChanged: ((Bool) -> Void)?
    var gutter: CGFloat = 0 { didSet { needsLayout = true } }
    var bottomInset: CGFloat = 0 { didSet { needsLayout = true } }
    private var stage = CGSize.zero
#if VORSSAINT_DEVELOPMENT
    var nextProbeLayout: (() -> Void)?
#endif
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    init(canvas: NotchCanvas, content: (NotchQuickAccessMotion, NotchBackdropPresentation) -> AnyView) {
        self.canvas = canvas
        let motion = NotchQuickAccessMotion()
        self.motion = motion
        quickView = NSHostingView(rootView: content(motion, canvas.backdropPresentation))
        quickView.sizingOptions = []
        quickView.wantsLayer = true
        quickView.isHidden = true
        super.init(frame: canvas.frame)
        wantsLayer = true
        autoresizesSubviews = false
        addSubview(quickView)
        addSubview(canvas)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        updateFrames()
#if VORSSAINT_DEVELOPMENT
        let probe = nextProbeLayout
        nextProbeLayout = nil
        probe?()
#endif
    }

    func updateFrames() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let frame = CGRect(x: gutter, y: 0, width: max(0, bounds.width - gutter * 2), height: max(0, bounds.height - bottomInset))
        if canvas.frame != frame { canvas.frame = frame }
        stage = NotchStage.size(including: CGSize(width: max(stage.width, bounds.width), height: max(stage.height, bounds.height)))
        let stageFrame = NotchStage.frame(stage, in: bounds)
        if quickView.frame != stageFrame { quickView.frame = stageFrame }
        CATransaction.commit()
    }

    func setHoverRects(_ rects: [CGRect]) {
        guard rects != hoverRects else { return }
        hoverTrackingAreas.forEach(removeTrackingArea)
        hoverRects = rects
        hoverTrackingAreas = rects.filter { !$0.isEmpty && !$0.isNull }.map { rect in
            NSTrackingArea(rect: rect, options: [.mouseEnteredAndExited, .activeAlways, .enabledDuringMouseDrag], owner: self, userInfo: nil)
        }
        hoverTrackingAreas.forEach(addTrackingArea)
    }

    override func mouseEntered(with event: NSEvent) {
        if hoverTrackingAreas.contains(where: { event.trackingArea === $0 }) { hoverChanged?(true) }
        else { super.mouseEntered(with: event) }
    }

    override func mouseExited(with event: NSEvent) {
        if hoverTrackingAreas.contains(where: { event.trackingArea === $0 }) { hoverChanged?(false) }
        else { super.mouseExited(with: event) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard canvas.containsVisiblePoint(canvas.convert(local, from: self))
                || motion.contains(quickView.convert(local, from: self)) else { return nil }
        return super.hitTest(point)
    }
}

/// CADisplayLink retains its target; the weak forwarding object lets an ordered
/// out or destroyed canvas release its scheduler even mid-animation.
private final class NotchBackdropTick: NSObject {
    weak var canvas: NotchCanvas?
    init(canvas: NotchCanvas) { self.canvas = canvas }
    /// SwiftUI's drawing of what is set now reaches the screen the frame after
    /// the one being prepared, so the material aims one frame further.
    @objc func fire(_ sender: CADisplayLink) {
        canvas?.advanceBackdrop(to: sender.targetTimestamp + (sender.targetTimestamp - sender.timestamp))
    }
}

private final class NotchCanvas: NSView {
    private let host: NotchHostingView
    private let backdrop: NotchHostingView
    let backdropPresentation = NotchBackdropPresentation()
    /// The backdrop keeps one width, centred on the island, so resizing the
    /// reserved area never moves what SwiftUI drew. Sized with the canvas,
    /// the material stayed a frame at its old place when the window grew to
    /// open, cutting the island in half.
    private var stage = CGSize.zero
    private(set) var backdropDisplayLink: CADisplayLink?
    private lazy var backdropTick = NotchBackdropTick(canvas: self)
    private(set) var backdropTicks = 0
    private let activationButton = NotchActivationButton()
    private var activationRect = CGRect.zero
    private var hoverTrackingArea: NSTrackingArea?
    var hoverChanged: ((Bool) -> Void)?
    private let silhouette = CAShapeLayer()
    private let edge = CAShapeLayer()
    private let edgeMask = CALayer()
    private let activityHandoffShell = CAShapeLayer()
    /// Nil hangs the island from the top edge; a capsule floats this far inside it.
    private(set) var floatingGap: CGFloat?
    var minimumSurfaceWidth: CGFloat = 0
    var cameraProfileHeight: CGFloat?
    /// The size the silhouette's model path was drawn for.
    private var silhouetteSize = CGSize.zero
    private var outlineEnabled = false
    private var outlineColor = NSColor.white
    private let contentVisibility = CALayer()
    private var deckVisibility = NotchSpringChannel(1)
    private var deckVisibilityStarted: CFTimeInterval = 0
    private static let deckTranslationKey = "notch.deck.translation"
    private var dropActions: NotchFileDropActions?
    private var acceptingDrag = false
    private var contentSize: CGSize
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    init(content: AnyView, background: (NotchBackdropPresentation) -> AnyView, size: CGSize) {
        contentSize = size
        backdrop = NotchHostingView(rootView: background(backdropPresentation))
        backdrop.sizingOptions = []
        backdrop.wantsLayer = true
        backdrop.autoresizingMask = []
        host = NotchHostingView(rootView: content)
        host.sizingOptions = []
        host.wantsLayer = true
        host.autoresizingMask = []
        super.init(frame: CGRect(origin: .zero, size: size))
        autoresizesSubviews = false
        wantsLayer = true
        // The backdrop stays independent of the content fade and follows the
        // animated silhouette, keeping its glass lip visible while closing.
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        layer?.mask = silhouette
        addSubview(backdrop)
        addSubview(host)
        activityHandoffShell.fillColor = NSColor.black.cgColor
        activityHandoffShell.opacity = 0
        // Behind both the page and its material, above the clear canvas.
        layer?.insertSublayer(activityHandoffShell, at: 0)
        activationButton.isTransparent = true
        activationButton.isHidden = true
        activationButton.target = activationButton
        activationButton.action = #selector(NotchActivationButton.invoke)
        activationButton.setAccessibilityIdentifier("notch.activation")
        addSubview(activationButton)
        edge.fillColor = nil
        updateContrast()
        edge.zPosition = 2
        // The island hangs from the top of the screen, so its outline leaves
        // that side open instead of drawing a line along the screen's edge.
        edgeMask.backgroundColor = NSColor.black.cgColor
        edgeMask.frame = CGRect(x: -10_000, y: Self.outlineTopGap, width: 20_000, height: 20_000)
        edge.mask = edgeMask
        layer?.addSublayer(edge)
        contentVisibility.name = "notch.contentVisibility"
        contentVisibility.backgroundColor = NSColor.black.cgColor
        contentVisibility.opacity = 1
        host.layer?.mask = contentVisibility
        setContentSize(size)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func setContentSize(_ size: CGSize) {
        contentSize = size
        needsLayout = true
    }

    func setActivationArea(_ rect: CGRect, title: String, willPress: @escaping () -> Void, activate: @escaping () -> Void) {
        activationRect = rect
        activationButton.isHidden = rect.isEmpty
        activationButton.setAccessibilityLabel(title)
        activationButton.willPress = willPress
        activationButton.activate = activate
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    func updateContrast() {
        let increasedContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let color = (increasedContrast ? NSColor.white : outlineColor).withAlphaComponent(
            outlineEnabled ? (increasedContrast ? 0.85 : 0.65) : (increasedContrast ? 0.45 : 0)).cgColor
        let lineWidth: CGFloat = outlineEnabled ? NotchLayout.outlineWidth : 0.5
        let opacity: Float = outlineEnabled || contentSize.height > 64 ? 1 : 0
        guard edge.strokeColor != color || edge.lineWidth != lineWidth || edge.opacity != opacity else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        edge.strokeColor = color
        edge.lineWidth = lineWidth
        edge.opacity = opacity
        CATransaction.commit()
    }

    func setOutline(enabled: Bool, color: NSColor) {
        guard outlineEnabled != enabled || outlineColor != color else { return }
        outlineEnabled = enabled
        outlineColor = color
        updateContrast()
    }

    /// Switching between the capsule and the hanging outline redraws the
    /// resting island at once. A capsule's outline goes all the way round:
    /// it floats clear of the screen's edge.
    func setFloatingGap(_ gap: CGFloat?) {
        guard floatingGap != gap else { return }
        floatingGap = gap
        stopMotion()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        edgeMask.frame.origin.y = gap == nil ? Self.outlineTopGap : -10_000
        CATransaction.commit()
        backdropPresentation.floatingGap = gap ?? 0
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    /// The inner half of the widest outline stroke, left undrawn at the top.
    static let outlineTopGap: CGFloat = 1

    var outlineProbeOpacity: Float { edge.opacity }
    var outlineProbeWidth: CGFloat { edge.lineWidth }
    var outlineProbeTopOpen: Bool {
        guard let mask = edge.mask else { return false }
        return mask.frame.minY >= edge.lineWidth / 2 && mask.frame.minY <= Self.outlineTopGap
    }
    /// Nothing of the outline is masked, as around a floating capsule.
    var outlineProbeAllRound: Bool {
        guard let mask = edge.mask else { return true }
        return mask.frame.minY < -edge.lineWidth
    }

    func setFileDropActions(_ actions: NotchFileDropActions?) {
        let wasEnabled = dropActions != nil
        dropActions = actions
        guard wasEnabled != (actions != nil) else { return }
        unregisterDraggedTypes()
        if actions != nil { registerForDraggedTypes(ShelfService.tileDropTypes) }
        else { acceptingDrag = false }
    }

    func beginDrop(_ pasteboard: NSPasteboard, localSource: Bool) -> NSDragOperation {
        // In-app tile drags keep their own reorder/merge destinations. This
        // stable native view receives external drops while its content expands.
        acceptingDrag = !localSource && dropActions?.canAccept(pasteboard) == true
        if acceptingDrag { dropActions?.enter(pasteboard) }
        return acceptingDrag ? .copy : []
    }

    func finishDrop(_ pasteboard: NSPasteboard) -> Bool {
        guard acceptingDrag else { return false }
        defer { acceptingDrag = false; dropActions?.exit() }
        return dropActions?.accept(pasteboard) == true
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard containsVisiblePoint(convert(sender.draggingLocation, from: nil)) else {
            if acceptingDrag { acceptingDrag = false; dropActions?.exit() }
            return []
        }
        let operation = acceptingDrag ? .copy : beginDrop(sender.draggingPasteboard, localSource: sender.draggingSource != nil)
        if acceptingDrag, dropActions?.update?(convert(sender.draggingLocation, from: nil)) == false { return [] }
        return operation
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        acceptingDrag = false
        dropActions?.exit()
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard containsVisiblePoint(convert(sender.draggingLocation, from: nil)) else {
            acceptingDrag = false
            dropActions?.exit()
            return false
        }
        if acceptingDrag, dropActions?.update?(convert(sender.draggingLocation, from: nil)) == false {
            acceptingDrag = false
            dropActions?.exit()
            return false
        }
        return finishDrop(sender.draggingPasteboard)
    }

#if VORSSAINT_DEVELOPMENT
    var contentProbeTranslationY: CGFloat {
        let layer = host.layer?.presentation() ?? host.layer
        return (layer?.value(forKeyPath: "transform.translation.y") as? NSNumber)?.doubleValue ?? 0
    }
    var contentProbeOpacity: Float { contentVisibility.presentation()?.opacity ?? contentVisibility.opacity }
    var handoffShellProbeFrame: CGRect? {
        activityHandoffShell.opacity > 0 ? activityHandoffShell.path?.boundingBoxOfPath : nil
    }
    var contentProbeAnimating: Bool { contentVisibility.animation(forKey: "notch.opacity") != nil }
    var contentProbeAlpha: CGFloat { host.alphaValue }
    var contentProbeReplacing: Bool { host.layer?.animation(forKey: kCATransition) != nil }
    var contentProbeBlurred: Bool { host.layer?.filters?.isEmpty == false }
    var contentProbeGrowing: Bool { host.layer?.animation(forKey: Self.arrivalScaleKey) != nil }
    /// How far growing content's top centre has left the island's.
    var contentProbeGrowthDrift: CGFloat {
        guard let layer = host.layer, let transform = layer.presentation()?.transform else { return 0 }
        let anchor = CGPoint(x: layer.anchorPoint.x * layer.bounds.width, y: layer.anchorPoint.y * layer.bounds.height)
        let top = CGPoint(x: layer.bounds.midX, y: layer.contentsAreFlipped() ? layer.bounds.minY : layer.bounds.maxY)
        let x = (top.x - anchor.x) * transform.m11 + (top.y - anchor.y) * transform.m21 + transform.m41 + anchor.x
        let y = (top.x - anchor.x) * transform.m12 + (top.y - anchor.y) * transform.m22 + transform.m42 + anchor.y
        return hypot(x - top.x, y - top.y)
    }
    var backdropProbeFrame: CGRect { backdropPresentation.contour.boundingRect }
    var backdropProbeFollowsSilhouette: Bool {
        visiblePath.map { backdropPresentation.contour == backdropContour($0) } ?? false
    }
    var backdropProbeIndependent: Bool {
        host.layer?.mask === contentVisibility && backdrop.layer?.mask == nil
            && (backdrop.layer?.presentation()?.opacity ?? backdrop.layer?.opacity) == 1
    }
#endif

    var hostedSize: CGSize { host.frame.size }
    var contentTopInWindow: CGPoint { host.convert(.zero, to: nil) }

    private static let motionKey = "notch.resize"
    private static let departureKey = "notchDeparture"
    private var contentDepartureEndsAt: CFTimeInterval = 0
    var remainingContentDepartureTime: CFTimeInterval {
        departsContent ? max(0, contentDepartureEndsAt - CACurrentMediaTime()) : 0
    }
    var departsContent: Bool {
        contentVisibility.animation(forKey: "notch.opacity")?.value(forKey: Self.departureKey) as? Bool == true
    }
    /// A resting silhouette shows its model path. Until that path is
    /// committed, the presentation layer still describes the previous one,
    /// and a resize starting there would replay a size already left.
    var visiblePath: CGPath? {
        guard silhouette.animation(forKey: Self.motionKey) != nil else { return silhouette.path.map(inCanvas) }
        return (silhouette.presentation()?.path ?? silhouette.path).map(inCanvas)
    }

    /// A mask path in the canvas's coordinates.
    private func inCanvas(_ path: CGPath) -> CGPath {
        var offset = CGAffineTransform(translationX: silhouette.frame.minX, y: 0)
        return path.copy(using: &offset) ?? path
    }

    /// The island's size as drawn, from the top edge: a floating capsule
    /// still counts the menu bar around it, as its window and hover do.
    func surfaceSize(of path: CGPath) -> CGSize {
        let box = path.boundingBoxOfPath
        guard !box.isNull else { return .zero }
        if let floatingGap { return NotchLayout.capsuleSurface(ofBody: box, gap: floatingGap) }
        return CGSize(width: box.width, height: max(0, box.maxY))
    }

    /// At rest, exactly the size the silhouette was drawn for.
    var visibleSize: CGSize? {
        guard let path = visiblePath else { return nil }
        guard silhouette.animation(forKey: Self.motionKey) != nil else { return silhouetteSize }
        return surfaceSize(of: path)
    }

    func containsVisiblePoint(_ point: CGPoint) -> Bool {
        if backdropPresentation.separatesPills {
            return CGRect(x: islandX(contentSize), y: 0, width: contentSize.width, height: contentSize.height).contains(point)
        }
        return contains(point, in: visiblePath)
    }

    /// The model path already describes the size a resize is heading to.
    func containsDestinationPoint(_ point: CGPoint) -> Bool {
        if backdropPresentation.separatesPills { return containsVisiblePoint(point) }
        return contains(point, in: silhouette.path.map(inCanvas))
    }

    private func contains(_ point: CGPoint, in path: CGPath?) -> Bool {
        guard let path else { return false }
        if path.contains(point) { return true }
        // The menu bar above a capsule is still the island's, as the top edge
        // of a hanging one is: a click at the screen's edge opens it.
        guard floatingGap != nil else { return false }
        let box = path.boundingBoxOfPath
        guard !box.isNull, box.width > 0, point.x >= box.minX, point.x <= box.maxX else { return false }
        return point.y >= 0 && point.y <= box.minY
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard containsVisiblePoint(convert(point, from: superview)) else { return nil }
        return super.hitTest(point)
    }

    override func mouseEntered(with event: NSEvent) {
        if event.trackingArea === hoverTrackingArea { hoverChanged?(true) }
        else { super.mouseEntered(with: event) }
    }

    override func mouseExited(with event: NSEvent) {
        if event.trackingArea === hoverTrackingArea { hoverChanged?(false) }
        else { super.mouseExited(with: event) }
    }

    /// Where the island of a size starts in this canvas, from the window host.
    var islandMinX: ((CGSize) -> CGFloat?)?
    /// The display's centre in this canvas: the stages hang from this fixed
    /// point, so no size of the island or of its window moves them.
    var stageCentreX: (() -> CGFloat?)?

    private func islandX(_ size: CGSize) -> CGFloat {
        islandMinX?(size) ?? (bounds.width - size.width) / 2
    }

    /// The island's silhouette at `size`, at its place in the reserved area,
    /// in the mask layer's own coordinates.
    func silhouettePath(for size: CGSize) -> CGPath {
        let size = CGSize(width: max(size.width, minimumSurfaceWidth), height: size.height)
        var translation = CGAffineTransform(translationX: islandX(size) - silhouette.frame.minX, y: 0)
        let path = NotchShape(attached: true, radius: NotchLayout.surfaceRadius(height: cameraProfileHeight ?? size.height),
                              floatingGap: floatingGap, profileHeight: cameraProfileHeight,
                              minimumBodyWidth: cameraProfileHeight == nil ? 0 : minimumSurfaceWidth)
            .path(in: CGRect(origin: .zero, size: size)).cgPath
        return path.copy(using: &translation) ?? path
    }

    /// The resize the silhouette is running, to draw the material for the
    /// frame about to be shown rather than the one already on screen, and to
    /// preserve real spring velocity across mid-flight reversals.
    private var motionTimeline: (begin: CFTimeInterval, from: CGSize, to: CGSize, level: Bool,
                                 channels: (width: NotchSpringChannel, height: NotchSpringChannel)?)?
    var motionProbeStart: CGSize? { motionTimeline?.from }

    /// Returns momentum-preserving spring channels when reversing an active
    /// spring motion; returns nil when starting from rest.
    func retargetChannels(to target: CGSize, fallbackStart: CGSize) -> (width: NotchSpringChannel, height: NotchSpringChannel)? {
        guard silhouette.animation(forKey: Self.motionKey) != nil,
              let timeline = motionTimeline, !timeline.level,
              var channels = timeline.channels else { return nil }
        let elapsed = max(0, CACurrentMediaTime() - timeline.begin)
        let currentW = max(0, channels.width.sample(at: elapsed).value)
        let currentH = max(0, channels.height.sample(at: elapsed).value)
        // Guard against stale channels if geometry changed externally.
        guard abs(currentW - fallbackStart.width) < 40, abs(currentH - fallbackStart.height) < 40 else { return nil }
        channels.width.retarget(target.width, at: elapsed, spring: NotchMotion.spring(from: currentW, to: target.width, width: true))
        channels.height.retarget(target.height, at: elapsed, spring: NotchMotion.spring(from: currentH, to: target.height, width: false))
        return channels
    }

    func animate(_ animation: CAAnimation, from: CGPath?, motion: (from: CGSize, to: CGSize)? = nil,
                 levelMotion: Bool = false, channels: (width: NotchSpringChannel, height: NotchSpringChannel)? = nil) {
        motionStart = nil
        let mediaBegin = animation.beginTime > 0 ? animation.beginTime : CACurrentMediaTime()
        motionTimeline = motion.map { (mediaBegin, $0.from, $0.to, levelMotion, channels) }
        silhouette.path = silhouettePath(for: contentSize)
        silhouetteSize = contentSize
        edge.path = silhouette.path
        if animation.beginTime > 0 {
            animation.beginTime = silhouette.convertTime(mediaBegin, from: nil)
        }
        silhouette.add(animation, forKey: Self.motionKey)
        if let from { setBackdropContour(inCanvas(from)) }
        // Only run the 120Hz SwiftUI backdrop display link when glass or
        // translucency is active. Solid black is GPU-composited directly by
        // the canvas layer + CAShapeLayer mask with zero main-thread frames.
        if usesGlass {
            let link = displayLink(target: backdropTick, selector: #selector(NotchBackdropTick.fire(_:)))
            backdropDisplayLink = link
            link.add(to: .main, forMode: .common)
        }
        if let borderAnimation = animation.copy() as? CAAnimation {
            borderAnimation.delegate = nil
            if animation.beginTime > 0 {
                borderAnimation.beginTime = edge.convertTime(mediaBegin, from: nil)
            }
            edge.add(borderAnimation, forKey: Self.motionKey)
        }
    }
    func stopMotion() {
        motionTimeline = nil
        silhouette.removeAnimation(forKey: Self.motionKey)
        edge.removeAnimation(forKey: Self.motionKey)
        backdropDisplayLink?.invalidate()
        backdropDisplayLink = nil
    }

    var usesGlass: Bool { backdropPresentation.usesGlass }

    func setUsesGlass(_ enabled: Bool) {
        guard usesGlass != enabled else { return }
        backdropPresentation.usesGlass = enabled
        updateCanvasBlack()
    }

    func setSeparatesPills(_ enabled: Bool) {
        guard backdropPresentation.separatesPills != enabled else { return }
        backdropPresentation.separatesPills = enabled
        // An expanded central card must not clip the small side capsules
        // against the corners of one enclosing silhouette.
        layer?.mask = enabled ? nil : silhouette
        updateCanvasBlack()
    }

    func showActivityHandoffShell(from startSize: CGSize? = nil, fadesOut: Bool = false) {
        activityHandoffShell.removeAllAnimations()
        activityHandoffShell.frame = silhouette.frame
        let finalPath = silhouettePath(for: contentSize)
        activityHandoffShell.path = finalPath
        activityHandoffShell.opacity = fadesOut ? 0 : 1
        if let startSize, startSize != contentSize,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let motion = NotchMotion.frames(from: startSize, to: contentSize)
            let now = activityHandoffShell.convertTime(CACurrentMediaTime(), from: nil)
            let morph = CAKeyframeAnimation(keyPath: "path")
            morph.values = motion.sizes.map(silhouettePath)
            morph.keyTimes = motion.keyTimes.map { NSNumber(value: $0) }
            morph.calculationMode = .linear
            morph.duration = motion.duration
            morph.beginTime = now
            morph.fillMode = .backwards
            activityHandoffShell.add(morph, forKey: "handoff.morph")
            if fadesOut {
                let fade = CAKeyframeAnimation(keyPath: "opacity")
                fade.values = [1.0, 1.0, 0.0]
                fade.keyTimes = [0.0, 0.55, 1.0]
                fade.duration = motion.duration
                fade.beginTime = now
                fade.fillMode = .both
                activityHandoffShell.add(fade, forKey: "handoff.fadeOut")
            }
        } else if !fadesOut {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.22
            fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
            activityHandoffShell.add(fade, forKey: "handoff")
        }
    }

    func removeActivityHandoffShell() {
        activityHandoffShell.removeAllAnimations()
        activityHandoffShell.opacity = 0
    }

    /// The island's black is also the canvas's own fill, not only the
    /// SwiftUI backdrop's, which reaches the screen a frame late whenever it
    /// changes: left to the backdrop alone, the island could vanish for a
    /// frame as it began to open or settled after closing. Under glass the
    /// fill gives way as the backdrop's resting black does.
    func updateCanvasBlack() {
        let alpha: CGFloat = backdropPresentation.separatesPills ? 0
            : usesGlass ? CGFloat(backdropPresentation.restingBlack) : 1
        let color = NSColor.black.withAlphaComponent(alpha).cgColor
        guard layer?.backgroundColor != color else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = color
        CATransaction.commit()
    }

    /// SwiftUI draws the material a frame after it is told, while the mask
    /// moves in step with the screen. Following the frame on screen, the
    /// material trailed the opening island by a frame, and its clear lower
    /// glass showed without the dark gradient meant to cover it.
    fileprivate func advanceBackdrop(to target: CFTimeInterval) {
        backdropTicks += 1
        guard let timeline = motionTimeline else { synchronizeBackdrop(); return }
        let time = max(0, target - timeline.begin)
        let size: CGSize
        if timeline.level {
            size = NotchLevelMotion.size(at: time, from: timeline.from, to: timeline.to)
        } else if let channels = timeline.channels {
            size = CGSize(width: max(0, channels.width.sample(at: time).value),
                          height: max(0, channels.height.sample(at: time).value))
        } else {
            size = NotchMotion.size(at: time, from: timeline.from, to: timeline.to)
        }
        setBackdropContour(inCanvas(silhouettePath(for: size)))
    }

    /// The size shown while a resize is being prepared, before its motion.
    var motionStart: CGSize?

    fileprivate func synchronizeBackdrop() {
        // Immediately use the final model path after stopping the scheduler;
        // the presentation layer can still describe the preceding frame until
        // Core Animation commits this transaction.
        let animating = backdropDisplayLink != nil || silhouette.animation(forKey: Self.motionKey) != nil
        let path = animating ? visiblePath : silhouette.path.map(inCanvas)
        if let path { setBackdropContour(path) }
    }

    /// A canvas path in the backdrop's own coordinates.
    private func backdropContour(_ path: CGPath) -> Path {
        var offset = CGAffineTransform(translationX: -backdrop.frame.minX, y: 0)
        return Path(path.copy(using: &offset) ?? path)
    }

    private func setBackdropContour(_ path: CGPath) {
        let contour = backdropContour(path)
        guard backdropPresentation.contour != contour else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { backdropPresentation.contour = contour }
        updateCanvasBlack()
    }

    deinit { backdropDisplayLink?.invalidate() }

    private(set) var contentTransitionCount = 0

    func transitionContent(_ kind: NotchContentTransition, shapeSnaps: Bool = false,
                           animatesArrival: Bool = true, revealsHidden: Bool = false, replacementDuration: CFTimeInterval = 0.18,
                           synchronizedMediaBegin: CFTimeInterval? = nil) {
        guard kind != .none else { return }
        contentTransitionCount += 1
        let wasDeparting = departsContent
        let currentOpacity = contentVisibility.presentation()?.opacity ?? contentVisibility.opacity
        let presentedArrival = self.presentedArrival
        contentVisibility.removeAnimation(forKey: "notch.opacity")
        host.layer?.removeAnimation(forKey: kCATransition)
        endArrival()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if !backdropPresentation.separatesPills {
            deckVisibility = NotchSpringChannel(1)
            deckVisibilityStarted = CACurrentMediaTime()
            host.layer?.removeAnimation(forKey: Self.deckTranslationKey)
            host.layer?.setValue(0, forKeyPath: "transform.translation.y")
        }
        if backdropPresentation.separatesPills,
           kind == .depart || revealsHidden || (wasDeparting && (kind == .reveal || kind == .replace)) {
            animateDeckVisibility(visible: kind != .depart, revealsHidden: revealsHidden)
        } else if floatingGap != nil, kind == .reveal {
            // Floating pills already move with their contour. Start their
            // content immediately; the camera layout's delayed blur/scale
            // makes a hover feel like a second, stalled opening.
            contentVisibility.opacity = 1
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = revealsHidden ? 0 : currentOpacity
            fade.toValue = 1
            fade.duration = revealsHidden ? 0.18 : 0.14
            fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
            contentVisibility.add(fade, forKey: "notch.opacity")
        } else if kind == .replace {
            contentVisibility.opacity = 1
            if currentOpacity < 0.999 {
                // An interrupted reveal/departure already supplies the fade.
                // Snapshotting that translucent frame creates a second ghost
                // while snapping the mask to opaque flashes the incoming page.
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = currentOpacity
                fade.toValue = 1
                fade.duration = replacementDuration
                fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
                contentVisibility.add(fade, forKey: "notch.opacity")
            } else {
                let transition = CATransition()
                transition.type = .fade
                transition.duration = replacementDuration
                transition.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
                host.layer?.add(transition, forKey: kCATransition)
            }
        } else {
            // Mask only the content pixels. A black overlay would obscure the
            // glass; alphaValue would remove the hosting view's AX/hit frame.
            let animation = CAKeyframeAnimation(keyPath: "opacity")
            let start: Float = kind == .dismiss || currentOpacity == 1 ? 0 : currentOpacity
            // Smooth, unhurried arrival matching the silhouette's spring travel.
            let keyTimes: [NSNumber] = kind == .dismiss ? [0, 0.42, 1] : shapeSnaps ? [0, 0.22, 1] : [0, 0.20, 1]
            let duration: CFTimeInterval = kind == .dismiss ? 0.34 * NotchMotion.durationScale
                : shapeSnaps ? 0.20 : 0.42 * NotchMotion.durationScale
            animation.values = [start, start, 1]
            animation.keyTimes = keyTimes
            animation.duration = duration
            animation.calculationMode = .linear
            animation.timingFunctions = [CAMediaTimingFunction(name: .linear),
                                         CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)]
            if !animatesArrival, kind != .depart {
                // The mask reveals the row as it moves. A separate wait here
                // makes the meter appear only after the island has unfolded.
                animation.values = [start, 1]
                animation.keyTimes = [0, 1]
                animation.duration = 0.22
                animation.timingFunctions = [CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)]
            }
            if kind == .depart {
                // Departing content glides inward with the shrinking silhouette
                // and stays hidden until the view swaps in the resting strip.
                animation.values = [currentOpacity, 0]
                animation.keyTimes = [0, 1]
                animation.duration = 0.19
                contentDepartureEndsAt = CACurrentMediaTime() + animation.duration
                // Let the shape start closing around the outgoing row before
                // it fades; an ease-out erased it in the first few frames.
                animation.timingFunctions = [CAMediaTimingFunction(name: .easeIn)]
                animation.fillMode = .forwards
                animation.isRemovedOnCompletion = false
                animation.setValue(true, forKey: Self.departureKey)
            }
            contentVisibility.opacity = 1
            if let mediaBegin = synchronizedMediaBegin {
                animation.beginTime = contentVisibility.convertTime(mediaBegin, from: nil)
                animation.fillMode = kind == .depart ? .both : .backwards
            }
            contentVisibility.add(animation, forKey: "notch.opacity")
            // A fade is not motion; a shape that snaps into place brings no
            // blur or growth, and departing content only leaves.
            if !shapeSnaps, kind != .depart, animatesArrival {
                beginArrival(opening: kind == .reveal, keyTimes: keyTimes, duration: duration,
                             resuming: start > 0 ? presentedArrival ?? (blur: 0, scale: 1) : nil,
                             synchronizedMediaBegin: synchronizedMediaBegin)
            }
        }
        CATransaction.commit()
    }

    /// A split deck keeps its separate silhouettes during Space changes.
    /// Fade and vertical travel sample one spring on the compositor, retaining
    /// momentum on a reversal instead of stacking blur and snapshot fades.
    private func animateDeckVisibility(visible: Bool, revealsHidden: Bool) {
        guard let layer = host.layer else { return }
        let now = CACurrentMediaTime()
        if revealsHidden && deckVisibility.target != 0 { deckVisibility = NotchSpringChannel(0) }
        deckVisibility.retarget(visible ? 1 : 0, at: max(0, now - deckVisibilityStarted),
            spring: visible ? NotchMotion.growingHeight : NotchMotion.shrinkingHeight)
        deckVisibilityStarted = now
        let duration = max(1.0 / 120, deckVisibility.settlingTime)
        let count = max(1, Int(ceil(duration * 120)))
        let times = (0...count).map { Double($0) / Double(count) }
        let values = times.map { $0 == 1 ? deckVisibility.target : deckVisibility.sample(at: $0 * duration).value }
        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = values.map { NSNumber(value: Double(min(1, max(0, $0)))) }
        opacity.keyTimes = times.map { NSNumber(value: $0) }
        opacity.duration = duration
        opacity.beginTime = contentVisibility.convertTime(now, from: nil)
        opacity.calculationMode = .linear
        contentVisibility.opacity = visible ? 1 : 0
        if !visible {
            contentDepartureEndsAt = now + duration
            opacity.fillMode = .forwards
            opacity.isRemovedOnCompletion = false
            opacity.setValue(true, forKey: Self.departureKey)
        }
        contentVisibility.add(opacity, forKey: "notch.opacity")
        let travel = max(1, backdropPresentation.stripHeight / 2) * (layer.contentsAreFlipped() ? -1 : 1)
        let movement = CAKeyframeAnimation(keyPath: "transform.translation.y")
        movement.values = values.map { NSNumber(value: Double((1 - $0) * travel)) }
        movement.keyTimes = opacity.keyTimes
        movement.duration = duration
        movement.beginTime = layer.convertTime(now, from: nil)
        movement.calculationMode = .linear
        layer.setValue(visible ? 0 : travel, forKeyPath: "transform.translation.y")
        layer.add(movement, forKey: Self.deckTranslationKey)
    }

    func finishDeparture() {
        guard departsContent else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if backdropPresentation.separatesPills {
            // The departure owns both opacity and vertical travel. Returning
            // only opacity leaves a transparent model and an offset surface.
            animateDeckVisibility(visible: true, revealsHidden: false)
            CATransaction.commit()
            return
        }
        contentVisibility.opacity = 1
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = 0
        animation.toValue = 1
        animation.beginTime = CACurrentMediaTime() + 0.02
        animation.fillMode = .backwards
        animation.duration = 0.22
        animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
        contentVisibility.removeAnimation(forKey: "notch.opacity")
        contentVisibility.add(animation, forKey: "notch.opacity")
        CATransaction.commit()
    }

    func restoreContent() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentVisibility.removeAnimation(forKey: "notch.opacity")
        contentVisibility.opacity = 1
        deckVisibility = NotchSpringChannel(1)
        deckVisibilityStarted = CACurrentMediaTime()
        host.layer?.removeAnimation(forKey: Self.deckTranslationKey)
        host.layer?.setValue(0, forKeyPath: "transform.translation.y")
        host.layer?.removeAnimation(forKey: kCATransition)
        CATransaction.commit()
        endArrival()
    }

    /// Content arrives out of focus, and an opening page a little small, and
    /// both settle with the island, as the phone's island brings its content in.
    private struct Arrival {
        let begin: CFTimeInterval
        let duration: CFTimeInterval
        let scale: CGFloat
        /// The hosting layer's width the growth was centred for.
        var width: CGFloat = 0
    }

    private static let arrivalBlurName = "notchArrival"
    private static let arrivalBlurKey = "notch.arrival.blur"
    private static let arrivalScaleKey = "notch.arrival.scale"
    private var arrival: Arrival?
    private var arrivalGeneration = 0

    /// Core Animation's own blur, which the window server renders with the
    /// rest of the island; a Core Image filter would need the hosting view's
    /// whole layer tree rendered in this process. Without it, content only
    /// fades and grows in.
    private static func makeArrivalBlur() -> NSObject? {
        let make = NSSelectorFromString("filterWithType:")
        guard let type = NSClassFromString("CAFilter") as? NSObject.Type, type.responds(to: make),
              let filter = type.perform(make, with: "gaussianBlur")?.takeUnretainedValue() as? NSObject else { return nil }
        filter.setValue(arrivalBlurName, forKey: "name")
        filter.setValue(0, forKey: "inputRadius")
        return filter
    }

    /// The blur and growth on screen while content is still arriving.
    private var presentedArrival: (blur: CGFloat, scale: CGFloat)? {
        guard arrival != nil || host.layer?.animation(forKey: Self.arrivalBlurKey) != nil,
              let presentation = host.layer?.presentation() else { return nil }
        let blur = presentation.value(forKeyPath: "filters.\(Self.arrivalBlurName).inputRadius") as? NSNumber
        return (CGFloat(blur?.doubleValue ?? 0), presentation.transform.m11)
    }

    private func beginArrival(opening: Bool, keyTimes: [NSNumber], duration: CFTimeInterval,
                              resuming: (blur: CGFloat, scale: CGFloat)?,
                              synchronizedMediaBegin: CFTimeInterval? = nil) {
        guard let layer = host.layer else { return }
        arrivalGeneration += 1
        let generation = arrivalGeneration
        let mediaBegin = synchronizedMediaBegin ?? CACurrentMediaTime()
        let begin = layer.convertTime(mediaBegin, from: nil)
        // Skip the expensive Gaussian blur render pass when shrinking/dismissing:
        // closing content is already hidden under the mask fade and stays
        // butter-smooth at 120Hz without an offscreen blur pass.
        let radius = opening ? (resuming?.blur ?? 6.5) : 0
        if radius > 0, let filter = Self.makeArrivalBlur() {
            layer.filters = [filter]
            let blur = CAKeyframeAnimation(keyPath: "filters.\(Self.arrivalBlurName).inputRadius")
            blur.values = [radius, radius * 0.42, 0]
            blur.keyTimes = keyTimes
            blur.timingFunctions = [CAMediaTimingFunction(name: .linear),
                                    CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)]
            blur.beginTime = begin
            blur.fillMode = .backwards
            blur.duration = duration
            layer.add(blur, forKey: Self.arrivalBlurKey)
        }
        let scale = resuming?.scale ?? (opening ? 0.92 : 1)
        if scale != 1 {
            arrival = Arrival(begin: begin, duration: duration, scale: scale)
            installArrivalScale()
        }
        // A filter left in place, even at no radius, keeps an extra render pass.
        let cleanupDelay = max(0, (mediaBegin - CACurrentMediaTime())) + duration
        DispatchQueue.main.asyncAfter(deadline: .now() + cleanupDelay) { [weak self] in
            guard let self, self.arrivalGeneration == generation else { return }
            self.endArrival()
        }
    }

    /// Content grows from the island's top centre, which moves within the
    /// hosting layer whenever the reserved area changes width, so the
    /// growth is centred again for each width.
    private func installArrivalScale() {
        guard var arrival, let layer = host.layer,
              layer.convertTime(CACurrentMediaTime(), from: nil) < arrival.begin + arrival.duration else { return }
        arrival.width = layer.bounds.width
        self.arrival = arrival
        let growth = CABasicAnimation(keyPath: "transform")
        growth.fromValue = NSValue(caTransform3D: arrivalTransform(scale: arrival.scale, in: layer))
        growth.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        growth.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)
        growth.beginTime = arrival.begin
        growth.fillMode = .backwards
        growth.duration = arrival.duration
        layer.add(growth, forKey: Self.arrivalScaleKey)
    }

    private func arrivalTransform(scale: CGFloat, in layer: CALayer) -> CATransform3D {
        let anchor = CGPoint(x: layer.anchorPoint.x * layer.bounds.width, y: layer.anchorPoint.y * layer.bounds.height)
        let top = layer.contentsAreFlipped() ? layer.bounds.minY : layer.bounds.maxY
        let offset = CGPoint(x: layer.bounds.midX - anchor.x, y: top - anchor.y)
        let transform = CATransform3DScale(CATransform3DMakeTranslation(offset.x, offset.y, 0), scale, scale, 1)
        return CATransform3DTranslate(transform, -offset.x, -offset.y, 0)
    }

    private func endArrival() {
        arrivalGeneration += 1
        arrival = nil
        guard let layer = host.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: Self.arrivalBlurKey)
        layer.removeAnimation(forKey: Self.arrivalScaleKey)
        if layer.filters?.isEmpty == false { layer.filters = nil }
        CATransaction.commit()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        updateGeometry()
    }

    func updateGeometry() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stage = NotchStage.size(including: CGSize(width: max(stage.width, bounds.width), height: max(stage.height, bounds.height)))
        let centre = stageCentreX?() ?? bounds.midX
        // The mask keeps the stage's size too: resized with the window, it was
        // drawn anew for the new bounds and could come up empty for the frame
        // the window changed, hiding the whole island as it began to open.
        let maskFrame = CGRect(x: centre - stage.width / 2, y: 0, width: stage.width, height: stage.height)
        if silhouette.frame != maskFrame {
            silhouette.frame = maskFrame
            edge.frame = maskFrame
        }
        silhouetteSize = motionStart ?? contentSize
        silhouette.path = silhouettePath(for: silhouetteSize)
        edge.path = silhouette.path
        if activityHandoffShell.opacity > 0 {
            activityHandoffShell.frame = silhouette.frame
            activityHandoffShell.path = silhouettePath(for: contentSize)
        }
        updateContrast()
        // Keep foreground layout fixed inside the reserved reveal area. Only
        // the separate backdrop's contour changes on animation frames.
        var hostFrame = NotchStage.frame(stage, in: bounds)
        hostFrame.origin.x = centre - stage.width / 2
        if host.frame != hostFrame { host.frame = hostFrame }
        contentVisibility.frame = host.bounds
        if let arrival, arrival.width != host.layer?.bounds.width { installArrivalScale() }
        var backdropFrame = NotchStage.frame(stage, in: bounds)
        backdropFrame.origin.x = hostFrame.minX
        if backdrop.frame != backdropFrame { backdrop.frame = backdropFrame }
        synchronizeBackdrop()
        activationButton.frame = activationRect.offsetBy(dx: islandX(contentSize), dy: 0)
        let hoverRect = CGRect(x: islandX(contentSize), y: 0, width: contentSize.width, height: contentSize.height)
        if hoverTrackingArea?.rect != hoverRect {
            if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
            let area = NSTrackingArea(rect: hoverRect, options: [.mouseEnteredAndExited, .activeAlways, .enabledDuringMouseDrag], owner: self, userInfo: nil)
            hoverTrackingArea = area
            addTrackingArea(area)
        }
        CATransaction.commit()
    }
}

final class NotchActivationButton: NSButton {
    var willPress: (() -> Void)?
    var activate: (() -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    // With Keyboard navigation on, a click would focus the button, and macOS
    // draws its focus ring around the camera it sits behind.
    override var acceptsFirstResponder: Bool { false }
    override func mouseDown(with event: NSEvent) {
        willPress?()
        super.mouseDown(with: event)
    }
    @objc func invoke() { activate?() }
}

private final class NotchHostingView: NSHostingView<AnyView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
