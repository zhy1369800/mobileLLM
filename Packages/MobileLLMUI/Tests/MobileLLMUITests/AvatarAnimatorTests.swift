// SPDX-License-Identifier: MIT

import XCTest
@testable import MobileLLMUI

final class AvatarAnimatorTests: XCTestCase {
    func testSpeakingOpensJawAndBargeInClosesMouthQuickly() {
        let animator = AvatarAnimator(initialTime: 0)
        let activeViseme = AvatarVisemeFrame(
            jawOpen: 0.85,
            mouthFunnel: 0.30,
            mouthPucker: 0.10,
            mouthStretch: 0.20,
            mouthSmile: 0.15,
            energy: 0.8
        )

        var lastPose = AvatarPoseFrame()
        var now: TimeInterval = 0
        for _ in 0..<12 {
            now += 1.0 / 60.0
            lastPose = animator.step(
                dt: 1.0 / 60.0,
                voiceState: .speaking,
                viseme: activeViseme,
                audioLevel: 0.8,
                expression: nil,
                now: now
            )
        }
        XCTAssertGreaterThan(lastPose.weight(for: .jawOpen), 0.65)

        // Simulate user barge-in: state switches immediately to .listening.
        for _ in 0..<18 {
            now += 1.0 / 60.0
            lastPose = animator.step(
                dt: 1.0 / 60.0,
                voiceState: .listening,
                viseme: activeViseme,
                audioLevel: 0.1,
                expression: nil,
                now: now
            )
        }
        XCTAssertLessThan(lastPose.weight(for: .jawOpen), 0.05)
    }

    func testMicroExpressionOverlaysAndFadesOutAfterDuration() {
        let animator = AvatarAnimator(initialTime: 100)
        let request = AvatarExpressionRequest(
            expression: .puffCheeks,
            intensity: 0.9,
            duration: 1.2,
            issuedAt: 10.0
        )

        let peak = animator.step(
            dt: 1.0 / 60.0,
            voiceState: .listening,
            viseme: .silent,
            audioLevel: 0,
            expression: request,
            now: 10.6
        )
        XCTAssertGreaterThan(peak.weight(for: .cheekPuff), 0.75)
        XCTAssertGreaterThan(peak.blushAmount, 0.05)

        let winkRequest = AvatarExpressionRequest(
            expression: .wink,
            intensity: 1.0,
            duration: 1.0,
            issuedAt: 20.0
        )
        let winkPeak = animator.step(
            dt: 1.0 / 60.0,
            voiceState: .listening,
            viseme: .silent,
            audioLevel: 0,
            expression: winkRequest,
            now: 20.5
        )
        XCTAssertGreaterThan(winkPeak.weight(for: .eyeBlinkLeft), 0.9)

        let expired = animator.step(
            dt: 1.0 / 60.0,
            voiceState: .listening,
            viseme: .silent,
            audioLevel: 0,
            expression: winkRequest,
            now: 22.0
        )
        XCTAssertLessThan(expired.weight(for: .eyeBlinkLeft), 0.1)
    }

    func testThinkingStateShiftsGazeAndTiltsHead() {
        let animator = AvatarAnimator(initialTime: 100)
        var pose = AvatarPoseFrame()
        var now: TimeInterval = 0
        for _ in 0..<24 {
            now += 1.0 / 60.0
            pose = animator.step(
                dt: 1.0 / 60.0,
                voiceState: .thinking,
                viseme: .silent,
                audioLevel: 0,
                expression: nil,
                now: now
            )
        }

        XCTAssertGreaterThan(pose.weight(for: .eyeLookUpLeft), 0.3)
        XCTAssertGreaterThan(abs(pose.headYaw), 0.04)
    }

    func testNaturalBlinkTriggersWithinExpectedInterval() {
        let animator = AvatarAnimator(initialTime: 0)
        var maxBlink: Float = 0
        var now: TimeInterval = 0
        for _ in 0..<300 {
            now += 1.0 / 60.0
            let pose = animator.step(
                dt: 1.0 / 60.0,
                voiceState: .idle,
                viseme: .silent,
                audioLevel: 0,
                expression: nil,
                now: now
            )
            maxBlink = max(maxBlink, pose.weight(for: .eyeBlinkLeft))
        }
        XCTAssertGreaterThan(maxBlink, 0.7)
    }

    func testBlendShapeMatchingHandlesExactPrefixesAndBlenderNumericSuffixes() {
        XCTAssertEqual(ARKitBlendShape.matching("jawOpen"), .jawOpen)
        XCTAssertEqual(ARKitBlendShape.matching("jawOpen3"), .jawOpen)
        XCTAssertEqual(ARKitBlendShape.matching("eyeBlinkLeft.001"), .eyeBlinkLeft)
        XCTAssertEqual(ARKitBlendShape.matching("Wolf3D_Head:mouthFunnel4"), .mouthFunnel)
        XCTAssertEqual(ARKitBlendShape.matching("face_mouthSmileLeft_2"), .mouthSmileLeft)
        XCTAssertNil(ARKitBlendShape.matching("viseme_sil3"))
    }
}
