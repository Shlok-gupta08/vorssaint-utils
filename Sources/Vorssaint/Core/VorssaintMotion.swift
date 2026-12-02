// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import QuartzCore
import SwiftUI

/// Shared fluid spring language across Vorssaint surfaces.
/// Uses unhurried, physically continuous springs (matching Canopy / iOS feel)
/// with generous blend durations rather than artificially sped-up curves.
enum VorssaintMotion {
    static let openSpring = Animation.spring(response: 0.44, dampingFraction: 0.80, blendDuration: 0.10)
    static let closeSpring = Animation.spring(response: 0.36, dampingFraction: 0.88, blendDuration: 0.08)
    static let expandSpring = Animation.spring(response: 0.52, dampingFraction: 0.82, blendDuration: 0.12)
    static let collapseSpring = Animation.spring(response: 0.42, dampingFraction: 0.86, blendDuration: 0.10)
    static let lyricsSlide = Animation.spring(response: 0.50, dampingFraction: 0.84, blendDuration: 0.12)
    static let pressSpring = Animation.spring(response: 0.26, dampingFraction: 0.72, blendDuration: 0.05)
    static let hoverSpring = Animation.spring(response: 0.32, dampingFraction: 0.78, blendDuration: 0.06)
    static let switchSpring = Animation.spring(response: 0.36, dampingFraction: 0.84, blendDuration: 0.08)
    static let microSpring = Animation.spring(response: 0.30, dampingFraction: 0.82, blendDuration: 0.05)
    static let scrollSpring = Animation.spring(response: 0.44, dampingFraction: 0.88, blendDuration: 0.10)

    /// Silky ease-out curve for Core Animation and NSAnimationContext window fades.
    static var smoothTiming: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
    }

    static func spring(_ animation: Animation, reduced: Bool) -> Animation? {
        reduced ? nil : animation
    }
}
