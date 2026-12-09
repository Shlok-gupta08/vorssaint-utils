// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import SwiftUI

enum LevelScrollInputTests {
    static func run(_ suite: TestSuite) {
        func next(_ delta: inout LevelScrollDelta, value: Double = 0.5, range: ClosedRange<Double> = 0...1,
                  x: Double = 0, y: Double = 1, precise: Bool = false, inverted: Bool = false,
                  time: Double = 1, began: Bool = false, ended: Bool = false, momentum: Bool = false) -> Double? {
            delta.next(value: value, range: range, x: x, y: y, precise: precise, inverted: inverted,
                       timestamp: time, began: began, ended: ended, momentum: momentum)
        }
        var delta = LevelScrollDelta()
        suite.expect(next(&delta) == 0.52 && next(&delta, y: -1) == 0.48, "wheel up/down adjusts two percentage points")
        suite.expect(next(&delta, y: -1, inverted: true) == 0.52, "natural-scroll inversion retains the same physical adjustment direction")
        suite.expect(next(&delta, x: 1, y: 0) == 0.52, "horizontal scrolling also adjusts a level")
        suite.expect(next(&delta, value: 0.99) == 1 && next(&delta, value: 0.01, y: -1) == 0,
                     "volume and brightness remain within hardware bounds")
        suite.expect(next(&delta, value: 1.49, range: 0...1.5) == 1.5, "boost faders retain their separate upper limit")
        suite.expect(next(&delta, value: 1) == nil, "scrolling into a bound never repeats hardware writes")
        delta = LevelScrollDelta()
        for i in 0..<9 {
            suite.expect(next(&delta, y: 0.5, precise: true, time: 1 + Double(i) / 120) == nil,
                         "fine trackpad samples accumulate without flooding the hardware")
        }
        suite.expect(next(&delta, y: 0.5, precise: true, time: 1.08) == 0.51,
                     "subpixel movement eventually delivers one percentage point")
        suite.expect(next(&delta, y: 100, precise: true, time: 1.09, momentum: true) == nil,
                     "momentum never continues adjusting after release")
        suite.expect(next(&delta, y: .nan) == nil && next(&delta, value: .infinity) == nil,
                     "invalid input cannot reach a hardware setter")
        _ = next(&delta, y: 2, precise: true, time: 2)
        suite.expect(next(&delta, y: 3, precise: true, time: 3) == nil,
                     "separate gestures do not combine stale fractional movement")
        delta = LevelScrollDelta()
        _ = next(&delta, y: 2, precise: true)
        suite.expect(next(&delta, y: 3, precise: true, time: 1.01, began: true) == nil,
                     "a new touch sequence resets the prior draft")

        for vertical in [false, true] {
            checkHostedSlider(suite, vertical: vertical, enabled: true)
            checkHostedSlider(suite, vertical: vertical, enabled: false)
        }
    }
    private static func checkHostedSlider(_ suite: TestSuite, vertical: Bool, enabled: Bool) {
        var value = 0.5
        var edits: [Bool] = []
        let root = NotchLevelSlider(value: Binding(get: { value }, set: { value = $0 }), label: "Owned test level",
                                    vertical: vertical, onEditingChanged: { edits.append($0) }, scrollEnabled: enabled)
        let size = vertical ? CGSize(width: 28, height: 180) : CGSize(width: 280, height: 28)
        let host = NSHostingView(rootView: root.frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0.01; window.sharingType = .none
        window.contentView = host; window.orderFrontRegardless(); host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        func region(in view: NSView) -> LevelScrollRegion? {
            (view as? LevelScrollRegion) ?? view.subviews.lazy.compactMap { region(in: $0) }.first
        }
        guard let region = region(in: host), let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0),
              let event = NSEvent(cgEvent: cg) else {
            suite.expect(false, "hosted slider exposes its native scroll region"); window.close(); return
        }
        let point = region.convert(CGPoint(x: region.bounds.midX, y: region.bounds.midY), to: nil)
        let used = LevelScrollInput.handle(event, in: window, at: point)
        suite.expect(used == enabled && value == (enabled ? 0.52 : 0.5),
                     "\(vertical ? "vertical" : "horizontal") native level binding updates only when scroll is enabled")
        suite.expect(edits == (enabled ? [true, false] : []), "a scroll change has one balanced editing lifecycle")
        suite.expect(region.hitTest(region.bounds.origin) == nil, "scroll regions never cover native drag and click targets")
        suite.expect(!LevelScrollInput.handle(event, in: window, at: CGPoint(x: -100, y: -100)),
                     "scrolling outside the slider remains available to its containing page")
        region.enabled = false
        suite.expect(!LevelScrollInput.handle(event, in: window, at: point), "disabled controls leave scrolling alone")
        window.orderOut(nil)
        suite.expect(!LevelScrollInput.handle(event, in: window, at: point), "hidden windows cannot adjust a level")
        window.close()
    }
}
