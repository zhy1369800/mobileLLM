// SPDX-License-Identifier: MIT

import Foundation

/// Pure-Swift 60fps facial pose & blendshape state machine.
/// Combines four orthogonal channels:
/// 1. Idle life (organic blinking & subtle breathing)
/// 2. Conversational state (`listening`, `thinking`, `speaking`, `idle`)
/// 3. Real-time audio lip-sync viseme smoothing with immediate closure on barge-in
/// 4. Transient micro-expression overlays (`wink`, `puffCheeks`, `pout`, `shy`, etc.)
public final class AvatarAnimator {
    private var smoothedJawOpen: Float = 0
    private var smoothedFunnel: Float = 0
    private var smoothedPucker: Float = 0
    private var smoothedStretch: Float = 0
    private var smoothedSmileViseme: Float = 0
    private var smoothedMouthClose: Float = 0

    private var smoothedPitch: Float = 0
    private var smoothedYaw: Float = 0
    private var smoothedRoll: Float = 0
    private var smoothedBlush: Float = 0

    private var nextBlinkAt: TimeInterval
    private var blinkProgress: TimeInterval?
    private let blinkDuration: TimeInterval = 0.16
    private var workingShapes: [ARKitBlendShape: Float] = Dictionary(minimumCapacity: 32)

    public init(initialTime: TimeInterval = 0) {
        self.nextBlinkAt = initialTime + 2.8
    }

    public func reset(now: TimeInterval = 0) {
        smoothedJawOpen = 0
        smoothedFunnel = 0
        smoothedPucker = 0
        smoothedStretch = 0
        smoothedSmileViseme = 0
        smoothedMouthClose = 0
        smoothedPitch = 0
        smoothedYaw = 0
        smoothedRoll = 0
        smoothedBlush = 0
        blinkProgress = nil
        nextBlinkAt = now + 2.8
        workingShapes.removeAll(keepingCapacity: true)
    }

    public func step(
        dt rawDt: TimeInterval,
        voiceState: VoiceChatState,
        viseme: AvatarVisemeFrame,
        audioLevel: Float,
        expression: AvatarExpressionRequest?,
        now: TimeInterval
    ) -> AvatarPoseFrame {
        let dt = min(max(rawDt.isFinite ? rawDt : 1.0 / 60.0, 0.001), 0.1)
        let clampedLevel = min(max(audioLevel.isFinite ? audioLevel : 0, 0), 1)

        // 1. Organic blink timer
        let autoBlink = advanceBlink(dt: dt, now: now, voiceState: voiceState)

        // 2. Smooth lip-sync channel (instant target 0 when not speaking so barge-in snaps shut cleanly)
        let speakingViseme = (voiceState == .speaking) ? viseme : .silent
        smoothedJawOpen = smoothApproach(smoothedJawOpen, target: speakingViseme.jawOpen, dt: dt, attack: 34, release: 28)
        smoothedFunnel = smoothApproach(smoothedFunnel, target: speakingViseme.mouthFunnel, dt: dt, attack: 28, release: 22)
        smoothedPucker = smoothApproach(smoothedPucker, target: speakingViseme.mouthPucker, dt: dt, attack: 28, release: 22)
        smoothedStretch = smoothApproach(smoothedStretch, target: speakingViseme.mouthStretch, dt: dt, attack: 28, release: 22)
        smoothedSmileViseme = smoothApproach(smoothedSmileViseme, target: speakingViseme.mouthSmile, dt: dt, attack: 24, release: 18)
        smoothedMouthClose = smoothApproach(smoothedMouthClose, target: speakingViseme.mouthClose, dt: dt, attack: 32, release: 24)

        // 3. Base pose & state channel
        workingShapes.removeAll(keepingCapacity: true)
        workingShapes[.eyeBlinkLeft] = clamp01(autoBlink)
        workingShapes[.eyeBlinkRight] = clamp01(autoBlink)

        var targetPitch: Float = Float(sin(now * 1.1)) * 0.015
        var targetYaw: Float = Float(sin(now * 0.55)) * 0.025
        var targetRoll: Float = Float(cos(now * 0.48)) * 0.015
        var targetBlush: Float = 0.08

        switch voiceState {
        case .listening:
            let nodWave = clampedLevel > 0.12 ? Float(sin(now * 4.5)) * 0.045 * clampedLevel : 0
            targetPitch += 0.015 + nodWave
            workingShapes[.mouthSmileLeft] = 0.12
            workingShapes[.mouthSmileRight] = 0.12
            workingShapes[.eyeWideLeft] = 0.08
            workingShapes[.eyeWideRight] = 0.08
            targetBlush = 0.12

        case .thinking:
            targetPitch += -0.05 + Float(sin(now * 1.4)) * 0.02
            targetYaw += 0.11 + Float(sin(now * 0.7)) * 0.03
            targetRoll += -0.09
            workingShapes[.eyeLookUpLeft] = 0.45
            workingShapes[.eyeLookUpRight] = 0.45
            workingShapes[.eyeLookOutRight] = 0.25
            workingShapes[.eyeLookInLeft] = 0.25
            workingShapes[.browInnerUp] = 0.35
            workingShapes[.mouthPressLeft] = 0.30
            workingShapes[.mouthPressRight] = 0.30

        case .speaking:
            let cadence = 0.4 + 0.6 * clampedLevel
            targetPitch += Float(sin(now * 3.1)) * 0.035 * cadence
            targetYaw += Float(sin(now * 1.7)) * 0.05 * cadence
            targetRoll += Float(cos(now * 2.1)) * 0.03 * cadence
            workingShapes[.browOuterUpLeft] = clamp01(smoothedJawOpen * 0.35)
            workingShapes[.browOuterUpRight] = clamp01(smoothedJawOpen * 0.35)
            targetBlush = 0.14

        case .idle, .denied, .unavailable:
            workingShapes[.mouthSmileLeft] = 0.06
            workingShapes[.mouthSmileRight] = 0.06
        }

        // Apply speech lip-sync weights
        workingShapes[.jawOpen] = clamp01(smoothedJawOpen)
        workingShapes[.mouthClose] = clamp01(smoothedMouthClose)
        if smoothedMouthClose > 0.25 {
            let press = clamp01((smoothedMouthClose - 0.25) * 0.45)
            raiseShape(&workingShapes, .mouthPressLeft, press)
            raiseShape(&workingShapes, .mouthPressRight, press)
        }
        workingShapes[.mouthFunnel] = clamp01(smoothedFunnel)
        workingShapes[.mouthPucker] = clamp01(smoothedPucker)
        workingShapes[.mouthStretchLeft] = clamp01(smoothedStretch)
        workingShapes[.mouthStretchRight] = clamp01(smoothedStretch)
        raiseShape(&workingShapes, .mouthSmileLeft, smoothedSmileViseme)
        raiseShape(&workingShapes, .mouthSmileRight, smoothedSmileViseme)

        // 4. Micro-expression overlay channel
        if let req = expression {
            let envelope = expressionEnvelope(request: req, now: now)
            if envelope > 0.001 {
                let weight = min(max(req.intensity * envelope, 0), 1)
                applyExpression(
                    req.expression,
                    weight: weight,
                    isSpeaking: voiceState == .speaking,
                    shapes: &workingShapes,
                    pitch: &targetPitch,
                    yaw: &targetYaw,
                    roll: &targetRoll,
                    blush: &targetBlush
                )
            }
        }

        smoothedPitch = smoothApproach(smoothedPitch, target: targetPitch, dt: dt, attack: 10, release: 10)
        smoothedYaw = smoothApproach(smoothedYaw, target: targetYaw, dt: dt, attack: 10, release: 10)
        smoothedRoll = smoothApproach(smoothedRoll, target: targetRoll, dt: dt, attack: 10, release: 10)
        smoothedBlush = smoothApproach(smoothedBlush, target: targetBlush, dt: dt, attack: 8, release: 6)

        let breathingOffset = Float(sin(now * 1.7)) * 0.008

        return AvatarPoseFrame(
            blendShapes: workingShapes,
            headPitch: smoothedPitch,
            headYaw: smoothedYaw,
            headRoll: smoothedRoll,
            breathingOffset: breathingOffset,
            blushAmount: smoothedBlush
        )
    }

    private func advanceBlink(dt: TimeInterval, now: TimeInterval, voiceState: VoiceChatState) -> Float {
        if let progress = blinkProgress {
            let next = progress + dt
            if next >= blinkDuration {
                blinkProgress = nil
                let jitter = Double((abs(Int(now * 1000)) % 2200)) / 1000.0
                let baseInterval: Double = (voiceState == .thinking) ? 2.4 : 3.0
                nextBlinkAt = now + baseInterval + jitter
                return 0
            } else {
                blinkProgress = next
                let phase = next / blinkDuration
                return Float(sin(phase * Double.pi))
            }
        } else if now >= nextBlinkAt {
            blinkProgress = 0
            return 0.1
        }
        return 0
    }

    private func expressionEnvelope(request: AvatarExpressionRequest, now: TimeInterval) -> Float {
        let elapsed = now - request.issuedAt
        guard elapsed >= 0, elapsed <= request.duration else { return 0 }
        let fadeIn = min(0.22, request.duration * 0.25)
        let fadeOut = min(0.35, request.duration * 0.35)
        if elapsed < fadeIn {
            return Float(elapsed / max(fadeIn, 0.001))
        }
        let remaining = request.duration - elapsed
        if remaining < fadeOut {
            return Float(remaining / max(fadeOut, 0.001))
        }
        return 1.0
    }

    private func applyExpression(
        _ expression: AvatarExpression,
        weight: Float,
        isSpeaking: Bool,
        shapes: inout [ARKitBlendShape: Float],
        pitch: inout Float,
        yaw: inout Float,
        roll: inout Float,
        blush: inout Float
    ) {
        switch expression {
        case .neutral:
            break

        case .smile:
            shapes[.mouthSmileLeft] = max(shapes[.mouthSmileLeft] ?? 0, 0.85 * weight)
            shapes[.mouthSmileRight] = max(shapes[.mouthSmileRight] ?? 0, 0.85 * weight)
            shapes[.cheekSquintLeft] = max(shapes[.cheekSquintLeft] ?? 0, 0.55 * weight)
            shapes[.cheekSquintRight] = max(shapes[.cheekSquintRight] ?? 0, 0.55 * weight)
            shapes[.eyeSquintLeft] = max(shapes[.eyeSquintLeft] ?? 0, 0.35 * weight)
            shapes[.eyeSquintRight] = max(shapes[.eyeSquintRight] ?? 0, 0.35 * weight)
            blush = max(blush, 0.35 * weight)

        case .wink:
            shapes[.eyeBlinkLeft] = max(shapes[.eyeBlinkLeft] ?? 0, 0.98 * weight)
            shapes[.cheekSquintLeft] = max(shapes[.cheekSquintLeft] ?? 0, 0.65 * weight)
            shapes[.mouthSmileLeft] = max(shapes[.mouthSmileLeft] ?? 0, 0.68 * weight)
            shapes[.mouthSmileRight] = max(shapes[.mouthSmileRight] ?? 0, 0.52 * weight)
            roll += 0.11 * weight
            yaw += -0.06 * weight
            blush = max(blush, 0.30 * weight)

        case .pout:
            // Preserve partial jaw articulation if speaking while pouting.
            let puckerBoost = isSpeaking ? 0.55 * weight : 0.85 * weight
            shapes[.mouthPucker] = max(shapes[.mouthPucker] ?? 0, puckerBoost)
            shapes[.mouthFunnel] = max(shapes[.mouthFunnel] ?? 0, 0.32 * weight)
            shapes[.mouthFrownLeft] = max(shapes[.mouthFrownLeft] ?? 0, 0.38 * weight)
            shapes[.mouthFrownRight] = max(shapes[.mouthFrownRight] ?? 0, 0.38 * weight)
            shapes[.browInnerUp] = max(shapes[.browInnerUp] ?? 0, 0.38 * weight)
            roll += -0.08 * weight
            pitch += 0.05 * weight

        case .puffCheeks:
            shapes[.cheekPuff] = max(shapes[.cheekPuff] ?? 0, 0.96 * weight)
            if !isSpeaking {
                shapes[.jawOpen] = (shapes[.jawOpen] ?? 0) * (1 - 0.85 * weight)
                shapes[.mouthClose] = max(shapes[.mouthClose] ?? 0, 0.82 * weight)
            }
            shapes[.mouthPucker] = max(shapes[.mouthPucker] ?? 0, 0.36 * weight)
            shapes[.eyeSquintLeft] = max(shapes[.eyeSquintLeft] ?? 0, 0.42 * weight)
            shapes[.eyeSquintRight] = max(shapes[.eyeSquintRight] ?? 0, 0.42 * weight)
            blush = max(blush, 0.52 * weight)
            roll += 0.06 * weight

        case .shy:
            shapes[.eyeLookDownLeft] = max(shapes[.eyeLookDownLeft] ?? 0, 0.45 * weight)
            shapes[.eyeLookDownRight] = max(shapes[.eyeLookDownRight] ?? 0, 0.45 * weight)
            shapes[.eyeLookInLeft] = max(shapes[.eyeLookInLeft] ?? 0, 0.25 * weight)
            shapes[.eyeLookOutRight] = max(shapes[.eyeLookOutRight] ?? 0, 0.25 * weight)
            shapes[.mouthSmileLeft] = max(shapes[.mouthSmileLeft] ?? 0, 0.42 * weight)
            shapes[.mouthSmileRight] = max(shapes[.mouthSmileRight] ?? 0, 0.42 * weight)
            shapes[.browInnerUp] = max(shapes[.browInnerUp] ?? 0, 0.25 * weight)
            pitch += 0.12 * weight
            roll += 0.09 * weight
            blush = max(blush, 0.82 * weight)

        case .surprised:
            shapes[.eyeWideLeft] = max(shapes[.eyeWideLeft] ?? 0, 0.88 * weight)
            shapes[.eyeWideRight] = max(shapes[.eyeWideRight] ?? 0, 0.88 * weight)
            shapes[.browInnerUp] = max(shapes[.browInnerUp] ?? 0, 0.82 * weight)
            shapes[.browOuterUpLeft] = max(shapes[.browOuterUpLeft] ?? 0, 0.78 * weight)
            shapes[.browOuterUpRight] = max(shapes[.browOuterUpRight] ?? 0, 0.78 * weight)
            shapes[.jawOpen] = max(shapes[.jawOpen] ?? 0, 0.46 * weight)
            pitch += -0.07 * weight

        case .thinking:
            shapes[.eyeLookUpLeft] = max(shapes[.eyeLookUpLeft] ?? 0, 0.52 * weight)
            shapes[.eyeLookUpRight] = max(shapes[.eyeLookUpRight] ?? 0, 0.52 * weight)
            shapes[.browInnerUp] = max(shapes[.browInnerUp] ?? 0, 0.45 * weight)
            shapes[.mouthPressLeft] = max(shapes[.mouthPressLeft] ?? 0, 0.42 * weight)
            shapes[.mouthPressRight] = max(shapes[.mouthPressRight] ?? 0, 0.42 * weight)
            roll += -0.09 * weight
            yaw += 0.12 * weight
        }
    }

    private func clamp01(_ value: Float) -> Float {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }

    private func raiseShape(_ shapes: inout [ARKitBlendShape: Float], _ key: ARKitBlendShape, _ value: Float) {
        let clamped = clamp01(value)
        if let existing = shapes[key], existing >= clamped { return }
        shapes[key] = clamped
    }

    private func smoothApproach(
        _ current: Float,
        target: Float,
        dt: TimeInterval,
        attack: Float,
        release: Float
    ) -> Float {
        let rate = target >= current ? attack : release
        let alpha = 1.0 - exp(-rate * Float(dt))
        return current + (target - current) * min(max(alpha, 0), 1)
    }
}
