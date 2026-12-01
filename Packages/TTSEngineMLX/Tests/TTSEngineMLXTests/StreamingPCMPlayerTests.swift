// SPDX-License-Identifier: MIT

import AVFoundation
import XCTest
@testable import TTSEngineMLX

final class StreamingPCMPlayerTests: XCTestCase {
    func testMakeMonoFloatBufferRejectsInvalidInputs() {
        XCTAssertNil(LocalStreamingPCMPlayer.makeMonoFloatBuffer(samples: [], sampleRate: 24_000))
        XCTAssertNil(LocalStreamingPCMPlayer.makeMonoFloatBuffer(samples: [0.1, 0.2], sampleRate: 0))
        XCTAssertNil(LocalStreamingPCMPlayer.makeMonoFloatBuffer(samples: [0.1, 0.2], sampleRate: -1))
    }

    func testMakeMonoFloatBufferSanitizesAndClampsSamples() throws {
        let input: [Float] = [0.25, .nan, .infinity, -.infinity, 1.5, -1.8, -0.5]
        let buffer = try XCTUnwrap(
            LocalStreamingPCMPlayer.makeMonoFloatBuffer(samples: input, sampleRate: 24_000)
        )
        XCTAssertEqual(buffer.frameLength, AVAudioFrameCount(input.count))
        XCTAssertEqual(buffer.format.sampleRate, 24_000)
        XCTAssertEqual(buffer.format.channelCount, 1)

        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        XCTAssertEqual(channel[0], 0.25, accuracy: 1e-6)
        XCTAssertEqual(channel[1], 0.0, accuracy: 1e-6)
        XCTAssertEqual(channel[2], 0.0, accuracy: 1e-6)
        XCTAssertEqual(channel[3], 0.0, accuracy: 1e-6)
        XCTAssertEqual(channel[4], 1.0, accuracy: 1e-6)
        XCTAssertEqual(channel[5], -1.0, accuracy: 1e-6)
        XCTAssertEqual(channel[6], -0.5, accuracy: 1e-6)
    }

    func testClampedRateNormalizesBoundsAndNonFinite() {
        XCTAssertEqual(LocalStreamingPCMPlayer.clampedRate(.nan), 1.0, accuracy: 1e-6)
        XCTAssertEqual(LocalStreamingPCMPlayer.clampedRate(.infinity), 1.0, accuracy: 1e-6)
        XCTAssertEqual(LocalStreamingPCMPlayer.clampedRate(0.1), Float(LocalTTSAudioTimeStretcher.minRate), accuracy: 1e-6)
        XCTAssertEqual(LocalStreamingPCMPlayer.clampedRate(4.0), Float(LocalTTSAudioTimeStretcher.maxRate), accuracy: 1e-6)
        XCTAssertEqual(LocalStreamingPCMPlayer.clampedRate(1.25), 1.25, accuracy: 1e-6)
    }
}
