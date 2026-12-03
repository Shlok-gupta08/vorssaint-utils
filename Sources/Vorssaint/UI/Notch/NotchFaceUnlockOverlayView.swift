// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import SwiftUI

/// iOS Dynamic Island-style expanded Face ID drop-down overlay rendered in the
/// lock screen's level-400 overlay Space.
///
/// Smoothly pops downward out of the camera notch into a continuous rounded
/// black square (`~184×178pt`), pulses the Face ID glyph smoothly larger and
/// smaller while scanning, morphs into a crisp drawn green checkmark tick on
/// match, or performs a subtle iOS horizontal shake on failure before retracting.
struct NotchFaceUnlockOverlayView: View {
    @ObservedObject var model: NotchLockScreenModel
    let geometry: NotchGeometry
    let floating: Bool
    let restingSize: CGSize
    let panelWidth: CGFloat
    let expandedHeight: CGFloat
    let cameraWidth: CGFloat
    let bleed: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tickProgress: CGFloat = 0
    @State private var shakePhase: CGFloat = 0

    private let faceIDGreen = Color(red: 0.24, green: 0.90, blue: 0.56)
    private let faceIDError = Color(red: 1.0, green: 0.36, blue: 0.34)

    var body: some View {
        let stage = model.faceUnlockStage
        let expanded = stage.isActive
        let isMatched = stage == .matched
        let isFailed: Bool = {
            if case .failed = stage { return true }
            return false
        }()

        return ZStack(alignment: .top) {
            if !floating {
                let cameraHeight = geometry.bareCutout.height
                let activeHeight = expanded ? expandedHeight : cameraHeight
                let expandedShoulder = NotchLayout.shoulder(height: expandedHeight)
                let activeShoulder = NotchLayout.shoulder(height: activeHeight)
                let targetBodyWidth = max(cameraWidth + 24, panelWidth - expandedShoulder * 2)
                let restingBodyWidth = max(cameraWidth, cameraWidth + NotchLockScreenLayout.islandWing * 2 - NotchLayout.shoulder(height: cameraHeight) * 2)
                let activeBodyWidth = expanded ? targetBodyWidth : restingBodyWidth
                let activeWidth = activeBodyWidth + activeShoulder * 2
                let radius: CGFloat = expanded ? 38 : NotchLayout.surfaceRadius(height: cameraHeight)

                VStack(spacing: 0) {
                    Color.clear.frame(height: bleed + cameraHeight)

                    if expanded {
                        faceIDContent(stage: stage, isMatched: isMatched, isFailed: isFailed)
                            .frame(width: targetBodyWidth, height: max(0, expandedHeight - cameraHeight))
                            .transition(
                                reduceMotion
                                ? .opacity
                                : .opacity.combined(with: .scale(scale: 0.72, anchor: .top))
                            )
                    }
                }
                .frame(width: activeWidth, height: activeHeight + bleed, alignment: .top)
                .background {
                    NotchLockScreenIslandShape(radius: radius, bleed: bleed)
                        .fill(.black)
                }
                .clipShape(NotchLockScreenIslandShape(radius: radius, bleed: bleed))
                .overlay {
                    NotchLockScreenIslandShape(radius: radius, bleed: bleed)
                        .stroke(
                            LinearGradient(
                                colors: [
                                    .white.opacity(expanded ? 0.14 : 0.0),
                                    (isFailed ? faceIDError : Color.white).opacity(expanded ? (isFailed ? 0.24 : 0.08) : 0.0),
                                    .white.opacity(expanded ? 0.05 : 0.0),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.75
                        )
                }
                .shadow(color: .black.opacity(expanded ? 0.55 : 0), radius: 24, y: 12)
                .frame(width: panelWidth, height: expandedHeight + bleed, alignment: .top)
                .offset(x: shakeOffset(phase: shakePhase))
                .animation(
                    VorssaintMotion.spring(expanded ? VorssaintMotion.openSpring : VorssaintMotion.closeSpring, reduced: reduceMotion),
                    value: expanded
                )
            } else {
                // Non-notched / floating Dynamic Island: seamlessly morphs from the
                // exact resting floating padlock capsule into an iPhone-style
                // continuous black rounded square (`176×176`, corner radius `42`).
                let pillWidth = max(56, restingSize.width)
                let pillHeight = max(28, restingSize.height)
                let activeWidth: CGFloat = expanded ? expandedHeight : pillWidth
                let activeHeight: CGFloat = expanded ? expandedHeight : pillHeight
                let corner: CGFloat = expanded ? 42 : pillHeight / 2

                ZStack {
                    if expanded {
                        faceIDContent(stage: stage, isMatched: isMatched, isFailed: isFailed)
                            .padding(.top, 8)
                            .transition(
                                reduceMotion
                                ? .opacity
                                : .opacity.combined(with: .scale(scale: 0.68))
                            )
                    } else {
                        Image(systemName: model.padlockOpen ? "lock.open.fill" : "lock.fill")
                            .font(.system(size: min(13, pillHeight * 0.42), weight: .semibold))
                            .foregroundStyle(.white)
                            .transition(.opacity)
                    }
                }
                .frame(width: activeWidth, height: activeHeight)
                .background(.black, in: RoundedRectangle(cornerRadius: corner, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    .white.opacity(expanded ? 0.16 : 0.08),
                                    (isFailed ? faceIDError : Color.white).opacity(expanded ? (isFailed ? 0.26 : 0.08) : 0.04),
                                    .white.opacity(expanded ? 0.06 : 0.04),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.75
                        )
                }
                .shadow(color: .black.opacity(expanded ? 0.52 : 0.28), radius: expanded ? 24 : 10, y: expanded ? 12 : 4)
                .frame(width: panelWidth, height: expandedHeight, alignment: .top)
                .offset(x: shakeOffset(phase: shakePhase))
                .animation(
                    VorssaintMotion.spring(expanded ? VorssaintMotion.openSpring : VorssaintMotion.closeSpring, reduced: reduceMotion),
                    value: expanded
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onChange(of: stage) { _, newStage in
            switch newStage {
            case .matched:
                tickProgress = 0
                if reduceMotion {
                    tickProgress = 1
                } else {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.74).delay(0.04)) {
                        tickProgress = 1
                    }
                }
            case .failed:
                tickProgress = 0
                if !reduceMotion {
                    shakePhase = 0
                    withAnimation(.linear(duration: 0.36)) {
                        shakePhase = 1
                    }
                }
            case .scanning, .idle:
                tickProgress = 0
                shakePhase = 0
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func faceIDContent(stage: NotchFaceUnlockStage, isMatched: Bool, isFailed: Bool) -> some View {
        let accent = isFailed ? faceIDError : faceIDGreen
        VStack(spacing: 11) {
            ZStack {
                if isMatched {
                    // Iconic iOS Dynamic Island circular green checkmark tick morph.
                    ZStack {
                        Circle()
                            .stroke(faceIDGreen, style: StrokeStyle(lineWidth: 3.8, lineCap: .round))
                            .frame(width: 62, height: 62)

                        FaceIDCheckmarkShape()
                            .trim(from: 0, to: tickProgress)
                            .stroke(
                                faceIDGreen,
                                style: StrokeStyle(lineWidth: 4.4, lineCap: .round, lineJoin: .round)
                            )
                            .frame(width: 30, height: 24)
                    }
                    .transition(
                        reduceMotion
                        ? .opacity
                        : .scale(scale: 0.65).combined(with: .opacity)
                    )
                } else {
                    // Clean centered Face ID glyph with smooth grow/shrink pulse.
                    TimelineView(.animation(paused: reduceMotion || isFailed)) { context in
                        let t = context.date.timeIntervalSinceReferenceDate
                        let pulse: CGFloat = (reduceMotion || isFailed)
                            ? 1.0
                            : 0.99 + CGFloat(sin(t * 4.4)) * 0.11

                        FaceIDGlyphShape()
                            .stroke(
                                accent,
                                style: StrokeStyle(lineWidth: 3.6, lineCap: .round, lineJoin: .round)
                            )
                            .frame(width: 56, height: 56)
                            .scaleEffect(pulse)
                    }
                    .transition(
                        reduceMotion
                        ? .opacity
                        : .scale(scale: 0.78).combined(with: .opacity)
                    )
                }
            }
            .frame(width: 82, height: 82)
            .animation(VorssaintMotion.spring(VorssaintMotion.microSpring, reduced: reduceMotion), value: isMatched)

            Text(caption(for: stage))
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(isFailed ? faceIDError.opacity(0.95) : .white.opacity(0.84))
                .lineLimit(1)
                .contentTransition(reduceMotion ? .identity : .opacity)
        }
        .padding(.bottom, 10)
    }

    private func caption(for stage: NotchFaceUnlockStage) -> String {
        switch stage {
        case .idle:
            return ""
        case .scanning(let livenessPrompt):
            return livenessPrompt ? "Blink to unlock" : "Face ID"
        case .matched:
            return "Unlocked"
        case .failed(let reason):
            return reason
        }
    }

    private func shakeOffset(phase: CGFloat) -> CGFloat {
        guard phase > 0, phase < 1 else { return 0 }
        let decay = 1 - phase
        return sin(phase * .pi * 4) * 9 * decay
    }
}

/// Custom vector iOS Face ID icon: 4 continuous rounded corner brackets plus
/// centered eyes, nose bridge, and smile arc.
private struct FaceIDGlyphShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let arm = w * 0.22
        let r = w * 0.16
        var p = Path()

        // Top-left bracket
        p.move(to: CGPoint(x: 0, y: arm))
        p.addLine(to: CGPoint(x: 0, y: r))
        p.addQuadCurve(to: CGPoint(x: r, y: 0), control: CGPoint(x: 0, y: 0))
        p.addLine(to: CGPoint(x: arm, y: 0))

        // Top-right bracket
        p.move(to: CGPoint(x: w - arm, y: 0))
        p.addLine(to: CGPoint(x: w - r, y: 0))
        p.addQuadCurve(to: CGPoint(x: w, y: r), control: CGPoint(x: w, y: 0))
        p.addLine(to: CGPoint(x: w, y: arm))

        // Bottom-right bracket
        p.move(to: CGPoint(x: w, y: h - arm))
        p.addLine(to: CGPoint(x: w, y: h - r))
        p.addQuadCurve(to: CGPoint(x: w - r, y: h), control: CGPoint(x: w, y: h))
        p.addLine(to: CGPoint(x: w - arm, y: h))

        // Bottom-left bracket
        p.move(to: CGPoint(x: arm, y: h))
        p.addLine(to: CGPoint(x: r, y: h))
        p.addQuadCurve(to: CGPoint(x: 0, y: h - r), control: CGPoint(x: 0, y: h))
        p.addLine(to: CGPoint(x: 0, y: h - arm))

        // Left eye
        let leftEyeX = w * 0.34
        let eyeTop = h * 0.31
        let eyeBottom = h * 0.42
        p.move(to: CGPoint(x: leftEyeX, y: eyeTop))
        p.addLine(to: CGPoint(x: leftEyeX, y: eyeBottom))

        // Right eye
        let rightEyeX = w * 0.66
        p.move(to: CGPoint(x: rightEyeX, y: eyeTop))
        p.addLine(to: CGPoint(x: rightEyeX, y: eyeBottom))

        // Nose bridge with soft hook
        let noseX = w * 0.51
        let noseTop = h * 0.32
        let noseBottom = h * 0.57
        p.move(to: CGPoint(x: noseX, y: noseTop))
        p.addLine(to: CGPoint(x: noseX, y: noseBottom - h * 0.05))
        p.addQuadCurve(
            to: CGPoint(x: noseX - w * 0.075, y: noseBottom),
            control: CGPoint(x: noseX, y: noseBottom)
        )

        // Gentle smile arc
        let smileY = h * 0.69
        let smileLeft = w * 0.33
        let smileRight = w * 0.67
        p.move(to: CGPoint(x: smileLeft, y: smileY))
        p.addQuadCurve(
            to: CGPoint(x: smileRight, y: smileY),
            control: CGPoint(x: w * 0.5, y: smileY + h * 0.14)
        )

        return p
    }
}

/// Crisp iOS checkmark tick stroke animated with `.trim(from: 0, to: tickProgress)`.
private struct FaceIDCheckmarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + rect.width * 0.06, y: rect.minY + rect.height * 0.54))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.39, y: rect.maxY - rect.height * 0.06))
        path.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.04, y: rect.minY + rect.height * 0.08))
        return path
    }
}

/// Optional full-display bright white fill light for very dark rooms so the
/// webcam can clearly see your face (and eye blinks in Liveness mode).
struct NotchFaceUnlockFillLightOverlayView: View {
    var body: some View {
        Color.white
            .opacity(0.95)
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
}
