// SPDX-License-Identifier: MIT

import AVFoundation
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
}
