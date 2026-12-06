// SPDX-License-Identifier: MIT

import Foundation
import AVFoundation
import NaturalLanguage

/// Built-in zero-download TTS engine powered by Apple's `AVSpeechSynthesizer`.
/// Holds zero model weights in app RAM so local LLM inference memory budgets remain untouched.
@MainActor
public final class AppleSystemTTSEngine: PrefetchableTTSEngine {
    public let id = "apple-system"
    public let displayName = "Apple System Voice"

    public private(set) var isSpeaking: Bool = false
    public var onExternalInterruption: (@MainActor @Sendable () -> Void)?
    public var preservesExternalAudioSession: Bool = false
    public var externalOutputSink: (any VoiceAudioOutputSink)?
    public var preferredBatchCharacterLimit: Int { 180 }
    public var supportsPrefetchPlayback: Bool {
        externalOutputSink?.prefersClipSyncedEncodedPlayback == true
    }

    private var synthesizer: AVSpeechSynthesizer?
    private let delegateProxy = DelegateProxy()
    private var activeContinuation: CheckedContinuation<Void, Error>?
    private var activeUtteranceToken: UInt64?
    private let writeTokenBox = WriteTokenBox()
    private var nextUtteranceToken: UInt64 = 0
    private var isPlayingEncodedAudio = false
    private var cachedVoices: [TTSVoiceInfo]?
    private var audioSessionActive = false
    nonisolated(unsafe) private var audioObservers: [NSObjectProtocol] = []
    #if os(iOS)
    private static let audioSessionQueue = DispatchQueue(label: "com.mobilellm.tts.audiosession", qos: .userInitiated)
    private let audioSessionTokenBox = AudioSessionTokenBox()
    #endif

    public init() {
        self.delegateProxy.owner = self
    }

    public func prewarm() {
        _ = ensureSynthesizer()
    }

    deinit {
        for observer in audioObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public func availableVoices() -> [TTSVoiceInfo] {
        if let cachedVoices {
            return cachedVoices
        }
        let voices = Self.loadAvailableVoices()
        cachedVoices = voices
        return voices
    }

    /// Loads and sorts system voices off-actor so callers can pre-fetch without blocking the UI thread.
    public nonisolated static func loadAvailableVoices() -> [TTSVoiceInfo] {
        AVSpeechSynthesisVoice.speechVoices()
            .sorted { lhs, rhs in
                if lhs.language != rhs.language {
                    return lhs.language < rhs.language
                }
                if lhs.quality != rhs.quality {
                    return lhs.quality.rawValue > rhs.quality.rawValue
                }
                return lhs.name < rhs.name
            }
            .map { voice in
                let quality: String?
                switch voice.quality {
                case .enhanced:
                    quality = "Enhanced"
                case .premium:
                    quality = "Premium"
                default:
                    quality = nil
                }
                return TTSVoiceInfo(
                    id: voice.identifier,
                    name: voice.name,
                    language: voice.language,
                    qualityLabel: quality
                )
            }
    }

    public func speak(text: String, voiceID: String?, rate: Double) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try Task.checkCancellation()

        if let sink = externalOutputSink, sink.prefersClipSyncedEncodedPlayback {
            let wavData = try await synthesize(text: trimmed, voiceID: voiceID, rate: rate)
            try await play(synthesizedData: wavData)
            return
        }

        if synthesizer?.isSpeaking == true || activeContinuation != nil {
            stop()
        }

        configureAudioSessionIfNeeded()
        let synth = ensureSynthesizer()

        nextUtteranceToken &+= 1
        let token = nextUtteranceToken
        let utterance = TaggedUtterance(string: trimmed, token: token)
        utterance.rate = Self.mapPlaybackRate(rate)
        utterance.voice = resolveVoice(for: trimmed, preferredID: voiceID)

        if let sink = externalOutputSink {
            isSpeaking = true
            defer { isSpeaking = false }
            let tokenBox = writeTokenBox

            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    self.activeUtteranceToken = token
                    self.activeContinuation = continuation
                    tokenBox.set(token)
                    synth.write(utterance) { [weak self] buffer in
                        guard tokenBox.current() == token else { return }
                        guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                        if pcm.frameLength == 0 {
                            tokenBox.clearIfMatches(token)
                            Task { @MainActor [weak self] in
                                self?.handleUtteranceCompleted(token: token, cancelled: false)
                            }
                        } else {
                            sink.enqueuePCMBuffer(pcm)
                        }
                    }
                }
                try Task.checkCancellation()
                try await sink.drainEnqueuedPlayback()
            } onCancel: {
                tokenBox.clearIfMatches(token)
                sink.stopPlayback()
                Task { @MainActor [weak self] in
                    guard let self, self.activeUtteranceToken == token else { return }
                    self.stop()
                }
            }
            return
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.activeUtteranceToken = token
                self.activeContinuation = continuation
                self.isSpeaking = true
                synth.speak(utterance)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.activeUtteranceToken == token else { return }
                self.stop()
            }
        }
    }

    public func synthesize(text: String, voiceID: String?, rate: Double) async throws -> Data {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Data() }
        try Task.checkCancellation()

        if synthesizer?.isSpeaking == true || activeContinuation != nil {
            cancelActiveSynthesis()
        }

        configureAudioSessionIfNeeded()
        let synth = ensureSynthesizer()

        nextUtteranceToken &+= 1
        let token = nextUtteranceToken
        let utterance = TaggedUtterance(string: trimmed, token: token)
        utterance.rate = Self.mapPlaybackRate(rate)
        utterance.voice = resolveVoice(for: trimmed, preferredID: voiceID)

        let tokenBox = writeTokenBox
        let accumulator = PCMWAVAccumulator()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.activeUtteranceToken = token
                self.activeContinuation = continuation
                tokenBox.set(token)
                synth.write(utterance) { [weak self] buffer in
                    guard tokenBox.current() == token else { return }
                    guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                    if pcm.frameLength == 0 {
                        tokenBox.clearIfMatches(token)
                        Task { @MainActor [weak self] in
                            self?.handleUtteranceCompleted(token: token, cancelled: false)
                        }
                    } else {
                        accumulator.append(pcm)
                    }
                }
            }
        } onCancel: {
            tokenBox.clearIfMatches(token)
            accumulator.reset()
            Task { @MainActor [weak self] in
                guard let self, self.activeUtteranceToken == token else { return }
                self.cancelActiveSynthesis()
            }
        }

        try Task.checkCancellation()
        return accumulator.makeWAVData()
    }

    public func play(synthesizedData data: Data) async throws {
        guard !data.isEmpty, let sink = externalOutputSink else { return }
        try Task.checkCancellation()
        isPlayingEncodedAudio = true
        isSpeaking = true
        defer {
            isPlayingEncodedAudio = false
            isSpeaking = false
        }
        try await withTaskCancellationHandler {
            try await sink.playEncodedAudio(data)
        } onCancel: {
            sink.stopPlayback()
        }
    }

    private func cancelActiveSynthesis() {
        writeTokenBox.clear()
        let continuation = activeContinuation
        activeContinuation = nil
        activeUtteranceToken = nil
        synthesizer?.stopSpeaking(at: .immediate)
        continuation?.resume(throwing: CancellationError())
    }

    public func stop() {
        isPlayingEncodedAudio = false
        isSpeaking = false
        writeTokenBox.clear()
        let continuation = activeContinuation
        activeContinuation = nil
        activeUtteranceToken = nil

        externalOutputSink?.stopPlayback()
        if let synthesizer {
            synthesizer.stopSpeaking(at: .immediate)
        }
        continuation?.resume(throwing: CancellationError())
    }

    public func endPlaybackSession() {
        #if os(iOS)
        guard audioSessionActive else { return }
        audioSessionActive = false
        let expectedToken = audioSessionTokenBox.current()
        let tokenBox = audioSessionTokenBox
        Self.audioSessionQueue.async {
            guard tokenBox.current() == expectedToken else { return }
            let session = AVAudioSession.sharedInstance()
            guard session.category == .playback, session.mode == .spokenAudio else { return }
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
    }

    fileprivate func handleUtteranceCompleted(token: UInt64, cancelled: Bool) {
        guard activeUtteranceToken == token else { return }
        if !isPlayingEncodedAudio {
            isSpeaking = false
        }
        activeUtteranceToken = nil
        let continuation = activeContinuation
        activeContinuation = nil
        if cancelled {
            continuation?.resume(throwing: CancellationError())
        } else {
            continuation?.resume(returning: ())
        }
    }

    // MARK: - Helpers

    private func ensureSynthesizer() -> AVSpeechSynthesizer {
        if let synthesizer {
            return synthesizer
        }
        let synth = AVSpeechSynthesizer()
        synth.delegate = delegateProxy
        self.synthesizer = synth
        return synth
    }

    private func resolveVoice(for text: String, preferredID: String?) -> AVSpeechSynthesisVoice? {
        if let preferredID, !preferredID.isEmpty,
           let explicit = AVSpeechSynthesisVoice(identifier: preferredID) {
            return explicit
        }

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        if let dominant = recognizer.dominantLanguage {
            let bcp47 = Self.bcp47Code(for: dominant)
            if let voice = bestVoice(forLanguagePrefix: bcp47) {
                return voice
            }
        }
        return AVSpeechSynthesisVoice(language: nil)
    }

    private func bestVoice(forLanguagePrefix prefix: String) -> AVSpeechSynthesisVoice? {
        let normalizedPrefix = prefix.lowercased()
        let cached = availableVoices()
        if let bestCached = cached.first(where: { $0.language.lowercased().hasPrefix(normalizedPrefix) }),
           let voice = AVSpeechSynthesisVoice(identifier: bestCached.id) {
            return voice
        }
        return AVSpeechSynthesisVoice(language: prefix)
    }

    private static func bcp47Code(for language: NLLanguage) -> String {
        switch language {
        case .simplifiedChinese: return "zh-CN"
        case .traditionalChinese: return "zh-TW"
        case .english: return "en"
        case .japanese: return "ja"
        case .korean: return "ko"
        case .french: return "fr"
        case .german: return "de"
        case .spanish: return "es"
        default: return language.rawValue
        }
    }

    /// Maps user-facing multiplier (0.5x ... 2.0x, default 1.0x) to AVSpeechUtterance's range.
    nonisolated static func mapPlaybackRate(_ multiplier: Double) -> Float {
        let clamped = min(max(multiplier, 0.5), 2.0)
        let minRate = AVSpeechUtteranceMinimumSpeechRate
        let defaultRate = AVSpeechUtteranceDefaultSpeechRate
        let maxRate = AVSpeechUtteranceMaximumSpeechRate

        if clamped <= 1.0 {
            let t = Float((clamped - 0.5) / 0.5)
            return minRate + t * (defaultRate - minRate)
        } else {
            let t = Float((clamped - 1.0) / 1.0)
            let comfortableMax = defaultRate + (maxRate - defaultRate) * 0.72
            return defaultRate + t * (comfortableMax - defaultRate)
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
            // Best effort; AVSpeechSynthesizer still attempts output even if session activation fails.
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

    private final class TaggedUtterance: AVSpeechUtterance {
        let token: UInt64

        init(string: String, token: UInt64) {
            self.token = token
            super.init(string: string)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) is not supported")
        }
    }

    private final class DelegateProxy: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
        weak var owner: AppleSystemTTSEngine?

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
            guard let token = (utterance as? TaggedUtterance)?.token else { return }
            Task { @MainActor [weak owner] in
                owner?.handleUtteranceCompleted(token: token, cancelled: false)
            }
        }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
            guard let token = (utterance as? TaggedUtterance)?.token else { return }
            Task { @MainActor [weak owner] in
                owner?.handleUtteranceCompleted(token: token, cancelled: true)
            }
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

    /// Encodes one or more `AVAudioPCMBuffer` chunks into a single standard 16-bit PCM RIFF/WAVE payload.
    nonisolated static func encodeWAV(buffers: [AVAudioPCMBuffer]) -> Data {
        var pcmData = Data()
        var sampleRate: UInt32 = 0
        var channelCount: UInt16 = 0
        for buffer in buffers {
            appendPCMBuffer(
                buffer,
                into: &pcmData,
                sampleRate: &sampleRate,
                channelCount: &channelCount
            )
        }
        return finalizeWAVData(pcmData: pcmData, sampleRate: sampleRate, channelCount: channelCount)
    }

    private nonisolated static func appendPCMBuffer(
        _ buffer: AVAudioPCMBuffer,
        into pcmData: inout Data,
        sampleRate: inout UInt32,
        channelCount: inout UInt16
    ) {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return }
        let format = buffer.format
        let sr = UInt32(max(1, Int(format.sampleRate.rounded())))
        let ch = UInt16(max(1, min(Int(format.channelCount), Int(UInt16.max))))
        if channelCount == 0 {
            sampleRate = sr
            channelCount = ch
        } else if sampleRate != sr || channelCount != ch {
            return
        }

        let chCount = Int(ch)
        let isInterleaved = format.isInterleaved

        switch format.commonFormat {
        case .pcmFormatInt16:
            if !isInterleaved, let channels = buffer.int16ChannelData {
                pcmData.reserveCapacity(pcmData.count + frameLength * chCount * 2)
                for frame in 0..<frameLength {
                    for channel in 0..<chCount {
                        appendLE(channels[channel][frame], to: &pcmData)
                    }
                }
            } else if isInterleaved {
                let audioBuffer = buffer.audioBufferList.pointee.mBuffers
                guard let mData = audioBuffer.mData else { return }
                let count = min(frameLength * chCount, Int(audioBuffer.mDataByteSize) / MemoryLayout<Int16>.size)
                guard count > 0 else { return }
                pcmData.reserveCapacity(pcmData.count + count * 2)
                let ptr = mData.assumingMemoryBound(to: Int16.self)
                for idx in 0..<count {
                    appendLE(ptr[idx], to: &pcmData)
                }
            }
        case .pcmFormatFloat32:
            if !isInterleaved, let channels = buffer.floatChannelData {
                pcmData.reserveCapacity(pcmData.count + frameLength * chCount * 2)
                for frame in 0..<frameLength {
                    for channel in 0..<chCount {
                        appendLE(floatSampleToInt16(channels[channel][frame]), to: &pcmData)
                    }
                }
            } else if isInterleaved {
                let audioBuffer = buffer.audioBufferList.pointee.mBuffers
                guard let mData = audioBuffer.mData else { return }
                let count = min(frameLength * chCount, Int(audioBuffer.mDataByteSize) / MemoryLayout<Float>.size)
                guard count > 0 else { return }
                pcmData.reserveCapacity(pcmData.count + count * 2)
                let ptr = mData.assumingMemoryBound(to: Float.self)
                for idx in 0..<count {
                    appendLE(floatSampleToInt16(ptr[idx]), to: &pcmData)
                }
            }
        case .pcmFormatInt32:
            if !isInterleaved, let channels = buffer.int32ChannelData {
                pcmData.reserveCapacity(pcmData.count + frameLength * chCount * 2)
                for frame in 0..<frameLength {
                    for channel in 0..<chCount {
                        appendLE(Int16(clamping: channels[channel][frame] >> 16), to: &pcmData)
                    }
                }
            } else if isInterleaved {
                let audioBuffer = buffer.audioBufferList.pointee.mBuffers
                guard let mData = audioBuffer.mData else { return }
                let count = min(frameLength * chCount, Int(audioBuffer.mDataByteSize) / MemoryLayout<Int32>.size)
                guard count > 0 else { return }
                pcmData.reserveCapacity(pcmData.count + count * 2)
                let ptr = mData.assumingMemoryBound(to: Int32.self)
                for idx in 0..<count {
                    appendLE(Int16(clamping: ptr[idx] >> 16), to: &pcmData)
                }
            }
        default:
            break
        }
    }

    private nonisolated static func finalizeWAVData(
        pcmData: Data,
        sampleRate: UInt32,
        channelCount: UInt16
    ) -> Data {
        guard !pcmData.isEmpty, sampleRate > 0, channelCount > 0 else { return Data() }
        let byteRate = sampleRate &* UInt32(channelCount) &* 2
        let blockAlign = channelCount &* 2
        let subchunk2Size = UInt32(clamping: pcmData.count)
        let chunkSize = UInt32(36) &+ subchunk2Size

        var wav = Data(capacity: 44 + pcmData.count)
        wav.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLE(chunkSize, to: &wav)
        wav.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        wav.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLE(UInt32(16), to: &wav)
        appendLE(UInt16(1), to: &wav) // PCM
        appendLE(channelCount, to: &wav)
        appendLE(sampleRate, to: &wav)
        appendLE(byteRate, to: &wav)
        appendLE(blockAlign, to: &wav)
        appendLE(UInt16(16), to: &wav)
        wav.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLE(subchunk2Size, to: &wav)
        wav.append(pcmData)
        return wav
    }

    private nonisolated static func floatSampleToInt16(_ sample: Float) -> Int16 {
        let clamped = sample.isFinite ? min(max(sample, -1.0), 1.0) : 0.0
        return Int16((clamped * 32_767.0).rounded())
    }

    private nonisolated static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    private final class PCMWAVAccumulator: @unchecked Sendable {
        private let lock = NSLock()
        private var pcmData = Data()
        private var sampleRate: UInt32 = 0
        private var channelCount: UInt16 = 0

        func append(_ buffer: AVAudioPCMBuffer) {
            lock.lock()
            AppleSystemTTSEngine.appendPCMBuffer(
                buffer,
                into: &pcmData,
                sampleRate: &sampleRate,
                channelCount: &channelCount
            )
            lock.unlock()
        }

        func makeWAVData() -> Data {
            lock.lock()
            let data = pcmData
            let sr = sampleRate
            let ch = channelCount
            lock.unlock()
            return AppleSystemTTSEngine.finalizeWAVData(pcmData: data, sampleRate: sr, channelCount: ch)
        }

        func reset() {
            lock.lock()
            pcmData.removeAll(keepingCapacity: false)
            sampleRate = 0
            channelCount = 0
            lock.unlock()
        }
    }

    private final class WriteTokenBox: @unchecked Sendable {
        private let lock = NSLock()
        private var token: UInt64 = 0

        func set(_ value: UInt64) {
            lock.lock()
            token = value
            lock.unlock()
        }

        func current() -> UInt64 {
            lock.lock()
            let value = token
            lock.unlock()
            return value
        }

        func clear() {
            lock.lock()
            token = 0
            lock.unlock()
        }

        func clearIfMatches(_ expected: UInt64) {
            lock.lock()
            if token == expected {
                token = 0
            }
            lock.unlock()
        }
    }
}
