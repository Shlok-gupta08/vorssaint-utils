// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import SwiftUI

/// Fine trackpad movement accumulates into percentage points. Momentum is
/// consumed without changing hardware after the user's fingers leave the pad.
struct LevelScrollDelta {
    private var pending = 0.0
    private var lastTimestamp: TimeInterval?

    mutating func next(value: Double, range: ClosedRange<Double>, x: Double, y: Double,
                       precise: Bool, inverted: Bool, timestamp: TimeInterval,
                       began: Bool, ended: Bool, momentum: Bool) -> Double? {
        if began || lastTimestamp.map({ timestamp - $0 > 0.3 || timestamp < $0 }) == true { pending = 0 }
        lastTimestamp = timestamp
        guard !momentum, x.isFinite, y.isFinite, value.isFinite,
              range.lowerBound.isFinite, range.upperBound.isFinite else { pending = 0; return nil }
        let delta = abs(y) >= abs(x) ? y : x
        pending = max(-10, min(10, pending + delta * (inverted ? -1 : 1) * (precise ? 0.2 : 2)))
        let steps = (pending + (pending >= 0 ? 1e-9 : -1e-9)).rounded(.towardZero)
        pending -= steps
        if ended { pending = 0 }
        guard steps != 0 else { return nil }
        let next = min(range.upperBound, max(range.lowerBound, value + steps * 0.01))
        return next == value ? nil : next
    }
}

/// Reuses the app's existing local scroll dispatch. Regions are weakly held;
/// there is no additional event tap, monitor, timer or background polling.
final class LevelScrollTarget: NSObject {
    weak var view: NSView?
    var read: () -> Double = { 0 }
    var write: (Double) -> Void = { _ in }
    var range: ClosedRange<Double> = 0...1
    var enabled = true
    var roundedTrack = false
    var hitBounds: (NSView) -> CGRect = { $0.bounds }
    var onEditingChanged: ((Bool) -> Void)?
    var delta = LevelScrollDelta()
}

enum LevelScrollInput {
    private static let targets = NSHashTable<LevelScrollTarget>.weakObjects()
    static func register(_ target: LevelScrollTarget) { targets.add(target) }
    static func unregister(_ target: LevelScrollTarget) { targets.remove(target) }

    static func handle(_ event: NSEvent) -> Bool {
        guard event.type == .scrollWheel, let window = event.window,
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return false }
        return handle(event, in: window, at: event.locationInWindow)
    }
    static func handle(_ event: NSEvent, in window: NSWindow, at point: CGPoint) -> Bool {
        guard window.isVisible else { return false }
        for target in targets.allObjects where target.enabled {
            guard let view = target.view, view.window === window, !view.isHiddenOrHasHiddenAncestor,
                  (view as? NSControl)?.isEnabled != false else { continue }
            let local = view.convert(point, from: nil)
            let track = target.hitBounds(view)
            guard track.intersection(view.visibleRect).contains(local) else { continue }
            if target.roundedTrack {
                let radius = min(track.width, track.height) / 2
                guard NSBezierPath(roundedRect: track, xRadius: radius, yRadius: radius).contains(local) else { continue }
            }
            if let next = target.delta.next(value: target.read(), range: target.range,
                x: Double(event.scrollingDeltaX), y: Double(event.scrollingDeltaY),
                precise: event.hasPreciseScrollingDeltas, inverted: event.isDirectionInvertedFromDevice,
                timestamp: event.timestamp, began: event.phase.contains(.began),
                ended: !event.phase.intersection([.ended, .cancelled]).isEmpty, momentum: !event.momentumPhase.isEmpty) {
                target.onEditingChanged?(true)
                target.write(next)
                target.onEditingChanged?(false)
            }
            return true
        }
        return false
    }
}

/// Custom SwiftUI controls use a region constrained to their exact layout size.
/// Native island sliders register their actual NSSliderCell track instead.
final class LevelScrollRegion: NSView {
    let target = LevelScrollTarget()
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { target.view = self; LevelScrollInput.register(target) }
        else { LevelScrollInput.unregister(target); target.delta = LevelScrollDelta() }
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct LevelScrollRegionView: NSViewRepresentable {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let enabled: Bool
    let onEditingChanged: ((Bool) -> Void)?
    func makeNSView(context: Context) -> LevelScrollRegion { LevelScrollRegion() }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LevelScrollRegion, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
    }
    func updateNSView(_ view: LevelScrollRegion, context: Context) {
        view.target.read = { value }; view.target.write = { value = $0 }
        view.target.range = range; view.target.enabled = enabled && context.environment.isEnabled
        view.target.onEditingChanged = onEditingChanged
    }
}

extension View {
    func scrollAdjustableLevel(value: Binding<Double>, in range: ClosedRange<Double> = 0...1,
                               enabled: Bool = true, onEditingChanged: ((Bool) -> Void)? = nil) -> some View {
        background {
            GeometryReader { geometry in
                LevelScrollRegionView(value: value, range: range, enabled: enabled, onEditingChanged: onEditingChanged)
                    .frame(width: geometry.size.width, height: geometry.size.height)
            }
        }
    }
}
