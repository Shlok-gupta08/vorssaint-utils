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
enum LevelScrollInput {
    private static let regions = NSHashTable<LevelScrollRegion>.weakObjects()
    static func register(_ region: LevelScrollRegion) { regions.add(region) }
    static func unregister(_ region: LevelScrollRegion) { regions.remove(region) }

    static func handle(_ event: NSEvent) -> Bool {
        guard event.type == .scrollWheel, let window = event.window,
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return false }
        return handle(event, in: window, at: event.locationInWindow)
    }
    /// The explicit window/point overload also exercises routing in owned test windows.
    static func handle(_ event: NSEvent, in window: NSWindow, at point: CGPoint) -> Bool {
        guard window.isVisible else { return false }
        for region in regions.allObjects where region.window === window && region.enabled && !region.isHiddenOrHasHiddenAncestor {
            guard !region.visibleRect.isEmpty,
                  region.convert(region.visibleRect, to: nil).contains(point) else { continue }
            if let next = region.delta.next(value: region.read(), range: region.range,
                x: Double(event.scrollingDeltaX), y: Double(event.scrollingDeltaY),
                precise: event.hasPreciseScrollingDeltas, inverted: event.isDirectionInvertedFromDevice,
                timestamp: event.timestamp, began: event.phase.contains(.began),
                ended: !event.phase.intersection([.ended, .cancelled]).isEmpty, momentum: !event.momentumPhase.isEmpty) {
                region.onEditingChanged?(true)
                region.write(next)
                region.onEditingChanged?(false)
            }
            return true
        }
        return false
    }
}

final class LevelScrollRegion: NSView {
    var read: () -> Double = { 0 }
    var write: (Double) -> Void = { _ in }
    var range: ClosedRange<Double> = 0...1
    var enabled = true
    var onEditingChanged: ((Bool) -> Void)?
    var delta = LevelScrollDelta()
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { LevelScrollInput.register(self) }
        else { LevelScrollInput.unregister(self); delta = LevelScrollDelta() }
    }
    // The background only identifies a scroll region. Native clicks and drags
    // continue to hit the existing slider, including its accessibility control.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct LevelScrollRegionView: NSViewRepresentable {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let enabled: Bool
    let onEditingChanged: ((Bool) -> Void)?
    func makeNSView(context: Context) -> LevelScrollRegion { LevelScrollRegion() }
    func updateNSView(_ view: LevelScrollRegion, context: Context) {
        view.read = { value }; view.write = { value = $0 }
        view.range = range; view.enabled = enabled && context.environment.isEnabled
        view.onEditingChanged = onEditingChanged
    }
}

extension View {
    func scrollAdjustableLevel(value: Binding<Double>, in range: ClosedRange<Double> = 0...1,
                               enabled: Bool = true, onEditingChanged: ((Bool) -> Void)? = nil) -> some View {
        background(LevelScrollRegionView(value: value, range: range, enabled: enabled, onEditingChanged: onEditingChanged))
    }
}
