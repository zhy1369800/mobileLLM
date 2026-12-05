// SPDX-License-Identifier: MIT

import AVFoundation
import Foundation

/// Normalized mouth-shape frame extracted from TTS PCM buffers (or synthetic cadence fallback)
/// to drive real-time ARKit BlendShape lip synchronization without triggering SwiftUI diffs.
public struct AvatarVisemeFrame: Equatable, Sendable {
    public let jawOpen: Float
    public let mouthFunnel: Float
    public let mouthPucker: Float
    public let mouthStretch: Float
    public let mouthSmile: Float
    public let energy: Float

    public static let silent = AvatarVisemeFrame(
        jawOpen: 0,
        mouthFunnel: 0,
        mouthPucker: 0,
        mouthStretch: 0,
        mouthSmile: 0,
        energy: 0
    )

    public init(
        jawOpen: Float,
        mouthFunnel: Float,
        mouthPucker: Float,
        mouthStretch: Float,
        mouthSmile: Float,
        energy: Float
    ) {
        self.jawOpen = Self.clamp01(jawOpen)
        self.mouthFunnel = Self.clamp01(mouthFunnel)
        self.mouthPucker = Self.clamp01(mouthPucker)
        self.mouthStretch = Self.clamp01(mouthStretch)
        self.mouthSmile = Self.clamp01(mouthSmile)
        self.energy = Self.clamp01(energy)
    }

    public func scaled(by factor: Float) -> AvatarVisemeFrame {
        let clamped = Self.clamp01(factor)
        guard clamped > 0.001 else { return .silent }
        return AvatarVisemeFrame(
            jawOpen: jawOpen * clamped,
            mouthFunnel: mouthFunnel * clamped,
            mouthPucker: mouthPucker * clamped,
            mouthStretch: mouthStretch * clamped,
            mouthSmile: mouthSmile * clamped,
            energy: energy * clamped
        )
    }

    private static func clamp01(_ value: Float) -> Float {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }
}

/// Lightweight 3-band spectral energy analyzer turning Float32 PCM chunks into lip-sync visemes.
public enum VoiceLipSyncAnalyzer: Sendable {
    private static let noiseFloorRMS: Float = 0.006

    /// Extracts a viseme frame from an `AVAudioPCMBuffer`. Returns `.silent` for empty/non-Float32 buffers.
    public static func analyze(buffer: AVAudioPCMBuffer) -> AvatarVisemeFrame {
        let frameLength = Int(buffer.frameLength)
        let channelCount = max(Int(buffer.format.channelCount), 1)
        guard frameLength > 0,
              buffer.format.commonFormat == .pcmFormatFloat32,
              let channels = buffer.floatChannelData
        else {
            return .silent
        }

        var mono = [Float](repeating: 0, count: frameLength)
        if buffer.format.isInterleaved {
            let ptr = channels[0]
            let invChannels = 1.0 / Float(channelCount)
            for i in 0..<frameLength {
                var sum: Float = 0
                let base = i * channelCount
                for ch in 0..<channelCount {
                    let s = ptr[base + ch]
                    sum += s.isFinite ? s : 0
                }
                mono[i] = sum * invChannels
            }
        } else {
            let invChannels = 1.0 / Float(channelCount)
            for ch in 0..<channelCount {
                let ptr = channels[ch]
                for i in 0..<frameLength {
                    let s = ptr[i]
                    mono[i] += (s.isFinite ? s : 0) * invChannels
                }
            }
        }

        return analyze(samples: mono, sampleRate: buffer.format.sampleRate)
    }

    /// Analyzes mono Float32 samples into low (~150-650Hz), mid (~650-2200Hz), and high (>2200Hz) bands.
    public static func analyze(samples: [Float], sampleRate: Double) -> AvatarVisemeFrame {
        guard !samples.isEmpty else { return .silent }
        let sr = max(sampleRate.isFinite ? sampleRate : 24_000, 8_000)

        // Single-pole crossovers for fast, deterministic O(N) band separation without FFT sizing constraints.
        let alphaHP = Float((1.0 / (2.0 * Double.pi * 120.0)) / ((1.0 / (2.0 * Double.pi * 120.0)) + (1.0 / sr)))
        let dt = 1.0 / sr
        let rcLow = 1.0 / (2.0 * Double.pi * 650.0)
        let rcMid = 1.0 / (2.0 * Double.pi * 2200.0)
        let alphaLow = Float(dt / (rcLow + dt))
        let alphaMid = Float(dt / (rcMid + dt))

        var prevIn: Float = 0
        var prevHP: Float = 0
        var lpLow: Float = 0
        var lpMid: Float = 0

        var sumTotalSq: Float = 0
        var sumLowSq: Float = 0
        var sumMidSq: Float = 0
        var sumHighSq: Float = 0

        for raw in samples {
            let x = raw.isFinite ? raw : 0
            let hp = alphaHP * (prevHP + x - prevIn)
            prevIn = x
            prevHP = hp

            lpLow += alphaLow * (hp - lpLow)
            lpMid += alphaMid * (hp - lpMid)

            let low = lpLow
            let mid = lpMid - lpLow
            let high = hp - lpMid

            sumTotalSq += hp * hp
            sumLowSq += low * low
            sumMidSq += mid * mid
            sumHighSq += high * high
        }

        let invCount = 1.0 / Float(samples.count)
        let totalRMS = sqrt(sumTotalSq * invCount)
        guard totalRMS > noiseFloorRMS else { return .silent }

        let energy = VoiceBargeInDetector.normalizeRMS(totalRMS)
        guard energy > 0.01 else { return .silent }

        let lowRMS = sqrt(sumLowSq * invCount)
        let midRMS = sqrt(sumMidSq * invCount)
        let highRMS = sqrt(sumHighSq * invCount)
        let bandSum = max(lowRMS + midRMS + highRMS, 1e-6)

        let lowShare = lowRMS / bandSum
        let midShare = midRMS / bandSum
        let highShare = highRMS / bandSum

        let jawOpen = min(max(energy * (0.48 + lowShare * 0.62 + midShare * 0.25), 0), 1)
        let mouthFunnel = min(max(energy * max(0, lowShare * 1.15 - highShare * 0.70) * 0.75, 0), 1)
        let mouthPucker = min(max(energy * max(0, (lowShare - midShare) * 1.35) * 0.65, 0), 1)
        let mouthStretch = min(max(energy * (highShare * 1.35 + midShare * 0.35) * 0.75, 0), 1)
        let mouthSmile = min(max(energy * (midShare * 0.45 + 0.10), 0), 0.55)

        return AvatarVisemeFrame(
            jawOpen: jawOpen,
            mouthFunnel: mouthFunnel,
            mouthPucker: mouthPucker,
            mouthStretch: mouthStretch,
            mouthSmile: mouthSmile,
            energy: energy
        )
    }

    /// Generates a smooth, natural-looking synthetic viseme when TTS audio bypasses `EnginePlaybackController`
    /// (for example `AppleSystemTTSEngine` speaking directly via `AVSpeechSynthesizer`).
    public static func fallbackViseme(level: Float, time: TimeInterval, sentence: String) -> AvatarVisemeFrame {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveLevel = max(level, trimmed.isEmpty ? 0 : 0.42)
        guard effectiveLevel > 0.02 else { return .silent }

        let syllablePhase = sin(time * 13.5) * 0.5 + 0.5
        let secondaryPhase = cos(time * 7.2 + 0.8) * 0.5 + 0.5
        let articulation = Float(0.32 + 0.68 * syllablePhase) * effectiveLevel

        return AvatarVisemeFrame(
            jawOpen: min(1, articulation * 0.85),
            mouthFunnel: min(1, Float(secondaryPhase) * effectiveLevel * 0.42),
            mouthPucker: min(1, Float(1.0 - syllablePhase) * effectiveLevel * 0.28),
            mouthStretch: min(1, Float(syllablePhase) * effectiveLevel * 0.34),
            mouthSmile: min(1, effectiveLevel * 0.18),
            energy: effectiveLevel
        )
    }
}
