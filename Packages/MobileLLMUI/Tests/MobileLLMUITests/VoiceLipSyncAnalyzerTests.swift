// SPDX-License-Identifier: MIT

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
        XCTAssertGreaterThan(active.energy, 0.5)
    }
}
