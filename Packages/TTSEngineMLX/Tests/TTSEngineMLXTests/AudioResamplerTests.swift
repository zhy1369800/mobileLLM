// SPDX-License-Identifier: MIT

import Foundation
import XCTest
import TTSAudioCommon

final class AudioResamplerTests: XCTestCase {
    private func makeSineWave(frequencyHz: Double, sampleRate: Int, durationSeconds: Double) -> [Float] {
        let count = Int(Double(sampleRate) * durationSeconds)
        return (0..<count).map { index in
            Float(sin(2.0 * Double.pi * frequencyHz * Double(index) / Double(sampleRate)))
        }
    }

    private func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        let sumSquares = samples.reduce(Float(0)) { partial, sample in
            partial + sample * sample
        }
        return sqrt(sumSquares / Float(samples.count))
    }

    func testResamplePassThroughOnMatchingRateOrEmpty() {
        XCTAssertEqual(AudioFileLoader.resample([], from: 48_000, to: 16_000), [])

        let input: [Float] = [0.25, -0.5, 0.75]
        XCTAssertEqual(AudioFileLoader.resample(input, from: 24_000, to: 24_000), input)
    }

    func testResampleProducesExpectedLengthAcrossSpeechRates() {
        let pairs: [(source: Int, target: Int)] = [
            (48_000, 16_000),
            (48_000, 24_000),
            (44_100, 16_000),
            (44_100, 24_000),
            (16_000, 24_000),
        ]

        for pair in pairs {
            let input = makeSineWave(frequencyHz: 440, sampleRate: pair.source, durationSeconds: 1.0)
            let output = AudioFileLoader.resample(input, from: pair.source, to: pair.target)
            let expected = Int((Double(input.count) * Double(pair.target) / Double(pair.source)).rounded())
            XCTAssertEqual(output.count, expected, "Mismatch for \(pair.source) -> \(pair.target)")
        }
    }

    func testResampleAttenuatesOutOfBandFrequencyWhilePreservingInBandSpeech() {
        let inBand = makeSineWave(frequencyHz: 1_000, sampleRate: 48_000, durationSeconds: 1.0)
        let inBandResampled = AudioFileLoader.resample(inBand, from: 48_000, to: 16_000)
        XCTAssertGreaterThan(rms(inBandResampled), 0.65)

        // 14 kHz is above the 8 kHz Nyquist of 16 kHz; anti-aliased SRC must reject it
        // instead of folding it back into speech frequencies.
        let outOfBand = makeSineWave(frequencyHz: 14_000, sampleRate: 48_000, durationSeconds: 1.0)
        let outOfBandResampled = AudioFileLoader.resample(outOfBand, from: 48_000, to: 16_000)
        XCTAssertLessThan(rms(outOfBandResampled), 0.05)
    }

    func testResampleLongClipMaintainsAntiAliasingAcrossChunks() {
        let inBandLong = makeSineWave(frequencyHz: 1_000, sampleRate: 48_000, durationSeconds: 10.0)
        let inBandOut = AudioFileLoader.resample(inBandLong, from: 48_000, to: 16_000)
        XCTAssertEqual(inBandOut.count, 160_000)
        XCTAssertGreaterThan(rms(inBandOut), 0.65)

        let outOfBandLong = makeSineWave(frequencyHz: 14_000, sampleRate: 48_000, durationSeconds: 10.0)
        let outOfBandOut = AudioFileLoader.resample(outOfBandLong, from: 48_000, to: 16_000)
        XCTAssertEqual(outOfBandOut.count, 160_000)
        XCTAssertLessThan(rms(outOfBandOut), 0.05)
    }

    func testResampleSanitizesNonFiniteInputs() {
        var corrupted = makeSineWave(frequencyHz: 440, sampleRate: 48_000, durationSeconds: 0.25)
        corrupted[0] = .nan
        corrupted[1_000] = .infinity
        corrupted[5_000] = -.infinity

        let output = AudioFileLoader.resample(corrupted, from: 48_000, to: 16_000)
        XCTAssertEqual(output.count, 4_000)
        XCTAssertTrue(output.allSatisfy(\.isFinite))
    }
}
