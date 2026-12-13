// SPDX-License-Identifier: MIT

import AVFoundation
import Foundation
import MobileLLMUI
#if os(iOS)
import UIKit
#endif

/// Local on-device MLX neural TTS engine conforming to `PrefetchableTTSEngine` and `StreamingTTSEngine`.
/// Routes CosyVoice3 0.5B (recommended) and Qwen3-TTS 0.6B CustomVoice weights on Apple Silicon,
/// supports incremental PCM streaming for Qwen3-TTS, full-duplex `VoiceAudioOutputSink` handoff,
/// and releases weights when idle or backgrounded.
@MainActor
public final class MLXTTSEngine: PrefetchableTTSEngine, StreamingTTSEngine {
    public typealias ModelResolution = (model: LocalTTSModel, variant: LocalTTSModelVariant, directory: URL)

    public let id = "local-mlx"
    public let displayName = "Local MLX Voice"
    public private(set) var isSpeaking: Bool = false
    public var onExternalInterruption: (@MainActor @Sendable () -> Void)?
    public var preservesExternalAudioSession: Bool = false
    public var externalOutputSink: (any VoiceAudioOutputSink)?
    public var preferredBatchCharacterLimit: Int { 75 }

    private let modelResolver: @MainActor () -> ModelResolution?
    private let voiceCloneResolver: @MainActor (String) -> LocalMLXTTSVoiceCloneReference?
    private let camPlusPlusModelResolver: @MainActor () -> URL?
    private let clonedVoicesProvider: @MainActor () -> [TTSVoiceInfo]
    private let flowStepsProvider: @MainActor () -> Int
    private let onBeforeSynthesis: (@MainActor @Sendable () async -> Void)?
    private let runtime: LocalMLXTTSRuntime
    private let idleUnloadDelay: Duration
    private let playerDelegate = PlayerDelegateProxy()

    private var player: AVAudioPlayer?
    private let streamingPlayer = LocalStreamingPCMPlayer()
    private var activeStreamingTask: Task<(totalSamples: Int, sampleRate: Int), Error>?
    private var activeContinuation: CheckedContinuation<Void, Error>?
    private var activePlaybackToken: UInt64?
    private var nextPlaybackToken: UInt64 = 0
    private var lastStreamingRTF: Double = 0
    private var lastStreamingEndedAt: CFAbsoluteTime = 0

    private var prewarmTask: Task<Void, Never>?
    private var idleUnloadTask: Task<Void, Never>?
    private var audioSessionActive = false
    nonisolated(unsafe) private var audioObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var memoryWarningObserver: NSObjectProtocol?

    #if os(iOS)
    private static let audioSessionQueue = DispatchQueue(label: "com.mobilellm.tts.localmlx.audiosession", qos: .userInitiated)
    private let audioSessionTokenBox = AudioSessionTokenBox()
    #endif

    public var isReady: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        return modelResolver() != nil
        #endif
    }

    public var supportsIncrementalStreaming: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        guard let modelID = modelResolver()?.model.id else { return false }
        return LocalTTSModelCatalog.isQwen3ModelID(modelID)
        #endif
    }

    public convenience init(
        voiceModels: LocalTTSModelManager,
        settings: AppSettings,
        voiceClones: VoiceCloneStore? = nil,
        runtime: LocalMLXTTSRuntime = LocalMLXTTSRuntime(),
        idleUnloadDelay: Duration = .seconds(90),
        onBeforeSynthesis: (@MainActor @Sendable () async -> Void)? = nil
    ) {
        self.init(
            runtime: runtime,
            idleUnloadDelay: idleUnloadDelay,
            modelResolver: {
                if let selectedID = settings.localMLXModelVariantID,
                   let found = LocalTTSModelCatalog.variant(id: selectedID),
                   voiceModels.isInstalled(found.variant) {
                    return (found.model, found.variant, voiceModels.localDirectory(for: found.variant))
                }
                for model in voiceModels.catalog {
                    if let installedVariant = model.variants.first(where: { voiceModels.isInstalled($0) }) {
                        return (model, installedVariant, voiceModels.localDirectory(for: installedVariant))
                    }
                }
                return nil
            },
            voiceCloneResolver: { voiceID in
                guard ClonedVoiceProfile.isClonedVoiceID(voiceID),
                      let profile = voiceClones?.profile(id: voiceID),
                      let url = voiceClones?.audioURL(for: profile) else {
                    return nil
                }
                return LocalMLXTTSVoiceCloneReference(
                    profileID: profile.id,
                    audioURL: url,
                    referenceTranscript: profile.referenceTranscript
                )
            },
            camPlusPlusModelResolver: {
                voiceModels.resolvedCamPlusPlusModelURLTriggeringDownloadIfNeeded()
            },
            clonedVoicesProvider: {
                (voiceClones?.profiles ?? []).map {
                    TTSVoiceInfo(id: $0.id, name: $0.name, language: "clone", qualityLabel: "Voice Clone")
                }
            },
            flowStepsProvider: { settings.localMLXFlowSteps },
            onBeforeSynthesis: onBeforeSynthesis
        )
    }

    public init(
        runtime: LocalMLXTTSRuntime = LocalMLXTTSRuntime(),
        idleUnloadDelay: Duration = .seconds(90),
        modelResolver: @escaping @MainActor () -> ModelResolution?,
        voiceCloneResolver: @escaping @MainActor (String) -> LocalMLXTTSVoiceCloneReference? = { _ in nil },
        camPlusPlusModelResolver: @escaping @MainActor () -> URL? = { nil },
        clonedVoicesProvider: @escaping @MainActor () -> [TTSVoiceInfo] = { [] },
        flowStepsProvider: @escaping @MainActor () -> Int = { 6 },
        onBeforeSynthesis: (@MainActor @Sendable () async -> Void)? = nil
    ) {
        self.runtime = runtime
        self.idleUnloadDelay = idleUnloadDelay
        self.modelResolver = modelResolver
        self.voiceCloneResolver = voiceCloneResolver
        self.camPlusPlusModelResolver = camPlusPlusModelResolver
        self.clonedVoicesProvider = clonedVoicesProvider
        self.flowStepsProvider = flowStepsProvider
        self.onBeforeSynthesis = onBeforeSynthesis
        self.playerDelegate.owner = self
        #if os(iOS)
        self.memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isSpeaking {
                    if let modelID = self.modelResolver()?.model.id,
                       LocalTTSModelCatalog.isQwen3ModelID(modelID) {
                        self.runtime.clearInferenceCache()
                    }
                    return
                }
                self.unloadWeights()
            }
        }
        #endif
    }

    deinit {
        for observer in audioObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    /// Returns a 2.8s pre-buffer target when recent consecutive synthesis exceeded real-time
    /// capacity (`effectiveRTF > 0.95`), resetting automatically after a 20s cooldown.
    internal static func adaptivePrebufferSeconds(
        lastRTF: Double,
        secondsSinceLastEnd: Double,
        rate: Double
    ) -> Double {
        guard lastRTF.isFinite, lastRTF > 0, secondsSinceLastEnd <= 20 else {
            return 0
        }
        let playbackScale = max(Double(LocalStreamingPCMPlayer.clampedRate(rate)), 1.0)
        let effectiveRTF = lastRTF * playbackScale
        return effectiveRTF > 0.95 ? 2.8 : 0
    }

    public func availableVoices() -> [TTSVoiceInfo] {
        let model = modelResolver()?.model ?? LocalTTSModelCatalog.defaultModel
        let presets = model.presetVoices.map {
            TTSVoiceInfo(id: $0.id, name: $0.name, language: $0.language, qualityLabel: "Local MLX")
        }
        return clonedVoicesProvider() + presets
    }

    public func speak(text: String, voiceID: String?, rate: Double) async throws {
        if supportsIncrementalStreaming {
            try await speakStreaming(text: text, voiceID: voiceID, rate: rate, onPlaybackStarted: nil)
            return
        }
        let data = try await synthesize(text: text, voiceID: voiceID, rate: rate)
        guard !data.isEmpty else { return }
        try await play(synthesizedData: data)
    }

    public func speakStreaming(
        text: String,
        voiceID: String?,
        rate: Double,
        onPlaybackStarted: (@MainActor @Sendable () -> Void)?
    ) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try Task.checkCancellation()

        idleUnloadTask?.cancel()
        idleUnloadTask = nil

        guard let resolved = modelResolver() else {
            throw LocalMLXTTSError.noInstalledModel
        }

        await onBeforeSynthesis?()
        try Task.checkCancellation()

        if isSpeaking || activeContinuation != nil || activeStreamingTask != nil {
            stop()
        }

        nextPlaybackToken &+= 1
        let token = nextPlaybackToken
        activePlaybackToken = token
        isSpeaking = true
        let sink = externalOutputSink
        let player = streamingPlayer
        defer {
            if activePlaybackToken == token {
                if sink == nil {
                    player.stop(stopEngine: false)
                }
                isSpeaking = false
                activePlaybackToken = nil
                activeStreamingTask = nil
            }
            scheduleIdleUnload()
        }

        let request = makeSynthesisRequest(
            trimmedText: trimmed,
            resolved: resolved,
            voiceID: voiceID,
            rate: rate
        )

        let streamGen: UInt64
        if sink == nil {
            configureAudioSessionIfNeeded()
            let elapsedSinceLast = lastStreamingEndedAt > 0
                ? max(0, CFAbsoluteTimeGetCurrent() - lastStreamingEndedAt)
                : .infinity
            let prebufferSeconds = Self.adaptivePrebufferSeconds(
                lastRTF: lastStreamingRTF,
                secondsSinceLastEnd: elapsedSinceLast,
                rate: rate
            )
            do {
                streamGen = try player.prepare(
                    sampleRate: 24_000,
                    rate: rate,
                    prebufferSeconds: prebufferSeconds
                )
            } catch let error as CancellationError {
                throw error
            } catch {
                throw LocalMLXTTSError.audioPlaybackFailed
            }
        } else {
            streamGen = 0
        }

        let runtime = self.runtime
        let firstChunkGate = FirstChunkGate()
        let synthStart = CFAbsoluteTimeGetCurrent()
        let synthTask = Task<(totalSamples: Int, sampleRate: Int), Error> {
            try await runtime.synthesizeStream(request) { samples, sampleRate in
                guard !samples.isEmpty else { return }
                let enqueued: Bool
                if let sink {
                    let adjusted = LocalTTSAudioTimeStretcher.stretch(
                        samples: samples,
                        sampleRate: sampleRate,
                        rate: rate
                    )
                    if let buffer = LocalStreamingPCMPlayer.makeMonoFloatBuffer(
                        samples: adjusted,
                        sampleRate: sampleRate
                    ) {
                        sink.enqueuePCMBuffer(buffer)
                        enqueued = true
                    } else {
                        enqueued = false
                    }
                } else {
                    enqueued = player.enqueue(samples: samples, sampleRate: sampleRate, generation: streamGen)
                }
                if enqueued, let onPlaybackStarted, firstChunkGate.claimFirst() {
                    Task { @MainActor [weak self] in
                        guard let self, self.activePlaybackToken == token else { return }
                        onPlaybackStarted()
                    }
                }
            }
        }
        activeStreamingTask = synthTask

        try await withTaskCancellationHandler {
            let result = try await synthTask.value
            try Task.checkCancellation()
            guard activePlaybackToken == token else {
                throw CancellationError()
            }
            guard result.totalSamples > 0 else {
                throw LocalMLXTTSError.emptyAudio
            }
            let synthElapsed = CFAbsoluteTimeGetCurrent() - synthStart
            if result.sampleRate > 0 {
                let audioSec = Double(result.totalSamples) / Double(result.sampleRate)
                if audioSec >= 0.5 {
                    lastStreamingRTF = synthElapsed / audioSec
                    lastStreamingEndedAt = CFAbsoluteTimeGetCurrent()
                }
            }
            if let sink {
                try await sink.drainEnqueuedPlayback()
            } else {
                try await player.drain(generation: streamGen)
                lastStreamingEndedAt = CFAbsoluteTimeGetCurrent()
            }
        } onCancel: {
            synthTask.cancel()
            sink?.stopPlayback()
            if sink == nil {
                player.stop(stopEngine: true)
            }
            Task { @MainActor [weak self] in
                guard let self, self.activePlaybackToken == token else { return }
                self.stop()
            }
        }
    }

    public func synthesize(text: String, voiceID: String?, rate: Double) async throws -> Data {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Data() }
        try Task.checkCancellation()

        idleUnloadTask?.cancel()
        idleUnloadTask = nil

        guard let resolved = modelResolver() else {
            throw LocalMLXTTSError.noInstalledModel
        }

        await onBeforeSynthesis?()
        try Task.checkCancellation()

        let request = makeSynthesisRequest(
            trimmedText: trimmed,
            resolved: resolved,
            voiceID: voiceID,
            rate: rate
        )
        let wavData = try await runtime.synthesizeWAV(request)
        try Task.checkCancellation()
        guard !wavData.isEmpty else {
            throw LocalMLXTTSError.emptyAudio
        }

        scheduleIdleUnload()
        return wavData
    }

    public func play(synthesizedData data: Data) async throws {
        guard !data.isEmpty else { return }
        try Task.checkCancellation()

        idleUnloadTask?.cancel()
        idleUnloadTask = nil

        if isSpeaking || activeContinuation != nil || activeStreamingTask != nil {
            stop()
        }

        nextPlaybackToken &+= 1
        let token = nextPlaybackToken
        activePlaybackToken = token

        if let sink = externalOutputSink {
            isSpeaking = true
            defer {
                isSpeaking = false
                if activePlaybackToken == token {
                    activePlaybackToken = nil
                }
                scheduleIdleUnload()
            }
            try await withTaskCancellationHandler {
                try await sink.playEncodedAudio(data)
            } onCancel: {
                sink.stopPlayback()
            }
            return
        }

        try await playAudioData(data, token: token)
        scheduleIdleUnload()
    }

    public func stop() {
        isSpeaking = false
        activePlaybackToken = nil
        let streamingTask = activeStreamingTask
        activeStreamingTask = nil
        streamingTask?.cancel()
        externalOutputSink?.stopPlayback()
        streamingPlayer.stop(stopEngine: true)
        player?.stop()
        player = nil
        let continuation = activeContinuation
        activeContinuation = nil
        continuation?.resume(throwing: CancellationError())
    }

    public func endPlaybackSession() {
        streamingPlayer.stop(stopEngine: true)
        player?.stop()
        player = nil
        #if os(iOS)
        if audioSessionActive {
            audioSessionActive = false
            let expectedToken = audioSessionTokenBox.current()
            let tokenBox = audioSessionTokenBox
            Self.audioSessionQueue.async {
                guard tokenBox.current() == expectedToken else { return }
                let session = AVAudioSession.sharedInstance()
                guard session.category == .playback, session.mode == .spokenAudio else { return }
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
        #endif
        scheduleIdleUnload()
    }

    public func prewarm() {
        #if !targetEnvironment(simulator)
        guard let resolved = modelResolver() else { return }
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        prewarmTask?.cancel()
        let runtime = self.runtime
        let onBeforeSynthesis = self.onBeforeSynthesis
        let modelID = resolved.model.id
        let variantID = resolved.variant.id
        let directory = resolved.directory
        prewarmTask = Task {
            await onBeforeSynthesis?()
            guard !Task.isCancelled else { return }
            try? await runtime.prewarm(modelID: modelID, variantID: variantID, weightsDirectory: directory)
        }
        #endif
    }

    public func unloadWeights() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        prewarmTask?.cancel()
        prewarmTask = nil
        let runtime = self.runtime
        Task {
            await runtime.unload()
        }
    }

    // MARK: - Idle lifecycle & Playback

    private func makeSynthesisRequest(
        trimmedText: String,
        resolved: ModelResolution,
        voiceID: String?,
        rate: Double
    ) -> LocalMLXTTSRequest {
        var cloneReference = voiceID.flatMap { voiceCloneResolver($0) }
        if let cloneRef = cloneReference,
           resolved.model.id == LocalTTSModelCatalog.cosyVoice305B.id,
           cloneRef.camPlusPlusModelURL == nil {
            let camppURL = camPlusPlusModelResolver()
            cloneReference = LocalMLXTTSVoiceCloneReference(
                profileID: cloneRef.profileID,
                audioURL: cloneRef.audioURL,
                referenceTranscript: cloneRef.referenceTranscript,
                camPlusPlusModelURL: camppURL
            )
        }
        return LocalMLXTTSRequest(
            text: trimmedText,
            modelID: resolved.model.id,
            variantID: resolved.variant.id,
            weightsDirectory: resolved.directory,
            voiceID: voiceID,
            rate: rate,
            flowSteps: flowStepsProvider(),
            cloneReference: cloneReference
        )
    }

    private func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        let delay = idleUnloadDelay
        idleUnloadTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !self.isSpeaking else { return }
            await self.runtime.unload()
        }
    }

    private func playAudioData(_ data: Data, token: UInt64) async throws {
        configureAudioSessionIfNeeded()

        let audioPlayer: AVAudioPlayer
        do {
            audioPlayer = try AVAudioPlayer(data: data)
        } catch {
            activePlaybackToken = nil
            throw LocalMLXTTSError.audioPlaybackFailed
        }

        audioPlayer.delegate = playerDelegate
        guard audioPlayer.prepareToPlay() else {
            activePlaybackToken = nil
            throw LocalMLXTTSError.audioPlaybackFailed
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard self.activePlaybackToken == token else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.player = audioPlayer
                self.activeContinuation = continuation
                self.isSpeaking = true
                if !audioPlayer.play() {
                    self.finishPlayback(token: token, error: LocalMLXTTSError.audioPlaybackFailed)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.activePlaybackToken == token else { return }
                self.stop()
            }
        }
    }

    fileprivate func finishPlayback(
        token: UInt64? = nil,
        playerID: ObjectIdentifier? = nil,
        error: Error?
    ) {
        if let token, activePlaybackToken != token {
            return
        }
        if let playerID {
            guard let currentPlayer = player, ObjectIdentifier(currentPlayer) == playerID else {
                return
            }
        }
        guard activePlaybackToken != nil || activeContinuation != nil else { return }
        isSpeaking = false
        activePlaybackToken = nil
        player = nil
        let continuation = activeContinuation
        activeContinuation = nil
        if let error {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume(returning: ())
        }
    }

    private func configureAudioSessionIfNeeded() {
        #if os(iOS)
        ensureAudioInterruptionObservers()
        audioSessionTokenBox.advance()
        guard !preservesExternalAudioSession else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            if session.category != .playback || session.mode != .spokenAudio {
                try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            }
            if !audioSessionActive {
                try session.setActive(true)
                audioSessionActive = true
            }
        } catch {
            // Best effort; AVAudioPlayer still attempts playback.
        }
        #endif
    }

    #if os(iOS)
    private func ensureAudioInterruptionObservers() {
        guard audioObservers.isEmpty else { return }
        let center = NotificationCenter.default

        let interruptionObserver = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard let typeRaw, AVAudioSession.InterruptionType(rawValue: typeRaw) == .began else { return }
            Task { @MainActor [weak self] in
                guard let self, self.isSpeaking else { return }
                self.audioSessionActive = false
                if let handler = self.onExternalInterruption {
                    handler()
                } else {
                    self.stop()
                }
            }
        }

        let routeObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            guard let reasonRaw, AVAudioSession.RouteChangeReason(rawValue: reasonRaw) == .oldDeviceUnavailable else {
                return
            }
            Task { @MainActor [weak self] in
                guard let self, self.isSpeaking else { return }
                if let handler = self.onExternalInterruption {
                    handler()
                } else {
                    self.stop()
                }
            }
        }

        audioObservers = [interruptionObserver, routeObserver]
    }
    #endif

    // MARK: - Helpers

    private final class PlayerDelegateProxy: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
        weak var owner: MLXTTSEngine?

        func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
            let playerID = ObjectIdentifier(player)
            Task { @MainActor [weak owner] in
                owner?.finishPlayback(
                    playerID: playerID,
                    error: flag ? nil : LocalMLXTTSError.audioPlaybackFailed
                )
            }
        }

        func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
            let playerID = ObjectIdentifier(player)
            Task { @MainActor [weak owner] in
                owner?.finishPlayback(
                    playerID: playerID,
                    error: error ?? LocalMLXTTSError.audioPlaybackFailed
                )
            }
        }
    }

    private final class FirstChunkGate: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false

        func claimFirst() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }

    #if os(iOS)
    private final class AudioSessionTokenBox: @unchecked Sendable {
        private let lock = NSLock()
        private var token: UInt64 = 0

        func advance() {
            lock.lock()
            token &+= 1
            lock.unlock()
        }

        func current() -> UInt64 {
            lock.lock()
            let value = token
            lock.unlock()
            return value
        }
    }
    #endif
}
