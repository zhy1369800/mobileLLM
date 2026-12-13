// SPDX-License-Identifier: MIT

import AVFoundation
import XCTest
@testable import MobileLLMUI

@MainActor
private final class MockTTSEngine: TTSEngine {
    let id = "mock-tts"
    let displayName = "Mock TTS"
    private(set) var isSpeaking = false
    var isReady = true
    var preservesExternalAudioSession = false
    var onExternalInterruption: (@MainActor @Sendable () -> Void)?
    var preferredBatchCharacterLimit: Int = 0
    private(set) var spokenSegments: [String] = []
    private(set) var lastVoiceID: String?
    private(set) var stopCount = 0
    private(set) var endSessionCount = 0

    var shouldHang = false
    var consecutiveErrorsRemaining = 0

    private var activeContinuation: CheckedContinuation<Void, Error>?

    func availableVoices() -> [TTSVoiceInfo] {
        [
            TTSVoiceInfo(id: "voice-zh", name: "Tingting", language: "zh-CN", qualityLabel: "Enhanced"),
            TTSVoiceInfo(id: "voice-en", name: "Samantha", language: "en-US"),
        ]
    }

    func speak(text: String, voiceID: String?, rate: Double) async throws {
        if consecutiveErrorsRemaining > 0 {
            consecutiveErrorsRemaining -= 1
            throw NSError(domain: "MockTTSEngine", code: 1, userInfo: [NSLocalizedDescriptionKey: "Synthetic failure"])
        }
        spokenSegments.append(text)
        lastVoiceID = voiceID
        guard shouldHang else { return }

        isSpeaking = true
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.activeContinuation = cont
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.stop()
            }
        }
    }

    func stop() {
        stopCount += 1
        isSpeaking = false
        let cont = activeContinuation
        activeContinuation = nil
        cont?.resume(throwing: CancellationError())
    }

    func endPlaybackSession() {
        endSessionCount += 1
    }
}

@MainActor
private final class MockPrefetchableTTSEngine: PrefetchableTTSEngine {
    let id = "mock-prefetch-cloud"
    let displayName = "Mock Prefetch Cloud"
    private(set) var isSpeaking = false
    var isReady = true
    var preservesExternalAudioSession = false
    var onExternalInterruption: (@MainActor @Sendable () -> Void)?
    var preferredBatchCharacterLimit: Int

    private(set) var synthesizedSegments: [String] = []
    private(set) var playedSegments: [String] = []
    private(set) var cancelledSynthesizeCount = 0

    var failSynthesizeAtCallIndex: Int?
    var hangPlayOnCallIndex: Int?
    var hangSynthesizeOnCallIndex: Int?

    private var playContinuation: CheckedContinuation<Void, Error>?
    private var synthesizeContinuation: CheckedContinuation<Data, Error>?

    init(preferredBatchCharacterLimit: Int = 280) {
        self.preferredBatchCharacterLimit = preferredBatchCharacterLimit
    }

    func availableVoices() -> [TTSVoiceInfo] { [] }

    func synthesize(text: String, voiceID: String?, rate: Double) async throws -> Data {
        synthesizedSegments.append(text)
        let callIndex = synthesizedSegments.count
        if failSynthesizeAtCallIndex == callIndex {
            throw NSError(domain: "MockPrefetch", code: 500, userInfo: [NSLocalizedDescriptionKey: "Synthetic prefetch failure"])
        }
        if hangSynthesizeOnCallIndex == callIndex {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { cont in
                    self.synthesizeContinuation = cont
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.cancelledSynthesizeCount += 1
                    let cont = self?.synthesizeContinuation
                    self?.synthesizeContinuation = nil
                    cont?.resume(throwing: CancellationError())
                }
            }
        }
        return Data(text.utf8)
    }

    func play(synthesizedData data: Data) async throws {
        let text = String(decoding: data, as: UTF8.self)
        let callIndex = playedSegments.count + 1
        playedSegments.append(text)
        guard hangPlayOnCallIndex == callIndex else { return }

        isSpeaking = true
        defer { isSpeaking = false }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                self.playContinuation = cont
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.stop()
            }
        }
    }

    func resumePendingPlay() {
        let cont = playContinuation
        playContinuation = nil
        cont?.resume(returning: ())
    }

    func resumePendingSynthesize(with text: String) {
        let cont = synthesizeContinuation
        synthesizeContinuation = nil
        cont?.resume(returning: Data(text.utf8))
    }

    func speak(text: String, voiceID: String?, rate: Double) async throws {
        let data = try await synthesize(text: text, voiceID: voiceID, rate: rate)
        try await play(synthesizedData: data)
    }

    func stop() {
        isSpeaking = false
        let playCont = playContinuation
        playContinuation = nil
        playCont?.resume(throwing: CancellationError())
    }
}

@MainActor
private final class MockStreamingPrefetchTTSEngine: PrefetchableTTSEngine, StreamingTTSEngine {
    let id = "mock-streaming-mlx"
    let displayName = "Mock Streaming MLX"
    private(set) var isSpeaking = false
    var isReady = true
    var preservesExternalAudioSession = false
    var externalOutputSink: (any VoiceAudioOutputSink)?
    var onExternalInterruption: (@MainActor @Sendable () -> Void)?
    var preferredBatchCharacterLimit: Int
    var supportsIncrementalStreaming: Bool

    private(set) var streamedSegments: [String] = []
    private(set) var synthesizedSegments: [String] = []
    private(set) var playedSegments: [String] = []

    var hangStreaming: Bool
    var streamingError: Error?

    private var streamContinuation: CheckedContinuation<Void, Error>?
    private var pendingPlaybackStarted: (@MainActor @Sendable () -> Void)?

    init(
        preferredBatchCharacterLimit: Int = 75,
        supportsIncrementalStreaming: Bool,
        hangStreaming: Bool = false
    ) {
        self.preferredBatchCharacterLimit = preferredBatchCharacterLimit
        self.supportsIncrementalStreaming = supportsIncrementalStreaming
        self.hangStreaming = hangStreaming
    }

    func availableVoices() -> [TTSVoiceInfo] { [] }

    func synthesize(text: String, voiceID: String?, rate: Double) async throws -> Data {
        synthesizedSegments.append(text)
        return Data(text.utf8)
    }

    func play(synthesizedData data: Data) async throws {
        playedSegments.append(String(decoding: data, as: UTF8.self))
    }

    func speak(text: String, voiceID: String?, rate: Double) async throws {
        if supportsIncrementalStreaming {
            try await speakStreaming(text: text, voiceID: voiceID, rate: rate, onPlaybackStarted: nil)
        } else {
            let data = try await synthesize(text: text, voiceID: voiceID, rate: rate)
            try await play(synthesizedData: data)
        }
    }

    func speakStreaming(
        text: String,
        voiceID: String?,
        rate: Double,
        onPlaybackStarted: (@MainActor @Sendable () -> Void)?
    ) async throws {
        if let streamingError {
            throw streamingError
        }
        streamedSegments.append(text)
        isSpeaking = true
        defer { isSpeaking = false }

        if hangStreaming {
            pendingPlaybackStarted = onPlaybackStarted
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { cont in
                    self.streamContinuation = cont
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.stop()
                }
            }
        } else {
            onPlaybackStarted?()
        }
    }

    func triggerPlaybackStarted() {
        let callback = pendingPlaybackStarted
        pendingPlaybackStarted = nil
        callback?()
    }

    func resumePendingStream() {
        let cont = streamContinuation
        streamContinuation = nil
        cont?.resume(returning: ())
    }

    func stop() {
        isSpeaking = false
        pendingPlaybackStarted = nil
        let cont = streamContinuation
        streamContinuation = nil
        cont?.resume(throwing: CancellationError())
    }
}

@MainActor
final class StreamingSpeechTests: XCTestCase {

    private func makeSettings(autoSpeak: Bool = true) -> AppSettings {
        let suite = "streaming-speech-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = AppSettings(defaults: defaults, keychain: nil)
        settings.autoSpeakResponses = autoSpeak
        return settings
    }

    // MARK: - SentenceSegmenter

    func testSegmenterSplitsChineseAndEnglishIncrementally() {
        var segmenter = SentenceSegmenter()
        XCTAssertEqual(segmenter.append("你好，这是第一句"), [])
        XCTAssertEqual(segmenter.append("。Second sen"), ["你好，这是第一句。"])
        XCTAssertEqual(segmenter.append("tence! Tail"), ["Second sentence!"])
        XCTAssertEqual(segmenter.finish(), ["Tail"])
    }

    func testSegmenterPreservesDecimalsAndNumberedLists() {
        var segmenter = SentenceSegmenter()
        let full = "Pi is 3.14 and version is v1.2. 1. First item. "
        var streamed: [String] = []
        for ch in full {
            streamed.append(contentsOf: segmenter.append(String(ch)))
        }
        streamed.append(contentsOf: segmenter.finish())
        XCTAssertEqual(streamed, ["Pi is 3.14 and version is v1.2.", "1. First item."])
    }

    func testSegmenterWithholdsThinkingAndToolCalls() {
        var segmenter = SentenceSegmenter()
        let raw = "Sure, checking. <tool_call>\n{\"name\": \"search\", \"q\": \"a. b. c\"}\n</tool_call> Here is the result."
        var emitted: [String] = []
        for ch in raw {
            emitted.append(contentsOf: segmenter.append(String(ch)))
        }
        emitted.append(contentsOf: segmenter.finish())

        let joined = emitted.joined(separator: " ")
        XCTAssertTrue(joined.contains("Sure, checking."))
        XCTAssertTrue(joined.contains("Here is the result."))
        XCTAssertFalse(joined.contains("tool_call"))
        XCTAssertFalse(joined.contains("search"))
    }

    func testSegmenterWithholdsInlineThinkingUntilClosed() {
        var segmenter = SentenceSegmenter()
        XCTAssertEqual(segmenter.append("<think>Internal reasoning. Still thinking."), [])
        XCTAssertEqual(segmenter.append("</think>Final answer. "), ["Final answer."])
    }

    func testSegmenterCleansMarkdownAndSkipsCodeFences() {
        var segmenter = SentenceSegmenter()
        let text = "## Title\nLook at ![chart](https://example.com/c.png) and [this doc](https://example.com) and **bold**.\n```swift\nlet x = 1\n```\nDone!"
        let out = segmenter.append(text) + segmenter.finish()
        XCTAssertEqual(out, ["Title", "Look at chart and this doc and bold.", "Done!"])
    }

    func testSegmenterMergesShortExclamationAndColonBreaksWhenEnabled() {
        var segmenter = SentenceSegmenter(
            longClauseThreshold: 20,
            firstClauseThreshold: 12,
            minShortBreakLength: 10
        )
        // Short intro exclamation `嘿！` stays attached to the following greeting.
        XCTAssertEqual(segmenter.append("嘿！你好呀，"), [])
        XCTAssertEqual(segmenter.append("注意：\n第一点在这里。"), ["嘿！你好呀，注意： 第一点在这里。"])
        XCTAssertEqual(segmenter.finish(), [])
    }

    func testSegmenterKeepsMarkdownPrefixedNumberedListsAttached() {
        var segmenter = SentenceSegmenter()
        let text = "**4. 性能调优：**SQL 慢查询？\n### 2. 架构设计：不要乱跟风。"
        let out = segmenter.append(text) + segmenter.finish()
        XCTAssertEqual(out, ["4. 性能调优：SQL 慢查询？", "2. 架构设计：不要乱跟风。"])
    }

    // MARK: - StreamingSpeechCoordinator

    func testCoordinatorIgnoresTokensWhenAutoSpeakDisabled() async {
        let settings = makeSettings(autoSpeak: false)
        let engine = MockTTSEngine()
        let coordinator = StreamingSpeechCoordinator(engine: engine, settings: settings)
        let msgID = UUID()

        coordinator.resetForNewTurn(messageID: msgID)
        coordinator.feed(delta: "Hello world.", messageID: msgID)
        coordinator.finish(fullText: "Hello world.", messageID: msgID)
        await Task.yield()

        XCTAssertEqual(engine.spokenSegments, [])
        XCTAssertFalse(coordinator.isSpeaking)
    }

    func testCoordinatorStreamsAndFlushesTail() async {
        let settings = makeSettings(autoSpeak: true)
        let engine = MockTTSEngine()
        let coordinator = StreamingSpeechCoordinator(engine: engine, settings: settings)
        let msgID = UUID()

        coordinator.resetForNewTurn(messageID: msgID)
        coordinator.feed(delta: "First sentence. Second", messageID: msgID)
        coordinator.finish(fullText: nil, messageID: msgID)

        for _ in 0..<10 where coordinator.isSpeaking {
            await Task.yield()
        }

        XCTAssertEqual(engine.spokenSegments, ["First sentence.", "Second"])
        XCTAssertFalse(coordinator.isSpeaking)
    }

    func testCoordinatorStopSuppressesRestOfTurnUntilReset() async {
        let settings = makeSettings(autoSpeak: true)
        let engine = MockTTSEngine()
        engine.shouldHang = true
        let coordinator = StreamingSpeechCoordinator(engine: engine, settings: settings)
        let turn1 = UUID()

        coordinator.resetForNewTurn(messageID: turn1)
        coordinator.feed(delta: "One. ", messageID: turn1)
        await Task.yield()
        XCTAssertTrue(coordinator.isSpeaking)

        coordinator.stop(suppressCurrentTurn: true)
        XCTAssertFalse(coordinator.isSpeaking)
        XCTAssertTrue(coordinator.isSuppressedForCurrentTurn)

        // Further tokens in the same turn stay silent.
        engine.shouldHang = false
        coordinator.feed(delta: "Two. Three.", messageID: turn1)
        coordinator.finish(fullText: nil, messageID: turn1)
        await Task.yield()
        XCTAssertEqual(engine.spokenSegments, ["One."])

        // A new turn clears suppression and speaks again.
        let turn2 = UUID()
        coordinator.resetForNewTurn(messageID: turn2)
        XCTAssertFalse(coordinator.isSuppressedForCurrentTurn)
        coordinator.feed(delta: "Fresh turn.", messageID: turn2)
        coordinator.finish(fullText: nil, messageID: turn2)
        for _ in 0..<10 where coordinator.isSpeaking {
            await Task.yield()
        }
        XCTAssertEqual(engine.spokenSegments, ["One.", "Fresh turn."])
        XCTAssertGreaterThan(engine.endSessionCount, 0)
    }

    func testOnDemandToggleSpeakMessageWorksWhenAutoSpeakIsOff() async {
        let settings = makeSettings(autoSpeak: false)
        let engine = MockTTSEngine()
        let coordinator = StreamingSpeechCoordinator(engine: engine, settings: settings)
        let msgID = UUID()

        coordinator.toggleSpeakMessage(text: "Manual play.", messageID: msgID)
        for _ in 0..<10 where coordinator.isSpeaking {
            await Task.yield()
        }
        XCTAssertEqual(engine.spokenSegments, ["Manual play."])
    }

    func testCoordinatorAbortsAfterTwoConsecutiveFailures() async {
        let settings = makeSettings(autoSpeak: true)
        let engine = MockTTSEngine()
        engine.consecutiveErrorsRemaining = 3
        let coordinator = StreamingSpeechCoordinator(engine: engine, settings: settings)
        let msgID = UUID()

        coordinator.resetForNewTurn(messageID: msgID)
        coordinator.feed(delta: "One. Two. Three.", messageID: msgID)
        for _ in 0..<20 where coordinator.isSpeaking {
            await Task.yield()
        }

        XCTAssertFalse(coordinator.isSpeaking)
        XCTAssertEqual(engine.spokenSegments, [])
    }

    func testSettingsPersistSpeechPreferences() {
        let suite = "speech-settings-persist-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!

        let first = AppSettings(defaults: defaults, keychain: nil)
        first.autoSpeakResponses = true
        first.ttsSpeechRate = 1.4
        first.ttsVoiceIdentifier = "com.apple.voice.enhanced.zh-CN.Tingting"
        first.ttsEngineKind = .cloudOpenAI
        first.cloudTTSBaseURL = "https://api.siliconflow.cn/v1"
        first.cloudTTSModel = "FunAudioLLM/CosyVoice2-0.5B"
        first.cloudTTSVoice = "FunAudioLLM/CosyVoice2-0.5B:alex"

        let reloaded = AppSettings(defaults: defaults, keychain: nil)
        XCTAssertTrue(reloaded.autoSpeakResponses)
        XCTAssertEqual(reloaded.ttsSpeechRate, 1.4, accuracy: 0.001)
        XCTAssertEqual(reloaded.ttsVoiceIdentifier, "com.apple.voice.enhanced.zh-CN.Tingting")
        XCTAssertEqual(reloaded.ttsEngineKind, .cloudOpenAI)
        XCTAssertEqual(reloaded.cloudTTSBaseURL, "https://api.siliconflow.cn/v1")
        XCTAssertEqual(reloaded.cloudTTSModel, "FunAudioLLM/CosyVoice2-0.5B")
        XCTAssertEqual(reloaded.cloudTTSVoice, "FunAudioLLM/CosyVoice2-0.5B:alex")
    }

    func testExternalInterruptionStopsAndSuppressesTurn() async {
        let settings = makeSettings(autoSpeak: true)
        let engine = MockTTSEngine()
        engine.shouldHang = true
        let coordinator = StreamingSpeechCoordinator(engine: engine, settings: settings)
        let turnID = UUID()

        coordinator.resetForNewTurn(messageID: turnID)
        coordinator.feed(delta: "Speaking before call. ", messageID: turnID)
        await Task.yield()
        XCTAssertTrue(coordinator.isSpeaking)

        // Simulate phone call / headphone unplug interruption callback
        engine.onExternalInterruption?()
        XCTAssertFalse(coordinator.isSpeaking)
        XCTAssertTrue(coordinator.isSuppressedForCurrentTurn)

        engine.shouldHang = false
        coordinator.feed(delta: "Should stay silent. ", messageID: turnID)
        await Task.yield()
        XCTAssertEqual(engine.spokenSegments, ["Speaking before call."])
    }

    func testCloudSpeechEndpointResolution() {
        XCTAssertEqual(
            CloudTTSEngine.speechEndpoint(from: "https://api.openai.com/v1")?.absoluteString,
            "https://api.openai.com/v1/audio/speech"
        )
        XCTAssertEqual(
            CloudTTSEngine.speechEndpoint(from: "https://api.siliconflow.cn")?.absoluteString,
            "https://api.siliconflow.cn/v1/audio/speech"
        )
        XCTAssertEqual(
            CloudTTSEngine.speechEndpoint(from: "https://example.com/custom/v1/audio/speech/")?.absoluteString,
            "https://example.com/custom/v1/audio/speech"
        )
        XCTAssertNil(CloudTTSEngine.speechEndpoint(from: ""))
    }

    func testCloudTTSRoutingAndSeamlessFallbackToAppleOnFailure() async {
        let settings = makeSettings(autoSpeak: true)
        settings.ttsEngineKind = .cloudOpenAI
        settings.cloudTTSVoice = "nova"
        settings.ttsVoiceIdentifier = "voice-zh"

        let appleEngine = MockTTSEngine()
        let cloudEngine = MockTTSEngine()
        cloudEngine.isReady = false

        let coordinator = StreamingSpeechCoordinator(
            engine: appleEngine,
            cloudEngine: cloudEngine,
            settings: settings
        )

        // 1. Not configured yet -> falls back to Apple engine directly.
        coordinator.speakMessage(text: "Unconfigured fallback.", messageID: UUID())
        for _ in 0..<10 where coordinator.isSpeaking {
            await Task.yield()
        }
        XCTAssertEqual(appleEngine.spokenSegments, ["Unconfigured fallback."])
        XCTAssertEqual(cloudEngine.spokenSegments, [])

        // 2. Configured and ready -> routes to Cloud TTS with configured voice.
        cloudEngine.isReady = true
        coordinator.speakMessage(text: "Cloud speaks.", messageID: UUID())
        for _ in 0..<10 where coordinator.isSpeaking {
            await Task.yield()
        }
        XCTAssertEqual(cloudEngine.spokenSegments, ["Cloud speaks."])
        XCTAssertEqual(cloudEngine.lastVoiceID, "nova")

        // 3. Network/HTTP failure mid-batch -> immediately replays failed sentence and remaining queue on Apple engine.
        cloudEngine.consecutiveErrorsRemaining = 1
        coordinator.speakMessage(text: "First failed. Second continues.", messageID: UUID())
        for _ in 0..<20 where coordinator.isSpeaking {
            await Task.yield()
        }
        XCTAssertEqual(appleEngine.spokenSegments, ["Unconfigured fallback.", "First failed.", "Second continues."])
    }

    func testVoiceCallModeOverridesAutoSpeakAndPreservesAudioSession() async {
        let settings = makeSettings(autoSpeak: false)
        let engine = MockTTSEngine()
        let coordinator = StreamingSpeechCoordinator(engine: engine, settings: settings)
        let msgID = UUID()
        var finishedCalled = false

        coordinator.isVoiceCallActive = true
        coordinator.onPlaybackFinished = {
            finishedCalled = true
        }

        coordinator.resetForNewTurn(messageID: msgID)
        coordinator.feed(delta: "Voice call reply.", messageID: msgID)
        coordinator.finish(fullText: nil, messageID: msgID)

        for _ in 0..<10 where coordinator.isSpeaking {
            await Task.yield()
        }

        XCTAssertEqual(engine.spokenSegments, ["Voice call reply."])
        XCTAssertTrue(finishedCalled)
        XCTAssertEqual(engine.endSessionCount, 0)
        XCTAssertTrue(engine.preservesExternalAudioSession)

        coordinator.isVoiceCallActive = false
        XCTAssertFalse(engine.preservesExternalAudioSession)
    }

    func testBatchCoalescingJoinsShortSentencesAndInsertsPunctuationForHeadings() async {
        let settings = makeSettings(autoSpeak: false)
        settings.ttsEngineKind = .cloudOpenAI
        let cloudEngine = MockPrefetchableTTSEngine(preferredBatchCharacterLimit: 280)
        let coordinator = StreamingSpeechCoordinator(
            engine: MockTTSEngine(),
            cloudEngine: cloudEngine,
            settings: settings
        )

        coordinator.speakMessage(text: "## 核心能力\n第一句。\n第二句！", messageID: UUID())
        for _ in 0..<15 where coordinator.isSpeaking {
            await Task.yield()
        }

        XCTAssertEqual(cloudEngine.synthesizedSegments, ["核心能力。第一句。第二句！"])
        XCTAssertEqual(cloudEngine.playedSegments, ["核心能力。第一句。第二句！"])
    }

    func testPrefetchableEngineSynthesizesNextChunkWhileCurrentPlays() async {
        let settings = makeSettings(autoSpeak: false)
        settings.ttsEngineKind = .cloudOpenAI
        let cloudEngine = MockPrefetchableTTSEngine(preferredBatchCharacterLimit: 15)
        cloudEngine.hangPlayOnCallIndex = 1
        let coordinator = StreamingSpeechCoordinator(
            engine: MockTTSEngine(),
            cloudEngine: cloudEngine,
            settings: settings
        )

        coordinator.speakMessage(text: "第一段内容需要足够长一点才行。第二段紧接着自动开始。", messageID: UUID())
        for _ in 0..<10 where cloudEngine.synthesizedSegments.count < 2 {
            await Task.yield()
        }

        XCTAssertEqual(cloudEngine.synthesizedSegments, ["第一段内容需要足够长一点才行。", "第二段紧接着自动开始。"])
        XCTAssertEqual(cloudEngine.playedSegments, ["第一段内容需要足够长一点才行。"])

        cloudEngine.resumePendingPlay()
        for _ in 0..<15 where coordinator.isSpeaking {
            await Task.yield()
        }

        XCTAssertEqual(cloudEngine.playedSegments, ["第一段内容需要足够长一点才行。", "第二段紧接着自动开始。"])
        XCTAssertFalse(coordinator.isSpeaking)
    }

    func testStopCancelsInFlightPrefetchTask() async {
        let settings = makeSettings(autoSpeak: false)
        settings.ttsEngineKind = .cloudOpenAI
        let cloudEngine = MockPrefetchableTTSEngine(preferredBatchCharacterLimit: 15)
        cloudEngine.hangPlayOnCallIndex = 1
        cloudEngine.hangSynthesizeOnCallIndex = 2
        let coordinator = StreamingSpeechCoordinator(
            engine: MockTTSEngine(),
            cloudEngine: cloudEngine,
            settings: settings
        )

        coordinator.speakMessage(text: "第一段内容需要足够长一点才行。第二段合成将被立即取消。", messageID: UUID())
        for _ in 0..<10 where cloudEngine.synthesizedSegments.count < 2 {
            await Task.yield()
        }

        XCTAssertEqual(cloudEngine.playedSegments, ["第一段内容需要足够长一点才行。"])
        coordinator.stop(suppressCurrentTurn: true)
        for _ in 0..<10 {
            await Task.yield()
        }

        XCTAssertEqual(cloudEngine.cancelledSynthesizeCount, 1)
        XCTAssertEqual(cloudEngine.playedSegments, ["第一段内容需要足够长一点才行。"])
        XCTAssertFalse(coordinator.isSpeaking)
    }

    func testPrefetchFailureFallsBackSeamlesslyToAppleEngine() async {
        let settings = makeSettings(autoSpeak: false)
        settings.ttsEngineKind = .cloudOpenAI
        let appleEngine = MockTTSEngine()
        let cloudEngine = MockPrefetchableTTSEngine(preferredBatchCharacterLimit: 15)
        cloudEngine.failSynthesizeAtCallIndex = 2
        let coordinator = StreamingSpeechCoordinator(
            engine: appleEngine,
            cloudEngine: cloudEngine,
            settings: settings
        )

        coordinator.speakMessage(
            text: "第一段云端内容正常播放完毕。第二段云端预取网络突然失败。第三段苹果系统语音无缝继续。",
            messageID: UUID()
        )
        for _ in 0..<25 where coordinator.isSpeaking {
            await Task.yield()
        }

        XCTAssertEqual(cloudEngine.playedSegments, ["第一段云端内容正常播放完毕。"])
        XCTAssertEqual(appleEngine.spokenSegments, ["第二段云端预取网络突然失败。", "第三段苹果系统语音无缝继续。"])
        XCTAssertFalse(coordinator.isSpeaking)
    }

    func testAppleAutoVoicePreservesScriptBoundariesWhileCoalescingSameScript() async {
        let settings = makeSettings(autoSpeak: false)
        settings.ttsVoiceIdentifier = nil

        let appleEngine = MockTTSEngine()
        appleEngine.preferredBatchCharacterLimit = 180
        let coordinator = StreamingSpeechCoordinator(engine: appleEngine, settings: settings)

        // 1. Auto-voice: bilingual text must not coalesce across Chinese/English script boundaries.
        coordinator.speakMessage(
            text: "这句话翻译成英文是：\nThe quick brown fox.\n谢谢！",
            messageID: UUID()
        )
        for _ in 0..<20 where coordinator.isSpeaking {
            await Task.yield()
        }
        XCTAssertEqual(
            appleEngine.spokenSegments,
            ["这句话翻译成英文是：", "The quick brown fox.", "谢谢！"]
        )

        // 2. Auto-voice: monolingual Chinese sentences still coalesce into one utterance.
        let monoEngine = MockTTSEngine()
        monoEngine.preferredBatchCharacterLimit = 180
        let monoCoordinator = StreamingSpeechCoordinator(engine: monoEngine, settings: settings)
        monoCoordinator.speakMessage(text: "## 核心能力\n第一句。\n第二句！", messageID: UUID())
        for _ in 0..<15 where monoCoordinator.isSpeaking {
            await Task.yield()
        }
        XCTAssertEqual(monoEngine.spokenSegments, ["核心能力。第一句。第二句！"])

        // 3. Explicit fixed voice: script splitting is skipped so short turns still batch together.
        settings.ttsVoiceIdentifier = "voice-zh"
        let fixedEngine = MockTTSEngine()
        fixedEngine.preferredBatchCharacterLimit = 180
        let fixedCoordinator = StreamingSpeechCoordinator(engine: fixedEngine, settings: settings)
        fixedCoordinator.speakMessage(
            text: "这句话翻译成英文是：\nThe quick brown fox.\n谢谢！",
            messageID: UUID()
        )
        for _ in 0..<15 where fixedCoordinator.isSpeaking {
            await Task.yield()
        }
        XCTAssertEqual(fixedEngine.spokenSegments, ["这句话翻译成英文是：The quick brown fox.谢谢！"])
    }

    func testVoiceCallBatchLimitFitsLiveActivitySubtitleBudget() async {
        let settings = makeSettings(autoSpeak: false)
        settings.ttsEngineKind = .cloudOpenAI
        let cloudEngine = MockPrefetchableTTSEngine(preferredBatchCharacterLimit: 280)
        let coordinator = StreamingSpeechCoordinator(
            engine: MockTTSEngine(),
            cloudEngine: cloudEngine,
            settings: settings
        )
        coordinator.isVoiceCallActive = true

        let sentence1 = String(repeating: "测", count: 59) + "。"
        let sentence2 = String(repeating: "试", count: 59) + "。"
        let msgID = UUID()

        coordinator.resetForNewTurn(messageID: msgID)
        coordinator.feed(delta: sentence1 + sentence2, messageID: msgID)
        coordinator.finish(fullText: nil, messageID: msgID)

        for _ in 0..<20 where coordinator.isSpeaking {
            await Task.yield()
        }

        XCTAssertEqual(cloudEngine.synthesizedSegments.count, 2)
        XCTAssertTrue(cloudEngine.synthesizedSegments.allSatisfy { $0.count <= 100 })
        XCTAssertFalse(coordinator.isSpeaking)
    }

    func testCurrentSpokenSentenceUpdatesWhenPlaybackStartsNotDuringSynthesize() async {
        let settings = makeSettings(autoSpeak: false)
        settings.ttsEngineKind = .cloudOpenAI
        let cloudEngine = MockPrefetchableTTSEngine(preferredBatchCharacterLimit: 280)
        cloudEngine.hangSynthesizeOnCallIndex = 1
        cloudEngine.hangPlayOnCallIndex = 1
        let coordinator = StreamingSpeechCoordinator(
            engine: MockTTSEngine(),
            cloudEngine: cloudEngine,
            settings: settings
        )

        coordinator.speakMessage(text: "第一句内容。", messageID: UUID())
        for _ in 0..<10 where cloudEngine.synthesizedSegments.count < 1 {
            await Task.yield()
        }

        XCTAssertEqual(cloudEngine.synthesizedSegments, ["第一句内容。"])
        XCTAssertTrue(cloudEngine.playedSegments.isEmpty)
        XCTAssertEqual(coordinator.currentSpokenSentence, "")

        cloudEngine.resumePendingSynthesize(with: "第一句内容。")
        for _ in 0..<10 where cloudEngine.playedSegments.count < 1 {
            await Task.yield()
        }

        XCTAssertEqual(cloudEngine.playedSegments, ["第一句内容。"])
        XCTAssertEqual(coordinator.currentSpokenSentence, "第一句内容。")

        cloudEngine.resumePendingPlay()
        for _ in 0..<10 where coordinator.isSpeaking {
            await Task.yield()
        }

        XCTAssertEqual(coordinator.currentSpokenSentence, "")
        XCTAssertFalse(coordinator.isSpeaking)
    }

    func testSettingsPersistLocalMLXTTSPreferencesAndReset() throws {
        let suite = "local-mlx-speech-persist-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!

        let first = AppSettings(defaults: defaults, keychain: nil)
        XCTAssertEqual(first.localMLXVoiceID, LocalTTSModelCatalog.defaultVoiceID)
        XCTAssertNil(first.localMLXModelVariantID)

        first.ttsEngineKind = .localMLX
        first.localMLXModelVariantID = "cosyvoice3-0.5b-4bit"
        first.localMLXVoiceID = "warm_female"

        let reloaded = AppSettings(defaults: defaults, keychain: nil)
        XCTAssertEqual(reloaded.ttsEngineKind, .localMLX)
        XCTAssertEqual(reloaded.localMLXModelVariantID, "cosyvoice3-0.5b-4bit")
        XCTAssertEqual(reloaded.localMLXVoiceID, "warm_female")

        try reloaded.resetForDataErase()
        XCTAssertEqual(reloaded.ttsEngineKind, .appleSystem)
        XCTAssertNil(reloaded.localMLXModelVariantID)
        XCTAssertEqual(reloaded.localMLXVoiceID, LocalTTSModelCatalog.defaultVoiceID)
    }

    func testLocalMLXTTSRoutingAndFallbackToAppleOnUnreadyOrError() async {
        let settings = makeSettings(autoSpeak: true)
        settings.ttsEngineKind = .localMLX
        settings.localMLXVoiceID = "Serena"
        settings.ttsVoiceIdentifier = "voice-zh"

        let appleEngine = MockTTSEngine()
        let mlxEngine = MockTTSEngine()
        mlxEngine.isReady = false

        let coordinator = StreamingSpeechCoordinator(
            engine: appleEngine,
            localMLXEngine: mlxEngine,
            settings: settings
        )

        // 1. Not ready yet -> falls back to Apple engine.
        coordinator.speakMessage(text: "MLX unready fallback.", messageID: UUID())
        for _ in 0..<10 where coordinator.isSpeaking {
            await Task.yield()
        }
        XCTAssertEqual(appleEngine.spokenSegments, ["MLX unready fallback."])
        XCTAssertEqual(mlxEngine.spokenSegments, [])

        // 2. Ready -> routes to Local MLX engine with localMLXVoiceID.
        mlxEngine.isReady = true
        coordinator.speakMessage(text: "Local MLX speaks.", messageID: UUID())
        for _ in 0..<10 where coordinator.isSpeaking {
            await Task.yield()
        }
        XCTAssertEqual(mlxEngine.spokenSegments, ["Local MLX speaks."])
        XCTAssertEqual(mlxEngine.lastVoiceID, "Serena")

        // 3. Failure mid-turn -> seamlessly falls back to Apple System Voice.
        mlxEngine.consecutiveErrorsRemaining = 1
        coordinator.speakMessage(text: "MLX failed. Apple takes over.", messageID: UUID())
        for _ in 0..<20 where coordinator.isSpeaking {
            await Task.yield()
        }
        XCTAssertEqual(appleEngine.spokenSegments, ["MLX unready fallback.", "MLX failed.", "Apple takes over."])
        XCTAssertFalse(coordinator.isSpeaking)
    }

    func testStreamingPrefetchCapsThresholdToEngineBatchLimit() async {
        let settings = makeSettings(autoSpeak: true)
        settings.ttsEngineKind = .localMLX

        let mlxEngine = MockPrefetchableTTSEngine(preferredBatchCharacterLimit: 40)
        mlxEngine.hangPlayOnCallIndex = 1
        let coordinator = StreamingSpeechCoordinator(
            engine: MockTTSEngine(),
            localMLXEngine: mlxEngine,
            settings: settings
        )

        let msgID = UUID()
        let firstSentence = "这是第一句测试内容。"
        let secondSentence = String(repeating: "测", count: 41) + "。"
        coordinator.resetForNewTurn(messageID: msgID)
        coordinator.feed(delta: firstSentence, messageID: msgID)
        for _ in 0..<10 where mlxEngine.playedSegments.count < 1 {
            await Task.yield()
        }
        XCTAssertEqual(mlxEngine.playedSegments, [firstSentence])

        // Without calling finish(), 42 chars is below streamingPrefetchMinCharacters (80)
        // yet meets the engine's 40-char batch limit, so prefetch must trigger immediately.
        coordinator.feed(delta: secondSentence, messageID: msgID)
        for _ in 0..<10 where mlxEngine.synthesizedSegments.count < 2 {
            await Task.yield()
        }
        XCTAssertEqual(mlxEngine.synthesizedSegments, [firstSentence, secondSentence])

        coordinator.finish(fullText: nil, messageID: msgID)
        mlxEngine.resumePendingPlay()
        for _ in 0..<15 where coordinator.isSpeaking {
            await Task.yield()
        }
        XCTAssertEqual(mlxEngine.playedSegments, [firstSentence, secondSentence])
        XCTAssertFalse(coordinator.isSpeaking)
    }

    func testSpeakMessageWithoutFallbackDoesNotUseAppleOnUnreadyOrError() async {
        let settings = makeSettings(autoSpeak: true)
        settings.ttsEngineKind = .localMLX
        settings.localMLXVoiceID = "Serena"

        let appleEngine = MockTTSEngine()
        let mlxEngine = MockTTSEngine()
        mlxEngine.isReady = false

        let coordinator = StreamingSpeechCoordinator(
            engine: appleEngine,
            localMLXEngine: mlxEngine,
            settings: settings
        )

        // 1. Unready Local MLX with allowFallback: false -> must NOT use Apple, surfaces error.
        coordinator.speakMessage(text: "Preview test.", messageID: UUID(), allowFallback: false)
        for _ in 0..<5 {
            await Task.yield()
        }
        XCTAssertEqual(appleEngine.spokenSegments, [])
        XCTAssertEqual(mlxEngine.spokenSegments, [])
        XCTAssertFalse(coordinator.isSpeaking)
        XCTAssertNotNil(coordinator.lastPlaybackError)

        // 2. Failing Local MLX with allowFallback: false -> must NOT fall back to Apple, records error.
        mlxEngine.isReady = true
        mlxEngine.consecutiveErrorsRemaining = 1
        coordinator.speakMessage(text: "First fails. Second skipped.", messageID: UUID(), allowFallback: false)
        for _ in 0..<20 where coordinator.isSpeaking {
            await Task.yield()
        }
        XCTAssertEqual(appleEngine.spokenSegments, [])
        XCTAssertEqual(mlxEngine.spokenSegments, [])
        XCTAssertFalse(coordinator.isSpeaking)
        XCTAssertNotNil(coordinator.lastPlaybackError)

        // 3. Subsequent successful playback clears lastPlaybackError.
        coordinator.speakMessage(text: "Works now.", messageID: UUID(), allowFallback: false)
        for _ in 0..<15 where coordinator.isSpeaking {
            await Task.yield()
        }
        XCTAssertEqual(mlxEngine.spokenSegments, ["Works now."])
        XCTAssertNil(coordinator.lastPlaybackError)
    }

    func testLocalMLXUsesShortFirstBatchAndEarlyClauseSplitWhileCloudUnchanged() async {
        // 1. Streaming Local MLX flushes first clause early at >= 24 chars, then uses full 75-char batching.
        let settings = makeSettings(autoSpeak: true)
        settings.ttsEngineKind = .localMLX

        let mlxEngine = MockPrefetchableTTSEngine(preferredBatchCharacterLimit: 75)
        mlxEngine.hangPlayOnCallIndex = 1
        let coordinator = StreamingSpeechCoordinator(
            engine: MockTTSEngine(),
            localMLXEngine: mlxEngine,
            settings: settings
        )

        let msgID = UUID()
        let firstClause = "今天天气真的很不错，我们下午一起去公园散步呼吸空气吧，"
        let secondSentence = "随后再去附近的咖啡馆坐一坐聊聊天，晚上顺便看场电影。"
        coordinator.resetForNewTurn(messageID: msgID)
        coordinator.feed(delta: firstClause, messageID: msgID)
        for _ in 0..<10 where mlxEngine.playedSegments.count < 1 {
            await Task.yield()
        }
        XCTAssertEqual(mlxEngine.playedSegments, [firstClause])

        coordinator.feed(delta: secondSentence, messageID: msgID)
        coordinator.finish(fullText: nil, messageID: msgID)
        mlxEngine.resumePendingPlay()
        for _ in 0..<20 where coordinator.isSpeaking {
            await Task.yield()
        }
        XCTAssertEqual(mlxEngine.playedSegments, [firstClause, secondSentence])

        // 2. On-demand Local MLX caps batch #1 at 24 chars, then coalesces batch #2 up to 75 chars.
        let mlxBatchEngine = MockPrefetchableTTSEngine(preferredBatchCharacterLimit: 75)
        let batchCoordinator = StreamingSpeechCoordinator(
            engine: MockTTSEngine(),
            localMLXEngine: mlxBatchEngine,
            settings: settings
        )
        let multiSentence = "这是第一句长度刚好十五个字哦。这是第二句长度刚好十五个字哦。这是第三句长度刚好十五个字哦。"
        batchCoordinator.speakMessage(text: multiSentence, messageID: UUID())
        for _ in 0..<20 where batchCoordinator.isSpeaking {
            await Task.yield()
        }
        XCTAssertEqual(
            mlxBatchEngine.playedSegments,
            ["这是第一句长度刚好十五个字哦。", "这是第二句长度刚好十五个字哦。这是第三句长度刚好十五个字哦。"]
        )

        // 3. Cloud TTS has its own independent 5-stage configurable batch limits.
        settings.ttsEngineKind = .cloudOpenAI
        settings.cloudTTSBatchLimits = "24,28,38,55,75"
        settings.localMLXBatchLimits = "50,50,50,50,50"
        let cloudEngine = MockPrefetchableTTSEngine(preferredBatchCharacterLimit: 280)
        let cloudCoordinator = StreamingSpeechCoordinator(
            engine: MockTTSEngine(),
            cloudEngine: cloudEngine,
            settings: settings
        )
        cloudCoordinator.speakMessage(text: multiSentence, messageID: UUID())
        for _ in 0..<20 where cloudCoordinator.isSpeaking {
            await Task.yield()
        }
        XCTAssertEqual(
            cloudEngine.playedSegments,
            ["这是第一句长度刚好十五个字哦。", "这是第二句长度刚好十五个字哦。", "这是第三句长度刚好十五个字哦。"]
        )
    }

    func testLocalMLXUsesSteppedBatchLimitsAndEagerSecondBatchPrefetch() async {
        let settings = makeSettings(autoSpeak: true)
        settings.ttsEngineKind = .localMLX

        // 1. Stepped batch limits: batch #1 <= 24, batch #2 <= 28, batch #3 <= 38, batch #4 <= 55, batch #5+ <= 75.
        let steppedEngine = MockPrefetchableTTSEngine(preferredBatchCharacterLimit: 75)
        let coordinator = StreamingSpeechCoordinator(
            engine: MockTTSEngine(),
            localMLXEngine: steppedEngine,
            settings: settings
        )
        let s1 = "这是第一句长度刚好十五个字哦。" // 15 chars -> batch #1 <= 24
        let s2 = "第二句长度十三个字。" // 10 chars
        let s3 = "第三句长度十三个字。" // 10 chars -> s2+s3 = 20 <= 28 (batch #2)
        let s4 = "这是第四句长度刚好十五个字哦。" // 15 chars -> 20+15 = 35 > 28, moves to batch #3
        let s5 = "这是第五句长度刚好十五个字哦。" // 15 chars -> 15+15 = 30 <= 38 (batch #3)
        let s6 = "这是第六句长度刚好十五个字哦。" // 15 chars -> 30+15 = 45 > 38, moves to batch #4
        let s7 = "这是第七句长度刚好十五个字哦。" // 15 chars
        let s8 = "这是第八句长度刚好十五个字哦。" // 15 chars -> s6+s7+s8 = 45 <= 55 (batch #4)
        let s9 = "这是第九句长度刚好十五个字哦。" // 15 chars -> 45+15 = 60 > 55, moves to batch #5
        coordinator.speakMessage(text: s1 + s2 + s3 + s4 + s5 + s6 + s7 + s8 + s9, messageID: UUID())
        for _ in 0..<30 where coordinator.isSpeaking {
            await Task.yield()
        }
        XCTAssertEqual(steppedEngine.playedSegments, [s1, s2 + s3, s4 + s5, s6 + s7 + s8, s9])

        // 2. Streaming batch #2 prefetches eagerly while batch #1 plays, even below 40 chars.
        let prefetchEngine = MockPrefetchableTTSEngine(preferredBatchCharacterLimit: 75)
        prefetchEngine.hangPlayOnCallIndex = 1
        let streamCoordinator = StreamingSpeechCoordinator(
            engine: MockTTSEngine(),
            localMLXEngine: prefetchEngine,
            settings: settings
        )
        let msgID = UUID()
        let firstClause = "今天天气真的很不错，我们下午一起去公园散步呼吸空气吧，"
        let shortSecond = "你好。"
        streamCoordinator.resetForNewTurn(messageID: msgID)
        streamCoordinator.feed(delta: firstClause, messageID: msgID)
        for _ in 0..<10 where prefetchEngine.playedSegments.count < 1 {
            await Task.yield()
        }
        streamCoordinator.feed(delta: shortSecond, messageID: msgID)
        for _ in 0..<10 where prefetchEngine.synthesizedTexts.count < 2 {
            await Task.yield()
        }
        XCTAssertEqual(prefetchEngine.synthesizedTexts, [firstClause, shortSecond])
        streamCoordinator.finish(fullText: nil, messageID: msgID)
        prefetchEngine.resumePendingPlay()
        for _ in 0..<20 where streamCoordinator.isSpeaking {
            await Task.yield()
        }
    }

    func testLocalMLXSplitsLongCommaHeavySecondSentenceBelowBatchLimit() async {
        let settings = makeSettings(autoSpeak: true)
        settings.ttsEngineKind = .localMLX
        settings.localMLXFlowSteps = 8

        let reloaded = AppSettings(
            defaults: UserDefaults(suiteName: "speech-flow-steps-\(UUID().uuidString)")!,
            keychain: nil
        )
        XCTAssertEqual(reloaded.localMLXFlowSteps, 6)
        settings.resetToDefaults()
        XCTAssertEqual(settings.localMLXFlowSteps, 6)
        settings.ttsEngineKind = .localMLX

        let mlxEngine = MockPrefetchableTTSEngine(preferredBatchCharacterLimit: 75)
        let coordinator = StreamingSpeechCoordinator(
            engine: MockTTSEngine(),
            localMLXEngine: mlxEngine,
            settings: settings
        )
        let first = "今天天气很好。"
        // 61-char single sentence with internal commas (split <= 28 chars for batch #2).
        let longSecond = "我们上午先去街角那边附近的公园散步晒太阳呼吸新鲜空气，然后沿着湖边的小路慢慢散步聊聊天，最后去图书馆看一会儿自己喜欢的书。"
        coordinator.speakMessage(text: first + longSecond, messageID: UUID())
        for _ in 0..<20 where coordinator.isSpeaking {
            await Task.yield()
        }
        XCTAssertEqual(mlxEngine.playedSegments.count, 3)
        XCTAssertLessThanOrEqual(mlxEngine.playedSegments[1].count, 28)
    }

    func testLocalMLXBatchLimitsParsingAndCustomLimits() async {
        XCTAssertEqual(AppSettings.parsedLocalMLXBatchLimits("24,28,38,55,75"), [24, 28, 38, 55, 75])
        XCTAssertEqual(AppSettings.parsedLocalMLXBatchLimits(" 35, 35，45 , 60, 80 "), [35, 35, 45, 60, 80])
        XCTAssertEqual(AppSettings.parsedLocalMLXBatchLimits("30,40"), [30, 40, 40, 40, 40])
        XCTAssertEqual(AppSettings.parsedLocalMLXBatchLimits("invalid"), [24, 28, 38, 55, 75])
        XCTAssertEqual(AppSettings.parsedLocalMLXBatchLimits("2,500,30,40,50"), [8, 120, 30, 40, 50])

        let settings = makeSettings(autoSpeak: true)
        settings.ttsEngineKind = .localMLX
        settings.localMLXBatchLimits = "35,35,45,60,75"

        let engine = MockPrefetchableTTSEngine(preferredBatchCharacterLimit: 75)
        let coordinator = StreamingSpeechCoordinator(
            engine: MockTTSEngine(),
            localMLXEngine: engine,
            settings: settings
        )
        let s1 = "这是第一句十五字。" // 9 chars
        let s2 = "这是第二句十五个字哦。" // 11 chars -> 9+11 = 20 <= 35 (merged into batch #1)
        let s3 = "这是第三句十五个字哦。" // 11 chars -> 20+11 = 31 <= 35 (merged into batch #1)
        let s4 = "这是第四句十五个字哦。" // 11 chars -> 31+11 = 42 > 35 (moves to batch #2)
        coordinator.speakMessage(text: s1 + s2 + s3 + s4, messageID: UUID())
        for _ in 0..<20 where coordinator.isSpeaking {
            await Task.yield()
        }
        XCTAssertEqual(engine.playedSegments, [s1 + s2 + s3, s4])
    }

    func testLocalMLXIncrementalStreamingPrefetchesNextBatchAndPlaysIt() async {
        let settings = makeSettings(autoSpeak: true)
        settings.ttsEngineKind = .localMLX
        settings.localMLXBatchLimits = "24,28,38,55,75"

        let appleEngine = MockTTSEngine()
        let mlxEngine = MockStreamingPrefetchTTSEngine(
            supportsIncrementalStreaming: true,
            hangStreaming: true
        )
        let coordinator = StreamingSpeechCoordinator(
            engine: appleEngine,
            localMLXEngine: mlxEngine,
            settings: settings
        )

        let s1 = "这是第一句不超过二十四个字。" // 14 chars -> batch #1 (limit 24)
        let s2 = "这是第二句超过上限的测试句子。" // 15 chars -> 14+15=29 > 24, moves to batch #2
        coordinator.speakMessage(text: s1 + s2, messageID: UUID())

        for _ in 0..<20 where mlxEngine.streamedSegments.count < 1 {
            await Task.yield()
        }
        XCTAssertEqual(mlxEngine.streamedSegments, [s1])
        XCTAssertTrue(mlxEngine.synthesizedSegments.isEmpty)
        XCTAssertTrue(mlxEngine.playedSegments.isEmpty)

        // First decoded chunk starts playing -> coordinator prefetches batch #2 immediately.
        mlxEngine.triggerPlaybackStarted()
        for _ in 0..<20 where mlxEngine.synthesizedSegments.count < 1 {
            await Task.yield()
        }
        XCTAssertEqual(mlxEngine.synthesizedSegments, [s2])

        mlxEngine.resumePendingStream()
        for _ in 0..<30 where coordinator.isSpeaking {
            await Task.yield()
        }

        XCTAssertEqual(mlxEngine.streamedSegments, [s1])
        XCTAssertEqual(mlxEngine.playedSegments, [s2])
        XCTAssertTrue(appleEngine.spokenSegments.isEmpty)
    }

    func testLocalMLXNonStreamingModelUsesSynthesizeAndPlay() async {
        let settings = makeSettings(autoSpeak: true)
        settings.ttsEngineKind = .localMLX

        let mlxEngine = MockStreamingPrefetchTTSEngine(supportsIncrementalStreaming: false)
        let coordinator = StreamingSpeechCoordinator(
            engine: MockTTSEngine(),
            localMLXEngine: mlxEngine,
            settings: settings
        )

        let sentence = "测试非流式模型。"
        coordinator.speakMessage(text: sentence, messageID: UUID())
        for _ in 0..<20 where coordinator.isSpeaking {
            await Task.yield()
        }

        XCTAssertTrue(mlxEngine.streamedSegments.isEmpty)
        XCTAssertEqual(mlxEngine.synthesizedSegments, [sentence])
        XCTAssertEqual(mlxEngine.playedSegments, [sentence])
    }

    func testLocalMLXStreamingErrorRespectsAllowFallbackFalse() async {
        let settings = makeSettings(autoSpeak: true)
        settings.ttsEngineKind = .localMLX

        let appleEngine = MockTTSEngine()
        let mlxEngine = MockStreamingPrefetchTTSEngine(supportsIncrementalStreaming: true)
        mlxEngine.streamingError = NSError(
            domain: "MockStreaming",
            code: 503,
            userInfo: [NSLocalizedDescriptionKey: "Streaming synthesis failed"]
        )
        let coordinator = StreamingSpeechCoordinator(
            engine: appleEngine,
            localMLXEngine: mlxEngine,
            settings: settings
        )

        coordinator.speakMessage(
            text: "测试关闭回退时的流式错误处理。",
            messageID: UUID(),
            allowFallback: false
        )
        for _ in 0..<20 where coordinator.isSpeaking {
            await Task.yield()
        }

        XCTAssertTrue(appleEngine.spokenSegments.isEmpty)
        XCTAssertEqual(coordinator.lastPlaybackError, "Streaming synthesis failed")
    }

    func testLocalMLXUsesWholeSentencePathAndPrefetchCallbackWhenClipSyncActive() async {
        final class MockVoiceSink: VoiceAudioOutputSink, @unchecked Sendable {
            let prefersClipSyncedEncodedPlayback: Bool
            init(prefersClipSyncedEncodedPlayback: Bool) {
                self.prefersClipSyncedEncodedPlayback = prefersClipSyncedEncodedPlayback
            }
            func enqueuePCMBuffer(_ buffer: AVAudioPCMBuffer) {}
            func drainEnqueuedPlayback() async throws {}
            func playEncodedAudio(_ data: Data) async throws {}
            func stopPlayback() {}
        }

        let s1 = "第一句本地语音用来验证整句锁相路径。"
        let s2 = "第二句继续触发预合成并上报回调。"

        // 1. When remote clip-sync is active, even streaming-capable Local MLX takes whole-sentence synthesize + play.
        let settingsSync = makeSettings(autoSpeak: true)
        settingsSync.ttsEngineKind = .localMLX
        settingsSync.localMLXBatchLimits = "24,28,38,55,75"
        let syncEngine = MockStreamingPrefetchTTSEngine(supportsIncrementalStreaming: true)
        let syncCoordinator = StreamingSpeechCoordinator(
            engine: MockTTSEngine(),
            localMLXEngine: syncEngine,
            settings: settingsSync
        )
        syncCoordinator.isVoiceCallActive = true
        syncCoordinator.externalOutputSink = MockVoiceSink(prefersClipSyncedEncodedPlayback: true)

        @MainActor
        final class PayloadRecorder {
            var payloads: [Data] = []
        }

        let recorder = PayloadRecorder()
        syncCoordinator.onPrefetchedAudioReady = { data in
            recorder.payloads.append(data)
        }

        syncCoordinator.speakMessage(text: "\(s1)\(s2)", messageID: UUID())
        for _ in 0..<30 where syncCoordinator.isSpeaking {
            await Task.yield()
        }

        XCTAssertTrue(syncEngine.streamedSegments.isEmpty)
        XCTAssertEqual(syncEngine.synthesizedSegments, [s1, s2])
        XCTAssertEqual(syncEngine.playedSegments, [s1, s2])
        XCTAssertEqual(recorder.payloads, [Data(s2.utf8)])

        // 2. Outside remote clip-sync (prefersClipSyncedEncodedPlayback == false), incremental streaming remains intact.
        let settingsNormal = makeSettings(autoSpeak: true)
        settingsNormal.ttsEngineKind = .localMLX
        settingsNormal.localMLXBatchLimits = "24,28,38,55,75"
        let normalEngine = MockStreamingPrefetchTTSEngine(supportsIncrementalStreaming: true)
        let normalCoordinator = StreamingSpeechCoordinator(
            engine: MockTTSEngine(),
            localMLXEngine: normalEngine,
            settings: settingsNormal
        )
        normalCoordinator.isVoiceCallActive = true
        normalCoordinator.externalOutputSink = MockVoiceSink(prefersClipSyncedEncodedPlayback: false)

        normalCoordinator.speakMessage(text: "\(s1)\(s2)", messageID: UUID())
        for _ in 0..<30 where normalCoordinator.isSpeaking {
            await Task.yield()
        }

        XCTAssertEqual(normalEngine.streamedSegments, [s1])
        XCTAssertEqual(normalEngine.playedSegments, [s2])
    }

    func testAppleSystemTTSEncodeWAVSupportsFloat32AndInt16PCM() throws {
        XCTAssertTrue(AppleSystemTTSEngine.encodeWAV(buffers: []).isEmpty)

        // 1. Float32 non-interleaved stereo -> 16-bit interleaved WAV.
        let floatFormat = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 2, interleaved: false)
        )
        let floatBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: floatFormat, frameCapacity: 2))
        floatBuf.frameLength = 2
        let floatChannels = try XCTUnwrap(floatBuf.floatChannelData)
        floatChannels[0][0] = 0.5
        floatChannels[1][0] = -0.5
        floatChannels[0][1] = 1.0
        floatChannels[1][1] = 0.0

        let stereoWAV = AppleSystemTTSEngine.encodeWAV(buffers: [floatBuf])
        XCTAssertEqual(stereoWAV.count, 44 + 8)
        XCTAssertEqual(RemoteAvatarProtocol.audioFormatExtension(for: stereoWAV), "wav")
        XCTAssertEqual(String(decoding: stereoWAV.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: stereoWAV[8..<12], as: UTF8.self), "WAVE")

        func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
            UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
        }
        func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
            UInt32(data[offset])
                | (UInt32(data[offset + 1]) << 8)
                | (UInt32(data[offset + 2]) << 16)
                | (UInt32(data[offset + 3]) << 24)
        }
        func readInt16LE(_ data: Data, at offset: Int) -> Int16 {
            Int16(bitPattern: readUInt16LE(data, at: offset))
        }

        XCTAssertEqual(readUInt16LE(stereoWAV, at: 22), 2)
        XCTAssertEqual(readUInt32LE(stereoWAV, at: 24), 24_000)
        XCTAssertEqual(readUInt16LE(stereoWAV, at: 34), 16)
        XCTAssertEqual(readUInt32LE(stereoWAV, at: 40), 8)
        XCTAssertEqual(readInt16LE(stereoWAV, at: 44), 16_384)
        XCTAssertEqual(readInt16LE(stereoWAV, at: 46), -16_384)
        XCTAssertEqual(readInt16LE(stereoWAV, at: 48), 32_767)
        XCTAssertEqual(readInt16LE(stereoWAV, at: 50), 0)

        // 2. Multiple Int16 interleaved mono buffers -> concatenated WAV.
        let int16Format = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)
        )
        let bufA = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: int16Format, frameCapacity: 2))
        bufA.frameLength = 2
        if let mData = bufA.audioBufferList.pointee.mBuffers.mData {
            let ptr = mData.assumingMemoryBound(to: Int16.self)
            ptr[0] = 100
            ptr[1] = -200
        }
        let bufB = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: int16Format, frameCapacity: 2))
        bufB.frameLength = 2
        if let mData = bufB.audioBufferList.pointee.mBuffers.mData {
            let ptr = mData.assumingMemoryBound(to: Int16.self)
            ptr[0] = 300
            ptr[1] = -400
        }

        let monoWAV = AppleSystemTTSEngine.encodeWAV(buffers: [bufA, bufB])
        XCTAssertEqual(monoWAV.count, 44 + 8)
        XCTAssertEqual(readUInt16LE(monoWAV, at: 22), 1)
        XCTAssertEqual(readUInt32LE(monoWAV, at: 24), 16_000)
        XCTAssertEqual(readInt16LE(monoWAV, at: 44), 100)
        XCTAssertEqual(readInt16LE(monoWAV, at: 46), -200)
        XCTAssertEqual(readInt16LE(monoWAV, at: 48), 300)
        XCTAssertEqual(readInt16LE(monoWAV, at: 50), -400)
    }

    func testAppleSystemTTSEnablesShortBreakMergeAndPrefetchOnlyDuringClipSync() async {
        final class MockAppleVoiceSink: VoiceAudioOutputSink, @unchecked Sendable {
            let prefersClipSyncedEncodedPlayback: Bool
            init(prefersClipSyncedEncodedPlayback: Bool) {
                self.prefersClipSyncedEncodedPlayback = prefersClipSyncedEncodedPlayback
            }
            func enqueuePCMBuffer(_ buffer: AVAudioPCMBuffer) {}
            func drainEnqueuedPlayback() async throws {}
            func playEncodedAudio(_ data: Data) async throws {}
            func stopPlayback() {}
        }

        @MainActor
        final class MockSwitchableAppleEngine: PrefetchableTTSEngine {
            let id = "mock-apple"
            let displayName = "Mock Apple"
            private(set) var isSpeaking = false
            var preservesExternalAudioSession = false
            var externalOutputSink: (any VoiceAudioOutputSink)?
            var onExternalInterruption: (@MainActor @Sendable () -> Void)?
            var preferredBatchCharacterLimit: Int { 180 }
            var supportsPrefetchPlayback: Bool {
                externalOutputSink?.prefersClipSyncedEncodedPlayback == true
            }

            private(set) var spokenSegments: [String] = []
            private(set) var synthesizedSegments: [String] = []
            private(set) var playedSegments: [String] = []

            func availableVoices() -> [TTSVoiceInfo] { [] }

            func speak(text: String, voiceID: String?, rate: Double) async throws {
                spokenSegments.append(text)
            }

            func synthesize(text: String, voiceID: String?, rate: Double) async throws -> Data {
                synthesizedSegments.append(text)
                return Data(text.utf8)
            }

            func play(synthesizedData data: Data) async throws {
                playedSegments.append(String(decoding: data, as: UTF8.self))
            }

            func stop() {}
        }

        @MainActor
        final class PayloadRecorder {
            var payloads: [Data] = []
        }

        // 1. Remote clip-sync active: short `!` and `:\n` merge into batch #1, and batch #2 prefetches eagerly.
        let syncSettings = makeSettings(autoSpeak: true)
        syncSettings.ttsEngineKind = .appleSystem
        let syncApple = MockSwitchableAppleEngine()
        let syncCoordinator = StreamingSpeechCoordinator(
            engine: syncApple,
            settings: syncSettings
        )
        syncCoordinator.isVoiceCallActive = true
        syncCoordinator.externalOutputSink = MockAppleVoiceSink(prefersClipSyncedEncodedPlayback: true)

        let recorder = PayloadRecorder()
        syncCoordinator.onPrefetchedAudioReady = { data in
            recorder.payloads.append(data)
        }

        let s1 = "嘿！真相：\n这一段专门用来验证短感叹号与冒号换行不会提前切分停顿，并且长度刚好足够让下一段进入后台预合成与提前上传队列，避免每段播完都等待很久才继续。"
        let s2 = "第二段内容用来保证两段总字数超过一百字上限，确保调度器在播放第一段时触发预合成。"
        let expectedS1 = "嘿！真相： 这一段专门用来验证短感叹号与冒号换行不会提前切分停顿，并且长度刚好足够让下一段进入后台预合成与提前上传队列，避免每段播完都等待很久才继续。"

        let syncMsgID = UUID()
        syncCoordinator.resetForNewTurn(messageID: syncMsgID)
        syncCoordinator.feed(delta: s1, messageID: syncMsgID)
        syncCoordinator.feed(delta: s2, messageID: syncMsgID)
        syncCoordinator.finish(messageID: syncMsgID)

        for _ in 0..<40 where syncCoordinator.isSpeaking {
            await Task.yield()
        }

        XCTAssertTrue(syncApple.spokenSegments.isEmpty)
        XCTAssertEqual(syncApple.synthesizedSegments, [expectedS1, s2])
        XCTAssertEqual(syncApple.playedSegments, [expectedS1, s2])
        XCTAssertEqual(recorder.payloads, [Data(s2.utf8)])

        // 2. Non-clip-sync voice call: Apple TTS keeps original short-break splitting & native speak() path.
        let normalSettings = makeSettings(autoSpeak: true)
        normalSettings.ttsEngineKind = .appleSystem
        let normalApple = MockSwitchableAppleEngine()
        let normalCoordinator = StreamingSpeechCoordinator(
            engine: normalApple,
            settings: normalSettings
        )
        normalCoordinator.isVoiceCallActive = true
        normalCoordinator.externalOutputSink = MockAppleVoiceSink(prefersClipSyncedEncodedPlayback: false)

        let normalMsgID = UUID()
        normalCoordinator.resetForNewTurn(messageID: normalMsgID)
        normalCoordinator.feed(delta: "嘿！你好。", messageID: normalMsgID)
        normalCoordinator.finish(messageID: normalMsgID)

        for _ in 0..<30 where normalCoordinator.isSpeaking {
            await Task.yield()
        }

        XCTAssertTrue(normalApple.synthesizedSegments.isEmpty)
        XCTAssertTrue(normalApple.playedSegments.isEmpty)
        XCTAssertEqual(normalApple.spokenSegments, ["嘿！", "你好。"])
    }

    func testPrefetchedAppleChunkDrainsSafelyIfClipSyncDropsMidPlayback() async {
        final class DynamicVoiceSink: VoiceAudioOutputSink, @unchecked Sendable {
            private let lock = NSLock()
            private var active: Bool
            init(active: Bool) {
                self.active = active
            }
            var prefersClipSyncedEncodedPlayback: Bool {
                lock.lock()
                let value = active
                lock.unlock()
                return value
            }
            func setActive(_ value: Bool) {
                lock.lock()
                active = value
                lock.unlock()
            }
            func enqueuePCMBuffer(_ buffer: AVAudioPCMBuffer) {}
            func drainEnqueuedPlayback() async throws {}
            func playEncodedAudio(_ data: Data) async throws {}
            func stopPlayback() {}
        }

        @MainActor
        final class DropMidPlaybackAppleEngine: PrefetchableTTSEngine {
            let id = "mock-apple-drop"
            let displayName = "Mock Apple Drop"
            private(set) var isSpeaking = false
            var preservesExternalAudioSession = false
            var externalOutputSink: (any VoiceAudioOutputSink)?
            var onExternalInterruption: (@MainActor @Sendable () -> Void)?
            var preferredBatchCharacterLimit: Int { 180 }
            var supportsPrefetchPlayback: Bool {
                externalOutputSink?.prefersClipSyncedEncodedPlayback == true
            }

            var onFirstPlayStarted: (@MainActor () -> Void)?
            private(set) var spokenSegments: [String] = []
            private(set) var playedSegments: [String] = []

            func availableVoices() -> [TTSVoiceInfo] { [] }

            func speak(text: String, voiceID: String?, rate: Double) async throws {
                spokenSegments.append(text)
            }

            func synthesize(text: String, voiceID: String?, rate: Double) async throws -> Data {
                Data(text.utf8)
            }

            func play(synthesizedData data: Data) async throws {
                playedSegments.append(String(decoding: data, as: UTF8.self))
                if playedSegments.count == 1 {
                    // Let eagerly scheduled batch #2 prefetch settle into prefetchedChunk, then simulate drop.
                    await Task.yield()
                    onFirstPlayStarted?()
                }
            }

            func stop() {}
        }

        let settings = makeSettings(autoSpeak: true)
        settings.ttsEngineKind = .appleSystem
        let dynamicSink = DynamicVoiceSink(active: true)
        let appleEngine = DropMidPlaybackAppleEngine()
        appleEngine.onFirstPlayStarted = {
            dynamicSink.setActive(false)
        }

        let coordinator = StreamingSpeechCoordinator(
            engine: appleEngine,
            settings: settings
        )
        coordinator.isVoiceCallActive = true
        coordinator.externalOutputSink = dynamicSink

        let s1 = "第一段在远端数字人连接正常时开始播放，专门凑足七十多个字来保证加上下一句之后超过语音通话单批一百字的合并上限，从而触发下一段提前预合成进入缓冲。"
        let s2 = "第二段在第一段播到一半突然断线之后，依然必须被安全消费并完整播报出来而不发生空队列越界崩溃。"

        let msgID = UUID()
        coordinator.resetForNewTurn(messageID: msgID)
        coordinator.feed(delta: s1, messageID: msgID)
        coordinator.feed(delta: s2, messageID: msgID)
        coordinator.finish(messageID: msgID)

        for _ in 0..<40 where coordinator.isSpeaking {
            await Task.yield()
        }

        XCTAssertTrue(appleEngine.spokenSegments.isEmpty)
        XCTAssertEqual(appleEngine.playedSegments, [s1, s2])
    }
}
