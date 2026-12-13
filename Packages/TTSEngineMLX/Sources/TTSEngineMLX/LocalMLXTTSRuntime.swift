// SPDX-License-Identifier: MIT

import Foundation
import MLX
import MobileLLMUI
import TTSAudioCommon
@preconcurrency import TTSCosyVoice
@preconcurrency import TTSQwen3

/// Errors surfaced by the local MLX speech runtime.
public enum LocalMLXTTSError: LocalizedError, Sendable {
    case simulatorUnsupported
    case noInstalledModel
    case unsupportedModel(String)
    case missingWeights(String)
    case emptyAudio
    case audioPlaybackFailed

    public var errorDescription: String? {
        switch self {
        case .simulatorUnsupported:
            return "Local MLX voice synthesis requires an Apple Silicon device (not supported in the iOS Simulator)."
        case .noInstalledModel:
            return "No local MLX voice model is downloaded yet."
        case .unsupportedModel(let modelID):
            return "Unsupported local MLX voice model: \(modelID)"
        case .missingWeights(let path):
            return "Local MLX voice weights are incomplete at \(path)."
        case .emptyAudio:
            return "Local MLX voice synthesis produced empty audio."
        case .audioPlaybackFailed:
            return "Failed to decode or play local MLX voice audio."
        }
    }
}

/// Reference clip + transcript passed when speaking with a zero-shot cloned voice.
public struct LocalMLXTTSVoiceCloneReference: Sendable, Equatable {
    public let profileID: String
    public let audioURL: URL
    public let referenceTranscript: String?
    public let camPlusPlusModelURL: URL?

    public init(
        profileID: String,
        audioURL: URL,
        referenceTranscript: String?,
        camPlusPlusModelURL: URL? = nil
    ) {
        self.profileID = profileID
        self.audioURL = audioURL
        self.referenceTranscript = referenceTranscript
        self.camPlusPlusModelURL = camPlusPlusModelURL
    }
}

/// Self-contained inference request passed into `LocalMLXTTSRuntime`.
public struct LocalMLXTTSRequest: Sendable {
    public let text: String
    public let modelID: String
    public let variantID: String
    public let weightsDirectory: URL
    public let voiceID: String?
    public let rate: Double
    public let flowSteps: Int
    public let cloneReference: LocalMLXTTSVoiceCloneReference?

    public init(
        text: String,
        modelID: String,
        variantID: String,
        weightsDirectory: URL,
        voiceID: String?,
        rate: Double,
        flowSteps: Int = 6,
        cloneReference: LocalMLXTTSVoiceCloneReference? = nil
    ) {
        self.text = text
        self.modelID = modelID
        self.variantID = variantID
        self.weightsDirectory = weightsDirectory
        self.voiceID = voiceID
        self.rate = rate
        self.flowSteps = flowSteps
        self.cloneReference = cloneReference
    }
}

/// Pure text/voice mapping helpers shared between runtime and unit tests.
public enum LocalMLXTTSMapping {
    public static func detectLanguage(for text: String, voiceID: String?) -> String {
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF, 0x31F0...0x31FF:
                return "japanese"
            case 0xAC00...0xD7AF, 0x1100...0x11FF:
                return "korean"
            case 0x4E00...0x9FFF, 0x3400...0x4DBF, 0xF900...0xFAFF:
                return "chinese"
            default:
                continue
            }
        }
        if let voiceID = voiceID?.lowercased(), voiceID.contains("zh") {
            return "chinese"
        }
        return "english"
    }

    public static func cosyVoiceInstruction(for voiceID: String?) -> String {
        switch voiceID?.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "warm_female":
            return "Speak in a warm, gentle female voice."
        case "clear_male":
            return "Speak in a clear, calm male voice."
        case "default_en", "default_zh", "", nil:
            return "You are a helpful assistant."
        default:
            return "You are a helpful assistant."
        }
    }

    public static func qwen3Speaker(for voiceID: String?) -> String {
        let trimmed = voiceID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty || ClonedVoiceProfile.isClonedVoiceID(trimmed) {
            return "vivian"
        }
        return trimmed.lowercased()
    }

    /// Splits a request into short chunks so DiT + HiFi-GAN intermediate Metal tensors stay
    /// well within iOS memory budgets even for long unpunctuated replies.
    public static func splitIntoSafeChunks(_ text: String, maxCharacters: Int = 85) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let limit = max(1, maxCharacters)
        guard trimmed.count > limit else { return [trimmed] }

        let sentenceEnds: Set<Character> = ["。", "！", "？", "!", "?"]
        let clauseEnds: Set<Character> = ["，", ",", "；", ";", "：", ":", "\n"]
        var chunks: [String] = []
        var cursor = trimmed.startIndex

        while cursor < trimmed.endIndex {
            let remaining = trimmed.distance(from: cursor, to: trimmed.endIndex)
            if remaining <= limit {
                let tail = String(trimmed[cursor...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty { chunks.append(tail) }
                break
            }

            let hardEnd = trimmed.index(cursor, offsetBy: limit)
            let window = trimmed[cursor..<hardEnd]

            var splitAt: String.Index?
            if let idx = window.lastIndex(where: { sentenceEnds.contains($0) }) {
                let next = trimmed.index(after: idx)
                if next > cursor { splitAt = next }
            }
            if splitAt == nil, let idx = window.lastIndex(where: { clauseEnds.contains($0) }) {
                let next = trimmed.index(after: idx)
                if next > cursor { splitAt = next }
            }
            if splitAt == nil, let idx = window.lastIndex(where: { $0.isWhitespace }) {
                let next = trimmed.index(after: idx)
                if next > cursor { splitAt = next }
            }

            let chosenEnd = splitAt ?? hardEnd
            let piece = String(trimmed[cursor..<chosenEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty {
                chunks.append(piece)
            }
            cursor = chosenEnd
            while cursor < trimmed.endIndex, trimmed[cursor].isWhitespace {
                cursor = trimmed.index(after: cursor)
            }
        }

        return chunks
    }

    /// Replaces dangling trailing clause/list punctuation (`：`, `:`, `；`, `;`, `、`, `——`)
    /// with a comma pause so CosyVoice3 does not mistake it for an empty prompt boundary
    /// and drop the trailing words. Existing trailing commas, periods, and interior colons stay intact.
    public static func normalizedCosyVoiceChunk(_ text: String) -> String {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return text }

        let doubleDashes = ["——", "--"]
        var stripped = false
        for dash in doubleDashes where trimmed.hasSuffix(dash) {
            trimmed.removeLast(dash.count)
            stripped = true
            break
        }

        if !stripped {
            let danglingChars: Set<Character> = ["：", ":", "；", ";", "、", "—"]
            if let last = trimmed.last, danglingChars.contains(last) {
                trimmed.removeLast()
                stripped = true
            }
        }

        guard stripped else { return trimmed }
        let cleanStem = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanStem.isEmpty else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        let useASCII = cleanStem.last?.isASCII ?? false
        return cleanStem + (useASCII ? "," : "，")
    }

    private static let cjkLetterBoundaryRegex = try? NSRegularExpression(pattern: #"(\p{Han})([A-Za-z0-9])"#)
    private static let letterCJKBoundaryRegex = try? NSRegularExpression(pattern: #"([A-Za-z0-9])(\p{Han})"#)
    private static let cjkNumberedListRegex = try? NSRegularExpression(pattern: #"(^|[\s。！？!?；;])(\d{1,3})\.\s*(?=\p{Han})"#)

    /// Normalizes mixed CJK/ASCII text and dangling trailing punctuation for Qwen3-TTS:
    /// replaces dangling trailing colons/semicolons/dashes with terminal periods so Qwen3 emits EOS
    /// reliably, converts CJK numbered list markers (`4. `) into `4、` to prevent false EOS collapses,
    /// expands common superscripts, and separates CJK/ASCII boundaries without altering acronyms or
    /// pure English prose.
    public static func normalizedQwen3Chunk(_ text: String) -> String {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return text }

        let doubleDashes = ["——", "--"]
        var stripped = false
        for dash in doubleDashes where trimmed.hasSuffix(dash) {
            trimmed.removeLast(dash.count)
            stripped = true
            break
        }

        if !stripped {
            let danglingChars: Set<Character> = ["：", ":", "；", ";", "、", "—"]
            if let last = trimmed.last, danglingChars.contains(last) {
                trimmed.removeLast()
                stripped = true
            }
        }

        if stripped {
            let cleanStem = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanStem.isEmpty {
                let useASCII = cleanStem.last?.isASCII ?? false
                trimmed = cleanStem + (useASCII ? "." : "。")
            } else {
                trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        let hasCJK = trimmed.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0xF900...0xFAFF).contains(scalar.value)
        }
        if hasCJK, let listRegex = cjkNumberedListRegex {
            let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            trimmed = listRegex.stringByReplacingMatches(in: trimmed, range: range, withTemplate: "$1$2、")
        }
        let hasASCIILetter = trimmed.contains { $0.isASCII && $0.isLetter }
        let hasSuperscript = trimmed.contains("²") || trimmed.contains("³")
        guard hasCJK && (hasASCIILetter || hasSuperscript) else { return trimmed }

        var result = trimmed
            .replacingOccurrences(of: "²", with: "平方")
            .replacingOccurrences(of: "³", with: "立方")
        if let regex = cjkLetterBoundaryRegex {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "$1 $2")
        }
        if let regex = letterCJKBoundaryRegex {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "$1 $2")
        }

        return result
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func resolvedQwen3ChunkLanguage(
        for chunk: String,
        defaultLanguage: String,
        voiceID: String?
    ) -> String {
        let chunkLang = detectLanguage(for: chunk, voiceID: voiceID)
        if defaultLanguage == "chinese" && chunkLang == "english" {
            return "chinese"
        }
        return chunkLang.isEmpty ? defaultLanguage : chunkLang
    }

    /// Joins multiple synthesized PCM chunks with brief zero-crossing fades and silence gaps
    /// so inner-chunk boundaries avoid audible clicks while single-chunk outputs stay untouched.
    public static func stitchAudioChunks(
        _ chunks: [[Float]],
        sampleRate: Int,
        gapSeconds: Double = 0.08,
        edgeFadeSeconds: Double = 0.015
    ) -> [Float] {
        let nonEmpty = chunks.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return [] }
        if nonEmpty.count == 1 {
            return nonEmpty[0]
        }

        let gapCount = max(0, Int(Double(sampleRate) * gapSeconds))
        let fadeCount = max(0, Int(Double(sampleRate) * edgeFadeSeconds))
        let totalCount = nonEmpty.reduce(0) { $0 + $1.count } + gapCount * (nonEmpty.count - 1)
        var output: [Float] = []
        output.reserveCapacity(totalCount)

        for (index, chunk) in nonEmpty.enumerated() {
            var samples = chunk
            let n = min(fadeCount, samples.count / 2)
            if n > 0 {
                for i in 0..<n {
                    let t = Double(i + 1) / Double(n + 1)
                    samples[i] *= Float(sin(t * (.pi / 2)))
                }
                let tailStart = samples.count - n
                for i in 0..<n {
                    let t = Double(i + 1) / Double(n + 1)
                    samples[tailStart + i] *= Float(cos(t * (.pi / 2)))
                }
            }
            if index > 0 && gapCount > 0 {
                output.append(contentsOf: repeatElement(Float(0), count: gapCount))
            }
            output.append(contentsOf: samples)
        }
        return output
    }
}

/// Single-resident MLX TTS execution actor.
/// Holds at most one loaded TTS model at a time, clears MLX reuse cache after each utterance,
/// and supports explicit unloading for idle / background / erase / deletion events.
public actor LocalMLXTTSRuntime {
    private enum LoadedBackend {
        case cosyVoice(CosyVoiceTTSModel, variantID: String)
        case qwen3(Qwen3TTSModel, variantID: String)

        var variantID: String {
            switch self {
            case .cosyVoice(_, let id), .qwen3(_, let id):
                return id
            }
        }

        func unload() {
            switch self {
            case .cosyVoice(let model, _):
                model.unload()
            case .qwen3(let model, _):
                model.unload()
            }
        }
    }

    private struct CloneProfileCacheKey: Equatable {
        let variantID: String
        let profileID: String
        let audioPath: String
        let fileModificationDate: Date?
        let referenceTranscript: String?
        let camPlusPlusModelPath: String?
    }

    private var loaded: LoadedBackend?
    private var cachedCosyVoiceProfile: (key: CloneProfileCacheKey, profile: CosyVoiceVoiceProfile)?
    private var cachedQwen3ReferenceAudio: (key: CloneProfileCacheKey, samples: [Float], sampleRate: Int)?

    /// Balanced mobile streaming preset: 10 frames (~0.80s) first chunk to mask decode/generation overhead
    /// of chunk #2 without audible underrun, followed by 12-frame (~0.96s) chunks with 10-frame left context.
    public static let defaultQwen3StreamingConfig = StreamingConfig(
        firstChunkFrames: 10,
        chunkFrames: 12,
        decoderLeftContext: 10
    )

    /// Calmer, less theatrical sampling & style defaults for Qwen3-TTS playback while keeping
    /// `topK == 50` to reuse the pre-compiled CodePredictor frame graph from `warmUp()`.
    private static let defaultQwen3Sampling = SamplingConfig(
        temperature: 0.6,
        topK: 50,
        topP: 0.9,
        repetitionPenalty: 1.05
    )
    private static let defaultQwen3Instruct = "Speak calmly and naturally."

    public init() {}

    public func prewarm(modelID: String, variantID: String, weightsDirectory: URL) throws {
        #if targetEnvironment(simulator)
        throw LocalMLXTTSError.simulatorUnsupported
        #else
        try Task.checkCancellation()
        _ = try ensureLoaded(modelID: modelID, variantID: variantID, directory: weightsDirectory)
        Memory.clearCache()
        #endif
    }

    public func synthesize(_ request: LocalMLXTTSRequest) throws -> (samples: [Float], sampleRate: Int) {
        #if targetEnvironment(simulator)
        throw LocalMLXTTSError.simulatorUnsupported
        #else
        try Task.checkCancellation()
        defer { Memory.clearCache() }

        let backend = try ensureLoaded(
            modelID: request.modelID,
            variantID: request.variantID,
            directory: request.weightsDirectory
        )
        try Task.checkCancellation()

        let language = LocalMLXTTSMapping.detectLanguage(for: request.text, voiceID: request.voiceID)
        let chunks = LocalMLXTTSMapping.splitIntoSafeChunks(request.text, maxCharacters: 85)
        guard !chunks.isEmpty else {
            throw LocalMLXTTSError.emptyAudio
        }

        let synthStart = CFAbsoluteTimeGetCurrent()
        var renderedChunks: [[Float]] = []
        renderedChunks.reserveCapacity(chunks.count)
        var sampleRate = 24_000
        var chunkTimings: [CosyVoiceSynthesisTiming] = []
        let backendLabel: String

        switch backend {
        case .cosyVoice(let model, let variantID):
            backendLabel = "CosyVoice3"
            sampleRate = model.config.sampleRate
            let cloneProfile: CosyVoiceVoiceProfile?
            if let cloneRef = request.cloneReference {
                cloneProfile = try ensureCosyVoiceProfile(
                    model: model,
                    variantID: variantID,
                    weightsDirectory: request.weightsDirectory,
                    reference: cloneRef
                )
            } else {
                cloneProfile = nil
            }
            let instruction = LocalMLXTTSMapping.cosyVoiceInstruction(for: request.voiceID)

            for rawChunk in chunks {
                try Task.checkCancellation()
                let chunk = LocalMLXTTSMapping.normalizedCosyVoiceChunk(rawChunk)
                let chunkLang = LocalMLXTTSMapping.detectLanguage(for: chunk, voiceID: request.voiceID)
                let chunkSamples: [Float]
                if let cloneProfile {
                    chunkSamples = model.synthesize(
                        text: chunk,
                        voiceProfile: cloneProfile,
                        language: chunkLang.isEmpty ? language : chunkLang,
                        flowSteps: request.flowSteps,
                        onTiming: { chunkTimings.append($0) }
                    )
                } else {
                    chunkSamples = model.synthesize(
                        text: chunk,
                        language: chunkLang.isEmpty ? language : chunkLang,
                        instruction: instruction,
                        flowSteps: request.flowSteps,
                        onTiming: { chunkTimings.append($0) }
                    )
                }
                if chunks.count > 1 {
                    Memory.clearCache()
                }
                try Task.checkCancellation()
                if !chunkSamples.isEmpty {
                    renderedChunks.append(chunkSamples)
                }
            }
        case .qwen3(let model, let variantID):
            backendLabel = "Qwen3-TTS"
            sampleRate = model.sampleRate
            let cloneAudio = try request.cloneReference.flatMap { cloneRef -> (samples: [Float], sampleRate: Int)? in
                guard model.speakerConfig == nil else { return nil }
                return try ensureQwen3ReferenceAudio(variantID: variantID, reference: cloneRef)
            }
            let speaker: String? = model.speakerConfig != nil ? LocalMLXTTSMapping.qwen3Speaker(for: request.voiceID) : nil

            for chunk in chunks {
                try Task.checkCancellation()
                let normalizedChunk = LocalMLXTTSMapping.normalizedQwen3Chunk(chunk)
                let resolvedLang = LocalMLXTTSMapping.resolvedQwen3ChunkLanguage(
                    for: chunk,
                    defaultLanguage: language,
                    voiceID: request.voiceID
                )
                let chunkSamples: [Float]
                if let cloneAudio {
                    chunkSamples = try model.synthesizeWithVoiceCloneCheckingCancellation(
                        text: normalizedChunk,
                        referenceAudio: cloneAudio.samples,
                        referenceSampleRate: cloneAudio.sampleRate,
                        language: resolvedLang,
                        sampling: Self.defaultQwen3Sampling
                    )
                } else {
                    chunkSamples = try model.synthesizeCheckingCancellation(
                        text: normalizedChunk,
                        language: resolvedLang,
                        speaker: speaker,
                        instruct: Self.defaultQwen3Instruct,
                        sampling: Self.defaultQwen3Sampling
                    )
                }
                if chunks.count > 1 {
                    Memory.clearCache()
                }
                try Task.checkCancellation()
                if !chunkSamples.isEmpty {
                    renderedChunks.append(chunkSamples)
                }
            }
        }

        try Task.checkCancellation()
        let combinedSamples = LocalMLXTTSMapping.stitchAudioChunks(renderedChunks, sampleRate: sampleRate)
        guard !combinedSamples.isEmpty else {
            throw LocalMLXTTSError.emptyAudio
        }
        let rateAdjustedSamples = LocalTTSAudioTimeStretcher.stretch(
            samples: combinedSamples,
            sampleRate: sampleRate,
            rate: request.rate
        )
        let totalMs = (CFAbsoluteTimeGetCurrent() - synthStart) * 1000
        let audioSec = sampleRate > 0 ? Double(rateAdjustedSamples.count) / Double(sampleRate) : 0
        let rtf = audioSec > 0 ? (totalMs / 1000) / audioSec : 0
        if chunkTimings.isEmpty {
            TTSPerfLogger.log(String(
                format: "synth %@ | chars=%d chunks=%d | total=%.0fms | audio=%.2fs (RTF=%.2f)",
                backendLabel, request.text.count, chunks.count, totalMs, audioSec, rtf
            ))
        } else {
            let llmMs = chunkTimings.reduce(0) { $0 + $1.llmMs }
            let tokens = chunkTimings.reduce(0) { $0 + $1.speechTokens }
            let flowMs = chunkTimings.reduce(0) { $0 + $1.flowMs }
            let hifiganMs = chunkTimings.reduce(0) { $0 + $1.hifiganMs }
            TTSPerfLogger.log(String(
                format: "synth %@ (steps=%d) | chars=%d chunks=%d | LLM=%.0fms (%d tok) Flow=%.0fms HiFiGAN=%.0fms | total=%.0fms | audio=%.2fs (RTF=%.2f)",
                backendLabel, request.flowSteps, request.text.count, chunks.count,
                llmMs, tokens, flowMs, hifiganMs, totalMs, audioSec, rtf
            ))
        }
        return (rateAdjustedSamples, sampleRate)
        #endif
    }

    /// Runs synthesis and encodes the resulting mono Float32 waveform to PCM16 WAV off `@MainActor`.
    public func synthesizeWAV(_ request: LocalMLXTTSRequest) throws -> Data {
        let result = try synthesize(request)
        try Task.checkCancellation()
        return LocalTTSWAVEncoder.encodePCM16WAV(
            samples: result.samples,
            sampleRate: result.sampleRate
        )
    }

    /// Streams raw Float32 PCM chunks off `@MainActor` inside the serialized runtime actor.
    /// Incremental decoding is used for Qwen3-TTS; CosyVoice falls back cleanly to whole-utterance synthesis.
    public func synthesizeStream(
        _ request: LocalMLXTTSRequest,
        streamingConfig: StreamingConfig = LocalMLXTTSRuntime.defaultQwen3StreamingConfig,
        onChunk: @Sendable ([Float], Int) -> Void
    ) throws -> (totalSamples: Int, sampleRate: Int) {
        #if targetEnvironment(simulator)
        throw LocalMLXTTSError.simulatorUnsupported
        #else
        try Task.checkCancellation()
        defer { Memory.clearCache() }

        let backend = try ensureLoaded(
            modelID: request.modelID,
            variantID: request.variantID,
            directory: request.weightsDirectory
        )
        try Task.checkCancellation()

        let language = LocalMLXTTSMapping.detectLanguage(for: request.text, voiceID: request.voiceID)
        let chunks = LocalMLXTTSMapping.splitIntoSafeChunks(request.text, maxCharacters: 85)
        guard !chunks.isEmpty else {
            throw LocalMLXTTSError.emptyAudio
        }

        switch backend {
        case .cosyVoice:
            let result = try synthesize(request)
            try Task.checkCancellation()
            guard !result.samples.isEmpty else {
                throw LocalMLXTTSError.emptyAudio
            }
            onChunk(result.samples, result.sampleRate)
            return (result.samples.count, result.sampleRate)

        case .qwen3(let model, let variantID):
            let synthStart = CFAbsoluteTimeGetCurrent()
            let sampleRate = model.sampleRate
            let cloneAudio = try request.cloneReference.flatMap { cloneRef -> (samples: [Float], sampleRate: Int)? in
                guard model.speakerConfig == nil else { return nil }
                return try ensureQwen3ReferenceAudio(variantID: variantID, reference: cloneRef)
            }
            let speaker: String? = model.speakerConfig != nil ? LocalMLXTTSMapping.qwen3Speaker(for: request.voiceID) : nil
            var firstChunkMs: Double?
            var emittedChunks = 0
            var totalSamples = 0

            for (index, chunk) in chunks.enumerated() {
                try Task.checkCancellation()
                if index > 0 && totalSamples > 0 {
                    let silenceCount = Int(Double(sampleRate) * 0.08)
                    if silenceCount > 0 {
                        onChunk([Float](repeating: 0, count: silenceCount), sampleRate)
                        totalSamples += silenceCount
                    }
                }
                let normalizedChunk = LocalMLXTTSMapping.normalizedQwen3Chunk(chunk)
                let resolvedLang = LocalMLXTTSMapping.resolvedQwen3ChunkLanguage(
                    for: chunk,
                    defaultLanguage: language,
                    voiceID: request.voiceID
                )
                let emitChunk: (AudioChunk) -> Void = { audioChunk in
                    guard !audioChunk.samples.isEmpty else { return }
                    if firstChunkMs == nil {
                        firstChunkMs = (CFAbsoluteTimeGetCurrent() - synthStart) * 1000
                    }
                    emittedChunks += 1
                    totalSamples += audioChunk.samples.count
                    onChunk(audioChunk.samples, audioChunk.sampleRate)
                }
                if let cloneAudio {
                    try model.synthesizeStreamingWithVoiceClone(
                        text: normalizedChunk,
                        referenceAudio: cloneAudio.samples,
                        referenceSampleRate: cloneAudio.sampleRate,
                        language: resolvedLang,
                        sampling: Self.defaultQwen3Sampling,
                        streaming: streamingConfig,
                        onChunk: emitChunk
                    )
                } else {
                    try model.synthesizeStreaming(
                        text: normalizedChunk,
                        language: resolvedLang,
                        speaker: speaker,
                        instruct: Self.defaultQwen3Instruct,
                        sampling: Self.defaultQwen3Sampling,
                        streaming: streamingConfig,
                        onChunk: emitChunk
                    )
                }
                if chunks.count > 1 {
                    Memory.clearCache()
                }
                try Task.checkCancellation()
            }

            guard totalSamples > 0 else {
                throw LocalMLXTTSError.emptyAudio
            }

            let totalMs = (CFAbsoluteTimeGetCurrent() - synthStart) * 1000
            let audioSec = sampleRate > 0 ? Double(totalSamples) / Double(sampleRate) : 0
            let rtf = audioSec > 0 ? (totalMs / 1000) / audioSec : 0
            TTSPerfLogger.log(String(
                format: "stream Qwen3-TTS | chars=%d chunks=%d (%d emits) | ttfa=%.0fms | total=%.0fms | audio=%.2fs (RTF=%.2f)",
                request.text.count, chunks.count, emittedChunks,
                firstChunkMs ?? totalMs, totalMs, audioSec, rtf
            ))
            return (totalSamples, sampleRate)
        }
        #endif
    }

    public func unload() {
        cachedCosyVoiceProfile = nil
        cachedQwen3ReferenceAudio = nil
        guard let loaded else { return }
        loaded.unload()
        self.loaded = nil
        Memory.clearCache()
    }

    /// Reclaims MLX scratch buffers immediately without waiting on actor-serialized inference.
    nonisolated public func clearInferenceCache() {
        Memory.clearCache()
    }

    private func ensureQwen3ReferenceAudio(
        variantID: String,
        reference: LocalMLXTTSVoiceCloneReference
    ) throws -> (samples: [Float], sampleRate: Int) {
        let attrs = try? FileManager.default.attributesOfItem(atPath: reference.audioURL.path)
        let modDate = attrs?[.modificationDate] as? Date
        let key = CloneProfileCacheKey(
            variantID: variantID,
            profileID: reference.profileID,
            audioPath: reference.audioURL.path,
            fileModificationDate: modDate,
            referenceTranscript: reference.referenceTranscript,
            camPlusPlusModelPath: nil
        )
        if let cached = cachedQwen3ReferenceAudio, cached.key == key {
            return (cached.samples, cached.sampleRate)
        }
        let decoded = try AudioSampleDecoder.loadMonoFloatSamples(from: reference.audioURL)
        try Task.checkCancellation()
        cachedQwen3ReferenceAudio = (key, decoded.samples, decoded.sampleRate)
        return (decoded.samples, decoded.sampleRate)
    }

    private func ensureCosyVoiceProfile(
        model: CosyVoiceTTSModel,
        variantID: String,
        weightsDirectory: URL,
        reference: LocalMLXTTSVoiceCloneReference
    ) throws -> CosyVoiceVoiceProfile {
        let normalizedTranscript: String? = {
            let trimmed = reference.referenceTranscript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }()
        let modDate = (try? FileManager.default.attributesOfItem(atPath: reference.audioURL.path)[.modificationDate]) as? Date
        let camppPath = reference.camPlusPlusModelURL?.path
        let key = CloneProfileCacheKey(
            variantID: variantID,
            profileID: reference.profileID,
            audioPath: reference.audioURL.path,
            fileModificationDate: modDate,
            referenceTranscript: normalizedTranscript,
            camPlusPlusModelPath: camppPath
        )
        if let cached = cachedCosyVoiceProfile, cached.key == key {
            return cached.profile
        }

        let tokenizerURL = weightsDirectory.appending(component: "speech_tokenizer.safetensors")
        guard FileManager.default.fileExists(atPath: tokenizerURL.path) else {
            throw LocalMLXTTSError.missingWeights(tokenizerURL.path)
        }

        let decoded = try AudioSampleDecoder.loadMonoFloatSamples(from: reference.audioURL)
        try Task.checkCancellation()

        // Extract and release the 14 MB CoreML CAM++ model before loading the 484 MB S3-Tokenizer.
        let speakerEmbedding: [Float]? = {
            #if canImport(CoreML)
            guard let camppURL = reference.camPlusPlusModelURL else { return nil }
            do {
                let camppSpeaker = try CamPlusPlusSpeaker.fromLocal(modelURL: camppURL)
                return try camppSpeaker.embed(audio: decoded.samples, sampleRate: decoded.sampleRate)
            } catch {
                TTSPerfLogger.log("CAM++ speaker extraction skipped: \(error.localizedDescription)")
                return nil
            }
            #else
            return nil
            #endif
        }()

        let profile: CosyVoiceVoiceProfile = try {
            let speechTokenizer = try SpeechTokenizerModel.fromSafetensors(at: tokenizerURL)
            return try model.extractVoiceProfile(
                audio: decoded.samples,
                sampleRate: decoded.sampleRate,
                speechTokenizer: speechTokenizer,
                precomputedSpeakerEmbedding: speakerEmbedding,
                referenceTranscript: normalizedTranscript
            )
        }()
        // Release the 484 MB S3-Tokenizer buffers immediately after extracting compact FSQ + Mel tensors.
        Memory.clearCache()
        TTSPerfLogger.log("CosyVoice3 profile extracted (campp=\(profile.speakerEmbedding != nil ? "yes" : "no"))")
        cachedCosyVoiceProfile = (key, profile)
        return profile
    }

    private func ensureLoaded(
        modelID: String,
        variantID: String,
        directory: URL
    ) throws -> LoadedBackend {
        if let loaded, loaded.variantID == variantID {
            return loaded
        }

        unload()

        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else {
            throw LocalMLXTTSError.missingWeights(directory.path)
        }

        let next: LoadedBackend
        switch modelID {
        case LocalTTSModelCatalog.cosyVoice305B.id:
            let model = try CosyVoiceTTSModel.fromLocal(directory: directory)
            next = .cosyVoice(model, variantID: variantID)
        case LocalTTSModelCatalog.qwen3TTS06B.id, LocalTTSModelCatalog.qwen3TTS06BBase.id:
            let tokenizerDir = directory.appending(component: "speech_tokenizer")
            let resolvedTokenizerDir = fm.fileExists(atPath: tokenizerDir.path) ? tokenizerDir : directory
            let model = try Qwen3TTSModel.fromLocal(
                modelDirectory: directory,
                tokenizerDirectory: resolvedTokenizerDir,
                wiredMemoryPolicy: .none
            )
            next = .qwen3(model, variantID: variantID)
        default:
            throw LocalMLXTTSError.unsupportedModel(modelID)
        }

        loaded = next
        return next
    }
}
