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
        checkCustomTrack(suite)
    }
    private static func checkHostedSlider(_ suite: TestSuite, vertical: Bool, enabled: Bool) {
        var value = 0.5
        var edits: [Bool] = []
        let root = NotchLevelSlider(value: Binding(get: { value }, set: { value = $0 }), label: "Owned test level",
                                    vertical: vertical, onEditingChanged: { edits.append($0) }, scrollEnabled: enabled)
        let size = vertical ? CGSize(width: 28, height: 180) : CGSize(width: 280, height: 28)
        let cardSize = CGSize(width: size.width + 120, height: size.height + 120)
        let card = VStack(spacing: 12) {
            Text("Card title").frame(height: 28)
            root.frame(width: size.width, height: size.height)
            Text("Description outside the slider").frame(height: 28)
        }.frame(width: cardSize.width, height: cardSize.height)
        let host = NSHostingView(rootView: card)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: cardSize), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0.01; window.sharingType = .none
        window.contentView = host; window.orderFrontRegardless(); host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        func control(in view: NSView) -> NSSlider? {
            (view as? NSSlider) ?? view.subviews.lazy.compactMap { control(in: $0) }.first
        }
        guard let slider = control(in: host), let cell = slider.cell as? NSSliderCell, let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0),
              let event = NSEvent(cgEvent: cg) else {
            suite.expect(false, "hosted slider exposes its native control"); window.close(); return
        }
        let track = cell.barRect(flipped: slider.isFlipped)
        let point = slider.convert(CGPoint(x: track.midX, y: track.midY), to: nil)
        let used = LevelScrollInput.handle(event, in: window, at: point)
        suite.expect(used == enabled && value == (enabled ? 0.52 : 0.5),
                     "\(vertical ? "vertical" : "horizontal") native level binding updates only when scroll is enabled")
        suite.expect(edits == (enabled ? [true, false] : []), "a scroll change has one balanced editing lifecycle")
        let after = value
        let outside = vertical
            ? [CGPoint(x: track.minX - 0.5, y: track.midY), CGPoint(x: track.maxX + 0.5, y: track.midY)]
            : [CGPoint(x: track.midX, y: track.minY - 0.5), CGPoint(x: track.midX, y: track.maxY + 0.5)]
        for local in outside {
            suite.expect(!LevelScrollInput.handle(event, in: window, at: slider.convert(local, to: nil)) && value == after,
                         "scrolling immediately outside the painted track never adjusts its level")
        }
        suite.expect(!LevelScrollInput.handle(event, in: window, at: CGPoint(x: cardSize.width / 2, y: cardSize.height - 8)) && value == after,
                     "card titles and surrounding space never adjust a slider")
        suite.expect(!LevelScrollInput.handle(event, in: window, at: CGPoint(x: -100, y: -100)),
                     "scrolling outside the slider remains available to its containing page")
        slider.isEnabled = false
        suite.expect(!LevelScrollInput.handle(event, in: window, at: point), "disabled controls leave scrolling alone")
        window.orderOut(nil)
        suite.expect(!LevelScrollInput.handle(event, in: window, at: point), "hidden windows cannot adjust a level")
        window.close()
    }
    private static func checkCustomTrack(_ suite: TestSuite) {
        var value = 0.5
        let binding = Binding(get: { value }, set: { value = $0 })
        let host = NSHostingView(rootView: VStack(spacing: 24) {
            Text("Outside header")
            Color.white.frame(width: 240, height: 8).scrollAdjustableLevel(value: binding)
            Text("Outside footer")
        }.frame(width: 400, height: 240))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 240), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.alphaValue = 0.01; window.sharingType = .none
        window.contentView = host; window.orderFrontRegardless(); host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        func find(_ view: NSView) -> LevelScrollRegion? {
            (view as? LevelScrollRegion) ?? view.subviews.lazy.compactMap { find($0) }.first
        }
        if let region = find(host), let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0), let event = NSEvent(cgEvent: cg) {
            suite.expect(abs(region.bounds.width - 240) < 0.5 && abs(region.bounds.height - 8) < 0.5,
                         "a custom track's scroll region matches its exact SwiftUI size, not the enclosing card")
            let center = CGPoint(x: region.bounds.midX, y: region.bounds.midY)
            suite.expect(LevelScrollInput.handle(event, in: window, at: region.convert(center, to: nil)) && value == 0.52,
                         "scrolling directly over a custom track updates its binding")
            for y in [region.bounds.minY - 1, region.bounds.maxY + 1] {
                suite.expect(!LevelScrollInput.handle(event, in: window, at: region.convert(CGPoint(x: center.x, y: y), to: nil)) && value == 0.52,
                             "one point outside a custom track leaves the value unchanged")
            }
        } else { suite.expect(false, "custom track installs its constrained region") }
        window.close()
    }

}
