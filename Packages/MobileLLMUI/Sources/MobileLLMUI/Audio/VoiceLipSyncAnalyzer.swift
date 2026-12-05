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
    public let mouthClose: Float
    public let energy: Float

    public static let silent = AvatarVisemeFrame(
        jawOpen: 0,
        mouthFunnel: 0,
        mouthPucker: 0,
        mouthStretch: 0,
        mouthSmile: 0,
        mouthClose: 0,
        energy: 0
    )

    public init(
        jawOpen: Float,
        mouthFunnel: Float,
        mouthPucker: Float,
        mouthStretch: Float,
        mouthSmile: Float,
        mouthClose: Float = 0,
        energy: Float
    ) {
        self.jawOpen = Self.clamp01(jawOpen)
        self.mouthFunnel = Self.clamp01(mouthFunnel)
        self.mouthPucker = Self.clamp01(mouthPucker)
        self.mouthStretch = Self.clamp01(mouthStretch)
        self.mouthSmile = Self.clamp01(mouthSmile)
        self.mouthClose = Self.clamp01(mouthClose)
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
            mouthClose: mouthClose * clamped,
            energy: energy * clamped
        )
    }

    private static func clamp01(_ value: Float) -> Float {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }
}

/// Lightweight 3-band spectral energy analyzer turning Float32 PCM chunks into lip-sync visemes
/// in a single zero-allocation pass.
public enum VoiceLipSyncAnalyzer: Sendable {
    private static let noiseFloorRMS: Float = 0.006

    /// Extracts a viseme frame from an `AVAudioPCMBuffer` without heap allocations.
    public static func analyze(buffer: AVAudioPCMBuffer) -> AvatarVisemeFrame {
        analyzeWithNormalizedRMS(buffer: buffer).viseme
    }

    /// Computes both normalized playback RMS (for audio-level meters/barge-in) and lip-sync viseme
    /// in a single pass over `buffer.floatChannelData` with zero intermediate array allocations.
    public static func analyzeWithNormalizedRMS(buffer: AVAudioPCMBuffer) -> (level: Float, viseme: AvatarVisemeFrame) {
        let frameLength = Int(buffer.frameLength)
        let channelCount = max(Int(buffer.format.channelCount), 1)
        guard frameLength > 0,
              buffer.format.commonFormat == .pcmFormatFloat32,
              let channels = buffer.floatChannelData
        else {
            return (0, .silent)
        }

        let invChannels = 1.0 / Float(channelCount)
        if buffer.format.isInterleaved {
            let ptr = channels[0]
            var rawSumSq: Float = 0
            let viseme = analyzeStream(frameCount: frameLength, sampleRate: buffer.format.sampleRate) { i in
                var sum: Float = 0
                let base = i * channelCount
                for ch in 0..<channelCount {
                    let s = ptr[base + ch]
                    let safe = s.isFinite ? s : 0
                    rawSumSq += safe * safe
                    sum += safe
                }
                return sum * invChannels
            }
            let level = VoiceBargeInDetector.normalizeRMS(sqrt(rawSumSq / Float(frameLength * channelCount)))
            return (level, viseme)
        } else if channelCount == 1 {
            let ptr = channels[0]
            var rawSumSq: Float = 0
            let viseme = analyzeStream(frameCount: frameLength, sampleRate: buffer.format.sampleRate) { i in
                let s = ptr[i]
                let safe = s.isFinite ? s : 0
                rawSumSq += safe * safe
                return safe
            }
            let level = VoiceBargeInDetector.normalizeRMS(sqrt(rawSumSq / Float(frameLength)))
            return (level, viseme)
        } else {
            var rawSumSq: Float = 0
            let viseme = analyzeStream(frameCount: frameLength, sampleRate: buffer.format.sampleRate) { i in
                var sum: Float = 0
                for ch in 0..<channelCount {
                    let s = channels[ch][i]
                    let safe = s.isFinite ? s : 0
                    rawSumSq += safe * safe
                    sum += safe
                }
                return sum * invChannels
            }
            let level = VoiceBargeInDetector.normalizeRMS(sqrt(rawSumSq / Float(frameLength * channelCount)))
            return (level, viseme)
        }
    }

    /// Analyzes mono Float32 samples into low (~150-650Hz), mid (~650-2200Hz), and high (>2200Hz) bands.
    public static func analyze(samples: [Float], sampleRate: Double) -> AvatarVisemeFrame {
        guard !samples.isEmpty else { return .silent }
        return samples.withUnsafeBufferPointer { buf in
            analyzeStream(frameCount: buf.count, sampleRate: sampleRate) { i in
                let raw = buf[i]
                return raw.isFinite ? raw : 0
            }
        }
    }

    @inline(__always)
    private static func analyzeStream(
        frameCount: Int,
        sampleRate: Double,
        sampleAt: (Int) -> Float
    ) -> AvatarVisemeFrame {
        guard frameCount > 0 else { return .silent }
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

        for i in 0..<frameCount {
            let x = sampleAt(i)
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

        let invCount = 1.0 / Float(frameCount)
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

        // Compress perceptual dBFS energy into natural conversational jaw travel (~0.18-0.52)
        // instead of holding the jaw wide open at 0.7-0.9 throughout speech.
        let speechDrive = pow(energy, 1.45)
        let vowelStrength = min(max(lowShare * 0.85 + midShare * 0.55 - highShare * 0.40, 0), 1)
        let jawOpen = min(max(speechDrive * (0.14 + vowelStrength * 0.44), 0), 0.62)

        // Mutually suppress rounding (funnel/pucker) vs spreading (stretch) so lip shapes read clearly.
        let roundBias = max(0, lowShare * 1.15 - (highShare * 0.85 + midShare * 0.25))
        let spreadBias = max(0, highShare * 1.25 + midShare * 0.35 - lowShare * 0.55)

        let mouthFunnel = min(max(speechDrive * roundBias * 0.72, 0), 0.70)
        let mouthPucker = min(max(speechDrive * max(0, lowShare - midShare - highShare * 0.35) * 0.68, 0), 0.60)
        let mouthStretch = min(max(speechDrive * spreadBias * 0.72, 0), 0.70)
        let mouthSmile = min(max(speechDrive * (midShare * 0.32 + 0.06), 0), 0.38)
        let mouthClose = min(max(speechDrive * max(0, highShare - lowShare) * 0.35 + (1.0 - speechDrive) * 0.14, 0), 0.25)

        return AvatarVisemeFrame(
            jawOpen: jawOpen,
            mouthFunnel: mouthFunnel,
            mouthPucker: mouthPucker,
            mouthStretch: mouthStretch,
            mouthSmile: mouthSmile,
            mouthClose: mouthClose,
            energy: energy
        )
    }

    /// Generates a smooth, natural-looking synthetic viseme when TTS audio bypasses `EnginePlaybackController`
    /// (for example `AppleSystemTTSEngine` speaking directly via `AVSpeechSynthesizer`).
    public static func fallbackViseme(level: Float, time: TimeInterval, sentence: String) -> AvatarVisemeFrame {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveLevel = max(level, trimmed.isEmpty ? 0 : 0.52)
        guard effectiveLevel > 0.02 else { return .silent }

        // Multi-frequency syllable & phrase cadence that actually closes between syllables and pauses briefly.
        let syllableCarrier = sin(time * 13.5 + 1.5) * 0.68 + sin(time * 22.0 + 0.4) * 0.32
        let phraseGate = sin(time * 2.7 + 0.4) * 0.5 + 0.5
        let openGate = max(0.0, Float(syllableCarrier)) * Float(0.35 + 0.65 * phraseGate)

        // Alternate vowel shapes (open, rounded, spread) rather than a single up-down sine wave.
        let shapeCycle = sin(time * 5.8 + 0.3)
        let roundRatio = Float(max(0.0, shapeCycle))
        let spreadRatio = Float(max(0.0, -shapeCycle))

        let drive = pow(effectiveLevel, 1.2)
        let jawOpen = min(0.52, drive * openGate * 0.65)
        let mouthClose = min(0.28, drive * max(0, 0.55 - openGate) * 0.55)
        let mouthFunnel = min(0.55, drive * openGate * roundRatio * 0.52)
        let mouthPucker = min(0.45, drive * (1.0 - openGate * 0.6) * roundRatio * 0.38)
        let mouthStretch = min(0.55, drive * openGate * spreadRatio * 0.52)

        return AvatarVisemeFrame(
            jawOpen: jawOpen,
            mouthFunnel: mouthFunnel,
            mouthPucker: mouthPucker,
            mouthStretch: mouthStretch,
            mouthSmile: min(0.24, drive * 0.16),
            mouthClose: mouthClose,
            energy: effectiveLevel
        )
    }
}
