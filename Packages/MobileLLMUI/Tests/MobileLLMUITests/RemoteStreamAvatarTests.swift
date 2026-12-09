// SPDX-License-Identifier: MIT

import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import LLMCore
@testable import MobileLLMUI

final class RemoteStreamAvatarTests: XCTestCase {
    func testWebsocketURLNormalization() {
        XCTAssertNil(RemoteAvatarProtocol.websocketURL(from: ""))
        XCTAssertNil(RemoteAvatarProtocol.websocketURL(from: "   "))
        XCTAssertNil(RemoteAvatarProtocol.websocketURL(from: "ftp://example.com"))
        XCTAssertNil(RemoteAvatarProtocol.websocketURL(from: "not-a-url"))

        XCTAssertEqual(
            RemoteAvatarProtocol.websocketURL(from: "http://192.168.1.10:8765")?.absoluteString,
            "ws://192.168.1.10:8765/ws/avatar"
        )
        XCTAssertEqual(
            RemoteAvatarProtocol.websocketURL(from: "https://avatar.example.com/")?.absoluteString,
            "wss://avatar.example.com/ws/avatar"
        )
        XCTAssertEqual(
            RemoteAvatarProtocol.websocketURL(from: "wss://avatar.example.com/custom/ws")?.absoluteString,
            "wss://avatar.example.com/custom/ws"
        )
    }

    func testHealthURLDerivation() {
        XCTAssertNil(RemoteAvatarProtocol.healthURL(from: ""))
        XCTAssertEqual(
            RemoteAvatarProtocol.healthURL(from: "http://192.168.1.10:8765")?.absoluteString,
            "http://192.168.1.10:8765/health"
        )
        XCTAssertEqual(
            RemoteAvatarProtocol.healthURL(from: "wss://avatar.example.com/ws/avatar")?.absoluteString,
            "https://avatar.example.com/health"
        )
        XCTAssertEqual(
            RemoteAvatarProtocol.healthURL(from: "https://avatar.example.com/proxy/")?.absoluteString,
            "https://avatar.example.com/proxy/health"
        )
    }

    func testAuthorizationHeaderFormatting() {
        XCTAssertNil(RemoteAvatarProtocol.authorizationHeader(apiKey: ""))
        XCTAssertNil(RemoteAvatarProtocol.authorizationHeader(apiKey: "   \n  "))
        XCTAssertEqual(
            RemoteAvatarProtocol.authorizationHeader(apiKey: "  secret-token  "),
            "Bearer secret-token"
        )
    }

    func testProtocolMessagesCodableRoundTrip() throws {
        let hello = RemoteAvatarClientMessage.hello(
            modelID: "ditto-v1",
            fps: 25,
            sampleRate: 16_000,
            portraitJPEGBase64: "abc="
        )
        let helloData = try JSONEncoder().encode(hello)
        let decodedHello = try JSONDecoder().decode(RemoteAvatarClientMessage.self, from: helloData)
        XCTAssertEqual(decodedHello, hello)

        let stateMsg = RemoteAvatarClientMessage.state(.thinking)
        XCTAssertEqual(stateMsg.type, "state")
        XCTAssertEqual(stateMsg.state, "thinking")

        let expr = AvatarExpressionRequest(
            expression: .wink,
            intensity: 0.85,
            duration: 2.5,
            issuedAt: 100
        )
        let exprMsg = RemoteAvatarClientMessage.expression(expr)
        XCTAssertEqual(exprMsg.type, "expression")
        XCTAssertEqual(exprMsg.name, "wink")
        XCTAssertEqual(exprMsg.intensity ?? 0, 0.85, accuracy: 0.001)

        let serverJSON = #"{"type":"ready","backend":"ditto-mock"}"#.data(using: .utf8)!
        let serverMsg = try JSONDecoder().decode(RemoteAvatarServerMessage.self, from: serverJSON)
        XCTAssertEqual(serverMsg.type, "ready")
        XCTAssertEqual(serverMsg.backend, "ditto-mock")
    }

    func testAudioEncoderResamplesAndClampsToPCM16k() {
        // 10ms at 48kHz (480 samples) -> 160 samples (320 bytes) at 16kHz
        let input48k = [Float](repeating: 0.5, count: 480)
        let data48k = RemoteAvatarAudioEncoder.encodeMonoFloat32ToPCM16k(samples: input48k, sampleRate: 48_000)
        XCTAssertEqual(data48k.count, 160 * 2)

        // Direct 16kHz clamping check
        let edgeSamples: [Float] = [0.0, 1.5, -1.5]
        let edgeData = RemoteAvatarAudioEncoder.encodeMonoFloat32ToPCM16k(samples: edgeSamples, sampleRate: 16_000)
        XCTAssertEqual(edgeData.count, 6)
        let decoded: [Int16] = edgeData.withUnsafeBytes { raw in
            let buf = raw.bindMemory(to: Int16.self)
            return buf.map { Int16(littleEndian: $0) }
        }
        XCTAssertEqual(decoded, [0, 32_767, -32_767])
    }

    func testAudioBufferEncodingHandlesStereoFloat32() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
        buffer.frameLength = 4
        let ch0 = try XCTUnwrap(buffer.floatChannelData?[0])
        let ch1 = try XCTUnwrap(buffer.floatChannelData?[1])
        for i in 0..<4 {
            ch0[i] = 1.0
            ch1[i] = -1.0
        }
        // Average of +1.0 and -1.0 is 0.0
        let pcm = try XCTUnwrap(RemoteAvatarAudioEncoder.encodeFloat32BufferToMonoPCM16k(buffer))
        XCTAssertEqual(pcm, Data(repeating: 0, count: 8))
    }

    @MainActor
    func testRemoteEngineReadinessAndContainerKeychainAPIKey() throws {
        let suite = "remote-avatar-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let tempDir = FileManager.default.temporaryDirectory
            .appending(component: "remote-avatar-container-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = AppSettings(defaults: defaults, fallbackDefaultModelID: "bonsai-8b", keychain: nil)
        let credentials = EphemeralOpenAICredentialStore()
        let container = AppContainer(
            engine: MockLLMEngine(),
            downloadBase: tempDir,
            downloader: { _, _ in tempDir },
            settings: settings,
            conversationStore: ConversationStore(directory: tempDir),
            openAICredentials: credentials
        )

        let remoteEngine = container.avatarController.engine(for: .remoteStream)
        XCTAssertTrue(remoteEngine is RemoteStreamAvatarEngine)
        XCTAssertFalse(remoteEngine.isReady)

        settings.remoteAvatarBaseURL = "http://192.168.1.20:8765"
        XCTAssertTrue(remoteEngine.isReady)
        XCTAssertTrue(remoteEngine.supportsExpressions)

        let initialRevision = container.remoteAvatarCredentialRevision
        container.saveRemoteAvatarAPIKey("  my-bearer-token  ")
        XCTAssertEqual(container.remoteAvatarAPIKey(), "my-bearer-token")
        XCTAssertEqual(container.remoteAvatarCredentialRevision, initialRevision + 1)

        // Saving the same token again is idempotent and should not bump revision
        container.saveRemoteAvatarAPIKey("my-bearer-token")
        XCTAssertEqual(container.remoteAvatarCredentialRevision, initialRevision + 1)

        container.saveRemoteAvatarAPIKey("   ")
        XCTAssertEqual(container.remoteAvatarAPIKey(), "")
        XCTAssertEqual(container.remoteAvatarCredentialRevision, initialRevision + 2)
    }

    func testClipProtocolPacketsAndAudioFormatSniffing() throws {
        let wavHeader = Data([0x52, 0x49, 0x46, 0x46, 0x24, 0x00, 0x00, 0x00, 0x57, 0x41, 0x56, 0x45])
        XCTAssertEqual(RemoteAvatarProtocol.audioFormatExtension(for: wavHeader), "wav")
        XCTAssertEqual(RemoteAvatarProtocol.audioFormatExtension(for: Data([0x66, 0x4C, 0x61, 0x43])), "flac")
        XCTAssertEqual(RemoteAvatarProtocol.audioFormatExtension(for: Data([0x4F, 0x67, 0x67, 0x53])), "ogg")
        XCTAssertEqual(RemoteAvatarProtocol.audioFormatExtension(for: Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70])), "m4a")
        XCTAssertEqual(RemoteAvatarProtocol.audioFormatExtension(for: Data([0x49, 0x44, 0x33])), "mp3")

        let sampleAudio = Data([1, 2, 3, 4, 5, 6])
        let id1 = RemoteAvatarProtocol.clipIdentifier(for: sampleAudio)
        let id2 = RemoteAvatarProtocol.clipIdentifier(for: sampleAudio)
        XCTAssertEqual(id1, id2)
        XCTAssertTrue(id1.hasPrefix("clip_6_"))

        let audioPkt = RemoteAvatarProtocol.encodeClipAudioPacket(
            clipID: id1,
            format: "mp3",
            audioData: sampleAudio
        )
        XCTAssertEqual(audioPkt.prefix(4), Data("MLCA".utf8))
        let headerLen = Int((UInt16(audioPkt[4]) << 8) | UInt16(audioPkt[5]))
        XCTAssertEqual(audioPkt.subdata(in: (6 + headerLen)..<audioPkt.count), sampleAudio)

        // Legacy raw JPEG returns nil from decodeClipFramePacket
        XCTAssertNil(RemoteAvatarProtocol.decodeClipFramePacket(Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])))

        // MLCF frame packet round-trip
        let frameHeader = #"{"clip_id":"clip_a","idx":7,"fps":12.5}"#.data(using: .utf8)!
        let fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xD9])
        var mlcfPacket = Data("MLCF".utf8)
        let len = UInt16(frameHeader.count)
        mlcfPacket.append(UInt8(len >> 8))
        mlcfPacket.append(UInt8(len & 0xFF))
        mlcfPacket.append(frameHeader)
        mlcfPacket.append(fakeJPEG)

        let decoded = try XCTUnwrap(RemoteAvatarProtocol.decodeClipFramePacket(mlcfPacket))
        XCTAssertEqual(decoded.header.clipID, "clip_a")
        XCTAssertEqual(decoded.header.idx, 7)
        XCTAssertEqual(decoded.header.fps, 12.5, accuracy: 0.001)
        XCTAssertEqual(decoded.jpegData, fakeJPEG)
    }

    private func makeSolidCGImage(red: UInt8) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var pixel: [UInt8] = [red, 100, 120, 255]
        let ctx = try XCTUnwrap(
            CGContext(
                data: &pixel,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        return try XCTUnwrap(ctx.makeImage())
    }

    func testClipFrameStoreSynchronizesCompletionAndLookup() async throws {
        let store = RemoteClipFrameStore()
        XCTAssertTrue(store.registerIfNeeded(clipID: "clip_1"))
        XCTAssertFalse(store.registerIfNeeded(clipID: "clip_1"))

        let img0 = try makeSolidCGImage(red: 10)
        let img2 = try makeSolidCGImage(red: 200)
        store.storeFrame(clipID: "clip_1", index: 0, fps: 10.0, image: img0)
        store.storeFrame(clipID: "clip_1", index: 2, fps: 10.0, image: img2)

        let waitTask = Task {
            await store.waitUntilReady(clipID: "clip_1", timeoutSeconds: 2.0)
        }
        try? await Task.sleep(for: .milliseconds(25))
        store.markComplete(clipID: "clip_1", totalFrames: 2, fps: 10.0, cancelled: false)
        let isReady = await waitTask.value
        XCTAssertTrue(isReady)

        // At 0.05s (idx 0) -> img0; at 0.15s (idx 1 missing) -> fallback img0; at 0.25s (idx 2) -> img2
        XCTAssertEqual(store.frameSelection(for: "clip_1", elapsedSeconds: 0.05)?.index, 0)
        XCTAssertEqual(store.frameSelection(for: "clip_1", elapsedSeconds: 0.15)?.index, 0)
        XCTAssertEqual(store.frameSelection(for: "clip_1", elapsedSeconds: 0.25)?.index, 2)

        store.clearAll()
        XCTAssertNil(store.frame(for: "clip_1", elapsedSeconds: 0.0))

        // Waiting on an already-cancelled Task returns false promptly without waiting full timeout.
        XCTAssertTrue(store.registerIfNeeded(clipID: "clip_cancelled"))
        let cancelledTask = Task {
            await store.waitUntilReady(clipID: "clip_cancelled", timeoutSeconds: 5.0)
        }
        cancelledTask.cancel()
        let cancelledResult = await cancelledTask.value
        XCTAssertFalse(cancelledResult)
    }

    func testClipFrameStoreStreamsPlaybackOncePrebufferReached() async throws {
        let store = RemoteClipFrameStore()
        XCTAssertTrue(store.registerIfNeeded(clipID: "clip_long"))

        let waitTask = Task {
            await store.waitUntilReady(clipID: "clip_long", timeoutSeconds: 5.0)
        }
        try? await Task.sleep(for: .milliseconds(20))

        // At 10 fps, 0.8s prebuffer requires ceil(10 * 0.8) = 8 frames including index 0 (without clip_end).
        for idx in 0..<8 {
            store.storeFrame(
                clipID: "clip_long",
                index: idx,
                fps: 10.0,
                image: try makeSolidCGImage(red: UInt8(idx * 10))
            )
        }

        let readyWithoutEnd = await waitTask.value
        XCTAssertTrue(readyWithoutEnd)

        // Subsequent frames arriving during playback remain selectable in real time.
        for idx in 8..<15 {
            store.storeFrame(
                clipID: "clip_long",
                index: idx,
                fps: 10.0,
                image: try makeSolidCGImage(red: UInt8(idx * 10))
            )
        }
        XCTAssertEqual(store.frameSelection(for: "clip_long", elapsedSeconds: 1.35)?.index, 13)
        // 0.10s lead compensation advances lookup by 1 frame at 10 fps (1.35 + 0.10 = 1.45s -> idx 14).
        XCTAssertEqual(store.frameSelection(for: "clip_long", elapsedSeconds: 1.35, leadSeconds: 0.10)?.index, 14)
    }

    func testSyncConnectionActionPreventsReconnectStormAfterExhaustion() {
        XCTAssertEqual(
            RemoteStreamAvatarClient.resolveSyncAction(
                endpointChanged: true,
                hasActiveTask: true,
                hasScheduledReconnect: true,
                reconnectExhausted: true
            ),
            .connectNewEndpoint
        )

        XCTAssertEqual(
            RemoteStreamAvatarClient.resolveSyncAction(
                endpointChanged: false,
                hasActiveTask: true,
                hasScheduledReconnect: false,
                reconnectExhausted: false
            ),
            .continueActiveConnection
        )

        XCTAssertEqual(
            RemoteStreamAvatarClient.resolveSyncAction(
                endpointChanged: false,
                hasActiveTask: false,
                hasScheduledReconnect: true,
                reconnectExhausted: false
            ),
            .waitForScheduledReconnect
        )

        XCTAssertEqual(
            RemoteStreamAvatarClient.resolveSyncAction(
                endpointChanged: false,
                hasActiveTask: false,
                hasScheduledReconnect: false,
                reconnectExhausted: true
            ),
            .stayDisconnected
        )
    }

    func testShouldDisplayUnframedLiveFrameFiltering() {
        // Without local portrait or idle video, allow server fallback frame in any state.
        XCTAssertTrue(
            RemoteStreamAvatarClient.shouldDisplayUnframedLiveFrame(
                voiceState: .listening,
                hasLocalIdleVisual: false,
                isWithinExpressionPreview: false
            )
        )

        // With local idle visual, suppress idle/listening/thinking fallback snapshots unless previewing expression.
        XCTAssertFalse(
            RemoteStreamAvatarClient.shouldDisplayUnframedLiveFrame(
                voiceState: .idle,
                hasLocalIdleVisual: true,
                isWithinExpressionPreview: false
            )
        )
        XCTAssertFalse(
            RemoteStreamAvatarClient.shouldDisplayUnframedLiveFrame(
                voiceState: .listening,
                hasLocalIdleVisual: true,
                isWithinExpressionPreview: false
            )
        )
        XCTAssertFalse(
            RemoteStreamAvatarClient.shouldDisplayUnframedLiveFrame(
                voiceState: .thinking,
                hasLocalIdleVisual: true,
                isWithinExpressionPreview: false
            )
        )
        XCTAssertTrue(
            RemoteStreamAvatarClient.shouldDisplayUnframedLiveFrame(
                voiceState: .listening,
                hasLocalIdleVisual: true,
                isWithinExpressionPreview: true
            )
        )
        XCTAssertTrue(
            RemoteStreamAvatarClient.shouldDisplayUnframedLiveFrame(
                voiceState: .speaking,
                hasLocalIdleVisual: true,
                isWithinExpressionPreview: false
            )
        )
    }

    func testClipFrameStorePopTailFramesExtractsTrailingClosingFramesAndRemovesBucket() throws {
        let store = RemoteClipFrameStore()
        XCTAssertTrue(store.registerIfNeeded(clipID: "clip_tail"))
        for idx in 0..<6 {
            store.storeFrame(
                clipID: "clip_tail",
                index: idx,
                fps: 10.0,
                image: try makeSolidCGImage(red: UInt8(idx * 20))
            )
        }

        // Last presented frame was idx 2 -> frames 3, 4, 5 remain; maxCount: 2 yields trailing 2 frames.
        let tail = store.popTailFrames(clipID: "clip_tail", after: 2, maxCount: 2)
        XCTAssertEqual(tail.count, 2)
        // Bucket is removed after popTailFrames.
        XCTAssertNil(store.frame(for: "clip_tail", elapsedSeconds: 0.0))
        XCTAssertTrue(store.popTailFrames(clipID: "clip_tail", after: nil).isEmpty)

        // Cancelled clip yields empty tail frames.
        XCTAssertTrue(store.registerIfNeeded(clipID: "clip_cancelled_tail"))
        store.storeFrame(clipID: "clip_cancelled_tail", index: 0, fps: 10.0, image: try makeSolidCGImage(red: 50))
        store.markComplete(clipID: "clip_cancelled_tail", totalFrames: 1, fps: 10.0, cancelled: true)
        XCTAssertTrue(store.popTailFrames(clipID: "clip_cancelled_tail", after: nil).isEmpty)
    }

    func testDecodeOrientedPortraitAppliesEXIFOrientation() throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: 40,
                height: 20,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        let rawImage = try XCTUnwrap(ctx.makeImage())
        let data = NSMutableData()
        let dest = try XCTUnwrap(
            CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        )
        let props: [CFString: Any] = [kCGImagePropertyOrientation: 6]
        CGImageDestinationAddImage(dest, rawImage, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))

        let decoded = try XCTUnwrap(RemoteStreamAvatarClient.decodeOrientedPortraitSync(from: data as Data))
        XCTAssertEqual(decoded.width, 20)
        XCTAssertEqual(decoded.height, 40)
    }

    func testCompactWAVForUploadDownsamples48kStereoTo16kMonoAndPassesThroughMP3() throws {
        // Construct a 1-second 48kHz stereo Int16 PCM WAV (~192KB + 44 bytes header).
        let sourceSampleRate = 48_000
        let channels = 2
        let frameCount = sourceSampleRate
        let pcmByteCount = frameCount * channels * 2
        var wav48k = Data(capacity: 44 + pcmByteCount)
        func appendU16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { wav48k.append(contentsOf: $0) }
        }
        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { wav48k.append(contentsOf: $0) }
        }
        wav48k.append(contentsOf: "RIFF".utf8)
        appendU32(UInt32(36 + pcmByteCount))
        wav48k.append(contentsOf: "WAVE".utf8)
        wav48k.append(contentsOf: "fmt ".utf8)
        appendU32(16)
        appendU16(1)
        appendU16(UInt16(channels))
        appendU32(UInt32(sourceSampleRate))
        appendU32(UInt32(sourceSampleRate * channels * 2))
        appendU16(UInt16(channels * 2))
        appendU16(16)
        wav48k.append(contentsOf: "data".utf8)
        appendU32(UInt32(pcmByteCount))
        for i in 0..<frameCount {
            let sample = Int16((sin(Double(i) * 0.05) * 16_000.0).rounded())
            appendU16(UInt16(bitPattern: sample))
            appendU16(UInt16(bitPattern: sample))
        }

        let compacted = RemoteAvatarAudioEncoder.compactWAVForUploadIfNeeded(wav48k, format: "wav")
        // 1 second of 16kHz mono Int16 PCM = 32,000 bytes + 44 byte header = 32,044 bytes (1/6 of 48kHz stereo).
        XCTAssertEqual(compacted.count, 44 + 16_000 * 2)
        // Re-running on already 16kHz mono WAV returns exact same Data untouched.
        XCTAssertEqual(RemoteAvatarAudioEncoder.compactWAVForUploadIfNeeded(compacted, format: "wav"), compacted)

        // Non-WAV payload passes through untouched.
        let fakeMP3 = Data([0xFF, 0xFB, 0x90, 0x64, 0x01, 0x02])
        XCTAssertEqual(RemoteAvatarAudioEncoder.compactWAVForUploadIfNeeded(fakeMP3, format: "mp3"), fakeMP3)
    }
}
