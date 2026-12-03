// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import QuartzCore
import SwiftUI

/// Pure Core Animation GPU-composited synced lyrics view.
///
/// SwiftUI's `ScrollViewReader` wraps AppKit `NSScrollView` on macOS and cannot
/// drive 120Hz ProMotion spring scrolling or smooth per-line focus transitions.
/// Instead, each lyric block is rasterized once at Retina resolution into a
/// `CALayer`, and every active-line change animates `containerLayer.position.y`,
/// per-line `opacity`, and `transform.scale` directly on the WindowServer GPU
/// compositor using `CASpringAnimation`.
struct NotchLyricsLayerView: NSViewRepresentable {
    let lines: [NotchLyricLine]
    let activeIndex: Int?
    let fontSize: CGFloat
    let lineSpacing: CGFloat
    let horizontalInset: CGFloat
    let activeAnchorRatio: CGFloat
    let topFadeRatio: CGFloat
    let bottomFadeRatio: CGFloat
    let canSeek: Bool
    let reduceMotion: Bool
    let onSeek: (TimeInterval) -> Void

    init(
        lines: [NotchLyricLine],
        activeIndex: Int?,
        fontSize: CGFloat = 34,
        lineSpacing: CGFloat = 32,
        horizontalInset: CGFloat = 12,
        activeAnchorRatio: CGFloat = 0.42,
        topFadeRatio: CGFloat = 0.16,
        bottomFadeRatio: CGFloat = 0.84,
        canSeek: Bool = true,
        reduceMotion: Bool = false,
        onSeek: @escaping (TimeInterval) -> Void
    ) {
        self.lines = lines
        self.activeIndex = activeIndex
        self.fontSize = fontSize
        self.lineSpacing = lineSpacing
        self.horizontalInset = horizontalInset
        self.activeAnchorRatio = activeAnchorRatio
        self.topFadeRatio = topFadeRatio
        self.bottomFadeRatio = bottomFadeRatio
        self.canSeek = canSeek
        self.reduceMotion = reduceMotion
        self.onSeek = onSeek
    }

    func makeNSView(context: Context) -> NotchLyricsCanvasNSView {
        let view = NotchLyricsCanvasNSView()
        view.configure(
            lines: lines,
            activeIndex: activeIndex,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            horizontalInset: horizontalInset,
            activeAnchorRatio: activeAnchorRatio,
            topFadeRatio: topFadeRatio,
            bottomFadeRatio: bottomFadeRatio,
            canSeek: canSeek,
            reduceMotion: reduceMotion,
            onSeek: onSeek
        )
        return view
    }

    func updateNSView(_ view: NotchLyricsCanvasNSView, context: Context) {
        view.configure(
            lines: lines,
            activeIndex: activeIndex,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            horizontalInset: horizontalInset,
            activeAnchorRatio: activeAnchorRatio,
            topFadeRatio: topFadeRatio,
            bottomFadeRatio: bottomFadeRatio,
            canSeek: canSeek,
            reduceMotion: reduceMotion,
            onSeek: onSeek
        )
    }
}

final class NotchLyricsCanvasNSView: NSView {
    private let containerLayer = CALayer()
    private let maskGradient = CAGradientLayer()
    private var blockLayers: [NotchLyricBlockLayer] = []
    private var lines: [NotchLyricLine] = []
    private var activeIndex: Int?
    private var fontSize: CGFloat = 34
    private var lineSpacing: CGFloat = 32
    private var horizontalInset: CGFloat = 12
    private var activeAnchorRatio: CGFloat = 0.42
    private var canSeek = true
    private var reduceMotion = false
    private var onSeek: ((TimeInterval) -> Void)?
    private var lastLayoutWidth: CGFloat = 0
    private var lastScale: CGFloat = 0
    private var contentHeight: CGFloat = 0
    private var hasPositionedOnce = false
    private var manualScrollOffset: CGFloat = 0
    private var manualScrollResetWork: DispatchWorkItem?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        containerLayer.anchorPoint = CGPoint(x: 0, y: 0)
        containerLayer.position = .zero
        layer?.addSublayer(containerLayer)

        maskGradient.colors = [
            NSColor.clear.cgColor,
            NSColor.black.cgColor,
            NSColor.black.cgColor,
            NSColor.clear.cgColor,
        ]
        maskGradient.locations = [0.0, 0.16, 0.84, 1.0]
        maskGradient.startPoint = CGPoint(x: 0.5, y: 0.0)
        maskGradient.endPoint = CGPoint(x: 0.5, y: 1.0)
        layer?.mask = maskGradient
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        manualScrollResetWork?.cancel()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskGradient.frame = bounds
        CATransaction.commit()

        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        if abs(bounds.width - lastLayoutWidth) > 0.5 || abs(scale - lastScale) > 0.05 {
            rebuildBlocks()
            scrollToActive(animated: false)
        } else if !hasPositionedOnce, bounds.height > 1 {
            scrollToActive(animated: false)
        }
    }

    func configure(
        lines: [NotchLyricLine],
        activeIndex: Int?,
        fontSize: CGFloat,
        lineSpacing: CGFloat,
        horizontalInset: CGFloat,
        activeAnchorRatio: CGFloat,
        topFadeRatio: CGFloat,
        bottomFadeRatio: CGFloat,
        canSeek: Bool,
        reduceMotion: Bool,
        onSeek: @escaping (TimeInterval) -> Void
    ) {
        self.canSeek = canSeek
        self.reduceMotion = reduceMotion
        self.onSeek = onSeek
        self.activeAnchorRatio = activeAnchorRatio
        let topStop = min(0.45, max(0.02, topFadeRatio))
        let bottomStop = max(topStop + 0.10, min(0.98, bottomFadeRatio))
        maskGradient.locations = [0.0, NSNumber(value: topStop), NSNumber(value: bottomStop), 1.0]

        let contentChanged = self.lines != lines
            || abs(self.fontSize - fontSize) > 0.25
            || abs(self.lineSpacing - lineSpacing) > 0.25
            || abs(self.horizontalInset - horizontalInset) > 0.25
        let previousActive = self.activeIndex

        self.lines = lines
        self.fontSize = fontSize
        self.lineSpacing = lineSpacing
        self.horizontalInset = horizontalInset
        self.activeIndex = activeIndex

        if contentChanged {
            manualScrollResetWork?.cancel()
            manualScrollResetWork = nil
            manualScrollOffset = 0
            hasPositionedOnce = false
            rebuildBlocks()
            applyLineStates(previousActive: nil, animated: false)
            scrollToActive(animated: false)
        } else if previousActive != activeIndex {
            applyLineStates(previousActive: previousActive, animated: !reduceMotion)
            if manualScrollResetWork == nil {
                scrollToActive(animated: !reduceMotion && hasPositionedOnce)
            }
        }
    }

    private func rebuildBlocks() {
        let width = bounds.width
        guard width > 20 else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        lastLayoutWidth = width
        lastScale = scale

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        blockLayers.forEach { $0.removeFromSuperlayer() }
        blockLayers.removeAll(keepingCapacity: true)

        let textWidth = max(40, width - horizontalInset * 2)
        // Reserve slight right margin so the 1.03x active scale never clips.
        let measureWidth = textWidth / 1.04
        var y: CGFloat = 0

        for (index, line) in lines.enumerated() {
            let block = NotchLyricBlockLayer()
            block.lineIndex = index
            block.render(
                text: line.text.isEmpty ? "♪" : line.text,
                maxWidth: measureWidth,
                fontSize: fontSize,
                scale: scale
            )
            let size = block.renderedSize
            block.bounds = CGRect(origin: .zero, size: size)
            if block.isRightToLeft {
                block.anchorPoint = CGPoint(x: 1, y: 0.5)
                block.position = CGPoint(x: width - horizontalInset, y: y + size.height / 2)
            } else {
                block.anchorPoint = CGPoint(x: 0, y: 0.5)
                block.position = CGPoint(x: horizontalInset, y: y + size.height / 2)
            }
            block.shadowColor = NSColor.white.cgColor
            block.shadowOffset = .zero
            block.shadowRadius = fontSize >= 24 ? 14 : 6
            containerLayer.addSublayer(block)
            blockLayers.append(block)
            y += size.height + lineSpacing
        }
        contentHeight = max(0, y - lineSpacing)
        containerLayer.bounds = CGRect(x: 0, y: 0, width: width, height: max(bounds.height, contentHeight))
        CATransaction.commit()

        applyLineStates(previousActive: nil, animated: false)
    }

    private func targetStyle(for index: Int) -> (opacity: Float, scale: CGFloat, glow: Float) {
        guard let activeIndex else {
            return (0.46, 0.96, 0)
        }
        if index == activeIndex {
            return (1.0, 1.03, 0.24)
        }
        let distance = abs(index - activeIndex)
        let opacity: Float
        switch distance {
        case 1: opacity = 0.38
        case 2: opacity = 0.28
        case 3: opacity = 0.22
        default: opacity = 0.16
        }
        return (opacity, 0.95, 0)
    }

    private func applyLineStates(previousActive: Int?, animated: Bool) {
        guard !blockLayers.isEmpty else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        for (index, block) in blockLayers.enumerated() {
            let style = targetStyle(for: index)
            let nearTransition = animated && (
                (activeIndex.map { abs(index - $0) <= 8 } ?? false)
                    || (previousActive.map { abs(index - $0) <= 8 } ?? false)
            )
            if nearTransition {
                let currentOpacity = block.presentation()?.opacity ?? block.opacity
                if abs(currentOpacity - style.opacity) > 0.005 {
                    let anim = makeSpring(keyPath: "opacity", stiffness: 165, damping: 23)
                    anim.fromValue = currentOpacity
                    anim.toValue = style.opacity
                    block.add(anim, forKey: "lyric.opacity")
                }

                let currentScale = block.presentation()?.transform.m11 ?? block.transform.m11
                if abs(currentScale - style.scale) > 0.002 {
                    let anim = makeSpring(keyPath: "transform.scale", stiffness: 155, damping: 22)
                    anim.fromValue = currentScale
                    anim.toValue = style.scale
                    block.add(anim, forKey: "lyric.scale")
                }

                let currentGlow = block.presentation()?.shadowOpacity ?? block.shadowOpacity
                if abs(currentGlow - style.glow) > 0.005 {
                    let anim = makeSpring(keyPath: "shadowOpacity", stiffness: 150, damping: 23)
                    anim.fromValue = currentGlow
                    anim.toValue = style.glow
                    block.add(anim, forKey: "lyric.glow")
                }
            } else {
                block.removeAnimation(forKey: "lyric.opacity")
                block.removeAnimation(forKey: "lyric.scale")
                block.removeAnimation(forKey: "lyric.glow")
            }

            block.opacity = style.opacity
            block.transform = CATransform3DMakeScale(style.scale, style.scale, 1)
            block.shadowOpacity = style.glow
        }

        CATransaction.commit()
    }

    private func targetContainerY() -> CGFloat {
        guard bounds.height > 1, !blockLayers.isEmpty else { return 0 }
        let anchorY = bounds.height * activeAnchorRatio
        if let activeIndex, activeIndex >= 0, activeIndex < blockLayers.count {
            let lineCenterY = blockLayers[activeIndex].position.y
            return anchorY - lineCenterY
        }
        return anchorY - blockLayers[0].position.y
    }

    private func scrollToActive(animated: Bool) {
        guard bounds.height > 1 else { return }
        let destinationY = targetContainerY() + manualScrollOffset
        hasPositionedOnce = true

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if animated {
            let currentY = containerLayer.presentation()?.position.y ?? containerLayer.position.y
            if abs(currentY - destinationY) > 0.5 {
                let spring = makeSpring(keyPath: "position.y", stiffness: 118, damping: 20.5)
                spring.fromValue = currentY
                spring.toValue = destinationY
                containerLayer.add(spring, forKey: "lyric.scroll")
            }
        } else {
            containerLayer.removeAnimation(forKey: "lyric.scroll")
        }
        containerLayer.position = CGPoint(x: 0, y: destinationY)
        CATransaction.commit()
    }

    private func makeSpring(keyPath: String, stiffness: CGFloat, damping: CGFloat) -> CASpringAnimation {
        let spring = CASpringAnimation(keyPath: keyPath)
        spring.mass = 1.0
        spring.stiffness = stiffness
        spring.damping = damping
        spring.initialVelocity = 0
        spring.duration = spring.settlingDuration
        return spring
    }

    override func mouseDown(with event: NSEvent) {
        guard canSeek, !blockLayers.isEmpty else { return }
        let point = convert(event.locationInWindow, from: nil)
        let currentY = containerLayer.presentation()?.position.y ?? containerLayer.position.y
        let localY = point.y - currentY

        for block in blockLayers {
            let halfH = block.bounds.height / 2 + lineSpacing * 0.35
            if localY >= block.position.y - halfH && localY <= block.position.y + halfH {
                guard block.lineIndex < lines.count else { break }
                // Snap back from any manual peek when user taps a line to seek.
                manualScrollResetWork?.cancel()
                manualScrollResetWork = nil
                manualScrollOffset = 0
                if !reduceMotion {
                    let pulse = makeSpring(keyPath: "transform.scale", stiffness: 320, damping: 24)
                    pulse.fromValue = 0.96
                    pulse.toValue = 1.03
                    block.add(pulse, forKey: "lyric.tap")
                }
                onSeek?(lines[block.lineIndex].time)
                return
            }
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard !blockLayers.isEmpty, bounds.height > 1 else {
            super.scrollWheel(with: event)
            return
        }
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 14
        guard abs(delta) > 0.05 else { return }

        let base = targetContainerY()
        let anchorY = bounds.height * activeAnchorRatio
        let firstCenter = blockLayers.first?.position.y ?? 0
        let lastCenter = blockLayers.last?.position.y ?? contentHeight
        let minOffset = (anchorY - lastCenter) - base
        let maxOffset = (anchorY - firstCenter) - base
        let clampedLow = min(minOffset, maxOffset)
        let clampedHigh = max(minOffset, maxOffset)
        manualScrollOffset = min(clampedHigh, max(clampedLow, manualScrollOffset + delta))

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        containerLayer.removeAnimation(forKey: "lyric.scroll")
        containerLayer.position = CGPoint(x: 0, y: base + manualScrollOffset)
        CATransaction.commit()

        manualScrollResetWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.manualScrollResetWork = nil
            self.manualScrollOffset = 0
            self.scrollToActive(animated: !self.reduceMotion)
        }
        manualScrollResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: work)
    }
}

private final class NotchLyricBlockLayer: CALayer {
    var lineIndex = 0
    private(set) var renderedSize: CGSize = .zero
    private(set) var isRightToLeft = false

    func render(text: String, maxWidth: CGFloat, fontSize: CGFloat, scale: CGFloat) {
        let rtl = Self.detectRightToLeft(text)
        isRightToLeft = rtl

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = rtl ? .right : .left
        paragraph.baseWritingDirection = rtl ? .rightToLeft : .leftToRight
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineHeightMultiple = 1.18

        let font = NSFont.systemFont(ofSize: fontSize, weight: .bold)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph,
        ]
        let storage = NSTextStorage(string: text, attributes: attributes)
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: maxWidth, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)

        let glyphRange = layoutManager.glyphRange(for: container)
        let usedRect = layoutManager.usedRect(for: container)
        // Generous symmetric vertical cushion so tall diacritics / matras
        // (Devanagari, Thai, Arabic, Vietnamese, CJK) never clip and remain
        // optically centered around `position.y` across every script.
        let verticalPad = ceil(fontSize * 0.22)
        let horizontalPad: CGFloat = 6
        let width = ceil(max(12, min(maxWidth, usedRect.width + horizontalPad * 2)))
        let contentH = max(fontSize * 1.25, usedRect.height)
        let height = ceil(contentH + verticalPad * 2)
        renderedSize = CGSize(width: width, height: height)

        // Re-set container width to the exact tight box width so RTL right-alignment
        // sits flush against the right edge of this layer.
        container.size = NSSize(width: max(12, width - horizontalPad * 2), height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: container)
        let finalUsed = layoutManager.usedRect(for: container)

        let pixelW = max(1, Int(ceil(width * scale)))
        let pixelH = max(1, Int(ceil(height * scale)))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelW,
            height: pixelH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }

        ctx.scaleBy(x: scale, y: scale)
        // Flip to top-down AppKit drawing coordinates so NSLayoutManager renders right-side up.
        ctx.translateBy(x: 0, y: height)
        ctx.scaleBy(x: 1, y: -1)
        let nsContext = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsContext
        let originX = horizontalPad - finalUsed.minX
        let originY = (height - finalUsed.height) / 2 - finalUsed.minY
        layoutManager.drawGlyphs(forGlyphRange: glyphRange, at: NSPoint(x: originX, y: originY))
        NSGraphicsContext.restoreGraphicsState()

        contents = ctx.makeImage()
        contentsScale = scale
        contentsGravity = .resizeAspect
    }

    private static func detectRightToLeft(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            // Hebrew, Arabic, Syriac, Thaana, NKo, Samaritan, Mandaic, Arabic Extended
            if (0x0590...0x08FF).contains(v)
                || (0xFB1D...0xFDFF).contains(v)
                || (0xFE70...0xFEFF).contains(v) {
                return true
            }
            // First strong LTR letter wins immediately so mixed titles stay LTR.
            if (0x0041...0x005A).contains(v)
                || (0x0061...0x007A).contains(v)
                || (0x00C0...0x024F).contains(v)
                || (0x0400...0x052F).contains(v)
                || (0x0900...0x0DFF).contains(v)
                || (0x0E00...0x0E7F).contains(v)
                || (0x3040...0x30FF).contains(v)
                || (0x4E00...0x9FFF).contains(v)
                || (0xAC00...0xD7AF).contains(v) {
                return false
            }
        }
        return false
    }
}
