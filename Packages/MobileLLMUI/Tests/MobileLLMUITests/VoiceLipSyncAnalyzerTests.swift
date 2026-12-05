// SPDX-License-Identifier: MIT

import AVFoundation
import XCTest
@testable import MobileLLMUI

final class VoiceLipSyncAnalyzerTests: XCTestCase {
    func testSilenceAndNonFiniteSamplesReturnSilent() {
        XCTAssertEqual(VoiceLipSyncAnalyzer.analyze(samples: [], sampleRate: 24_000), .silent)

        let zeros = [Float](repeating: 0, count: 1024)
        XCTAssertEqual(VoiceLipSyncAnalyzer.analyze(samples: zeros, sampleRate: 24_000), .silent)

        let badSamples: [Float] = [.nan, .infinity, -.infinity, 0, 0]
        XCTAssertEqual(VoiceLipSyncAnalyzer.analyze(samples: badSamples, sampleRate: 24_000), .silent)
    }

    func testLowFrequencyVowelWaveOpensJawAndRoundsLips() {
        let sampleRate = 24_000.0
        let count = 2048
        let samples = (0..<count).map { idx -> Float in
            let t = Double(idx) / sampleRate
            return Float(0.28 * sin(2.0 * Double.pi * 280.0 * t))
        }

        let viseme = VoiceLipSyncAnalyzer.analyze(samples: samples, sampleRate: sampleRate)
        XCTAssertGreaterThan(viseme.energy, 0.3)
        XCTAssertGreaterThan(viseme.jawOpen, 0.25)
        XCTAssertGreaterThan(viseme.mouthFunnel, viseme.mouthStretch)
    }

    func testHighFrequencySibilantWaveElevatesMouthStretch() {
        let sampleRate = 24_000.0
        let count = 2048
        let samples = (0..<count).map { idx -> Float in
            let t = Double(idx) / sampleRate
            return Float(0.28 * sin(2.0 * Double.pi * 4200.0 * t))
        }

        let viseme = VoiceLipSyncAnalyzer.analyze(samples: samples, sampleRate: sampleRate)
        XCTAssertGreaterThan(viseme.energy, 0.3)
        XCTAssertGreaterThan(viseme.mouthStretch, viseme.mouthFunnel)
    }

    func testFallbackVisemeRespondsToSentenceAndSilence() {
        let silent = VoiceLipSyncAnalyzer.fallbackViseme(level: 0, time: 1.0, sentence: "")
        XCTAssertEqual(silent, .silent)

        let active = VoiceLipSyncAnalyzer.fallbackViseme(level: 0.6, time: 0.4, sentence: "你好呀")
        XCTAssertGreaterThan(active.jawOpen, 0.1)
        XCTAssertLessThanOrEqual(active.jawOpen, 0.55)
        XCTAssertGreaterThan(active.energy, 0.5)

        // Ensure synthetic speech cadence also closes lips between syllables rather than hovering open continuously.
        let sampled = stride(from: 0.0, through: 1.5, by: 0.05).map { t in
            VoiceLipSyncAnalyzer.fallbackViseme(level: 0.6, time: t, sentence: "你好呀")
        }
        XCTAssertTrue(sampled.contains(where: { $0.jawOpen < 0.02 && $0.mouthClose > 0.1 }))
    }

    func testBufferAnalysisMatchesSampleAnalysisWithoutInterleavedDrift() throws {
        let sampleRate = 24_000.0
        let frameCount = 1024
        let samples = (0..<frameCount).map { idx -> Float in
            let t = Double(idx) / sampleRate
            return Float(0.25 * sin(2.0 * Double.pi * 320.0 * t))
        }

        let monoFormat = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)
        )
        let monoBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(frameCount)))
        monoBuffer.frameLength = AVAudioFrameCount(frameCount)
        let monoPtr = try XCTUnwrap(monoBuffer.floatChannelData?[0])
        for i in 0..<frameCount {
            monoPtr[i] = samples[i]
        }

        let expected = VoiceLipSyncAnalyzer.analyze(samples: samples, sampleRate: sampleRate)
        let combined = VoiceLipSyncAnalyzer.analyzeWithNormalizedRMS(buffer: monoBuffer)
        XCTAssertEqual(combined.viseme, expected)
        XCTAssertGreaterThan(combined.level, 0.2)
    }
}
