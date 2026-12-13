// SPDX-License-Identifier: MIT

import XCTest
import MobileLLMUI
@testable import TTSCosyVoice
@testable import TTSEngineMLX

@MainActor
final class LocalMLXTTSMappingTests: XCTestCase {
    func testDetectLanguageCoversCJKAndEnglishFallback() {
        XCTAssertEqual(LocalMLXTTSMapping.detectLanguage(for: "你好，欢迎使用本地语音。", voiceID: "default_en"), "chinese")
        XCTAssertEqual(LocalMLXTTSMapping.detectLanguage(for: "Hello world, testing 123.", voiceID: "default_en"), "english")
        XCTAssertEqual(LocalMLXTTSMapping.detectLanguage(for: "OK 123", voiceID: "default_zh"), "chinese")
        XCTAssertEqual(LocalMLXTTSMapping.detectLanguage(for: "こんにちは世界", voiceID: nil), "japanese")
        XCTAssertEqual(LocalMLXTTSMapping.detectLanguage(for: "안녕하세요", voiceID: nil), "korean")
        XCTAssertEqual(LocalMLXTTSMapping.detectLanguage(for: "这个 MLX 模型很快", voiceID: nil), "chinese")
    }

    func testCosyVoiceInstructionMapping() {
        XCTAssertEqual(LocalMLXTTSMapping.cosyVoiceInstruction(for: "default_zh"), "You are a helpful assistant.")
        XCTAssertEqual(LocalMLXTTSMapping.cosyVoiceInstruction(for: "warm_female"), "Speak in a warm, gentle female voice.")
        XCTAssertEqual(LocalMLXTTSMapping.cosyVoiceInstruction(for: "clear_male"), "Speak in a clear, calm male voice.")
        XCTAssertEqual(LocalMLXTTSMapping.cosyVoiceInstruction(for: nil), "You are a helpful assistant.")
    }

    func testQwen3SpeakerNormalization() {
        XCTAssertEqual(LocalMLXTTSMapping.qwen3Speaker(for: "Vivian"), "vivian")
        XCTAssertEqual(LocalMLXTTSMapping.qwen3Speaker(for: "  Uncle_Fu "), "uncle_fu")
        XCTAssertEqual(LocalMLXTTSMapping.qwen3Speaker(for: nil), "vivian")
        XCTAssertEqual(LocalMLXTTSMapping.qwen3Speaker(for: "   "), "vivian")
        XCTAssertEqual(LocalMLXTTSMapping.qwen3Speaker(for: "clone:abc"), "vivian")
    }

    func testMLXTTSEngineReadinessMatchesResolverAndSimulatorGuard() {
        let unready = MLXTTSEngine { nil }
        XCTAssertFalse(unready.isReady)

        let stubModel = LocalTTSModelCatalog.defaultModel
        let stubVariant = LocalTTSModelCatalog.defaultVariant
        let ready = MLXTTSEngine {
            (stubModel, stubVariant, FileManager.default.temporaryDirectory)
        }
        #if targetEnvironment(simulator)
        XCTAssertFalse(ready.isReady)
        #else
        XCTAssertTrue(ready.isReady)
        #endif
    }

    func testSplitIntoSafeChunksRespectsMaxLengthForChineseAndEnglish() {
        XCTAssertEqual(LocalMLXTTSMapping.splitIntoSafeChunks("  你好世界。 "), ["你好世界。"])
        XCTAssertTrue(LocalMLXTTSMapping.splitIntoSafeChunks("   ").isEmpty)

        let longChinese = "这是第一句比较长的话，包含逗号和细节描述用来测试自动分片功能，确保长句子能够按照自然的标点切分，这是第二句话也很长用来确认模型不会因为一次性合成过长文本而触发内存峰值，最后结束。"
        let zhChunks = LocalMLXTTSMapping.splitIntoSafeChunks(longChinese)
        XCTAssertGreaterThan(zhChunks.count, 1)
        XCTAssertTrue(zhChunks.allSatisfy { !$0.isEmpty && $0.count <= 85 })
        XCTAssertEqual(zhChunks.joined(), longChinese)

        let unpunctuated = String(repeating: "あ", count: 200)
        let hardChunks = LocalMLXTTSMapping.splitIntoSafeChunks(unpunctuated)
        XCTAssertEqual(hardChunks.count, 3)
        XCTAssertTrue(hardChunks.allSatisfy { !$0.isEmpty && $0.count <= 85 })
        XCTAssertEqual(hardChunks.joined(), unpunctuated)
    }

    func testStitchAudioChunksAddsGapAndEdgeFadeOnlyForMultipleChunks() {
        XCTAssertEqual(LocalMLXTTSMapping.stitchAudioChunks([], sampleRate: 24_000), [])

        let single: [Float] = [0.5, 0.5, 0.5, 0.5]
        XCTAssertEqual(LocalMLXTTSMapping.stitchAudioChunks([[], single], sampleRate: 24_000), single)

        let chunk = [Float](repeating: 1.0, count: 1_000)
        let stitched = LocalMLXTTSMapping.stitchAudioChunks(
            [chunk, chunk],
            sampleRate: 1_000,
            gapSeconds: 0.08,
            edgeFadeSeconds: 0.015
        )
        XCTAssertEqual(stitched.count, 1_000 + 80 + 1_000)
        // Fade-in starts near zero, interior stays unattenuated, gap is pure silence, fade-out tapers near zero.
        XCTAssertLessThan(stitched[0], 0.2)
        XCTAssertEqual(stitched[500], 1.0, accuracy: 0.0001)
        XCTAssertLessThan(stitched[999], 0.2)
        XCTAssertTrue(stitched[1_000..<1_080].allSatisfy { $0 == 0 })
        XCTAssertLessThan(stitched[1_080], 0.2)
        XCTAssertEqual(stitched[1_580], 1.0, accuracy: 0.0001)
        XCTAssertLessThan(stitched[2_079], 0.2)
    }

    func testCosyVoiceSplitForLongFormHandlesChinesePunctuationAndHardCap() {
        let chineseInput = "今天天气非常不错，我们在公园里散步聊了很多关于本地语音合成的技术细节；随后又测试了多种不同长度和标点的句子。为了保证在移动设备上有更低的内存峰值与稳定表现，长句子需要按照自然的标点边界自动切分成多个可控的短片段！"
        let segments = CosyVoiceTTSModel.splitForLongForm(chineseInput)
        XCTAssertGreaterThan(segments.count, 1)
        XCTAssertTrue(segments.allSatisfy { !$0.isEmpty && $0.count <= 85 })
        XCTAssertEqual(
            segments.joined().filter { !$0.isWhitespace },
            chineseInput.filter { !$0.isWhitespace }
        )

        let unpunctuated = String(repeating: "测", count: 200)
        let hardSegments = CosyVoiceTTSModel.splitForLongForm(unpunctuated)
        XCTAssertEqual(hardSegments.count, 3)
        XCTAssertTrue(hardSegments.allSatisfy { !$0.isEmpty && $0.count <= 85 })
        XCTAssertEqual(hardSegments.joined(), unpunctuated)
    }

    func testNormalizedCosyVoiceChunkHandlesDanglingTrailingPunctuation() {
        XCTAssertEqual(
            LocalMLXTTSMapping.normalizedCosyVoiceChunk("还有啥没试过的？比如："),
            "还有啥没试过的？比如，"
        )
        XCTAssertEqual(
            LocalMLXTTSMapping.normalizedCosyVoiceChunk("Try items:"),
            "Try items,"
        )
        XCTAssertEqual(
            LocalMLXTTSMapping.normalizedCosyVoiceChunk("第一项；"),
            "第一项，"
        )
        XCTAssertEqual(
            LocalMLXTTSMapping.normalizedCosyVoiceChunk("一气呵成——"),
            "一气呵成，"
        )
        // Interior colons, trailing commas, and sentence-ending punctuation remain unchanged.
        XCTAssertEqual(
            LocalMLXTTSMapping.normalizedCosyVoiceChunk("比如：每周六上午。"),
            "比如：每周六上午。"
        )
        XCTAssertEqual(
            LocalMLXTTSMapping.normalizedCosyVoiceChunk("从创建提醒到删除提醒，"),
            "从创建提醒到删除提醒，"
        )
    }

    func testCamPlusPlusMelExtractorProducesZeroMeanNormalized80BinFeatures() {
        let extractor = CamPlusPlusMelExtractor()
        let sampleRate = 16_000
        let count = sampleRate / 2
        let audio = (0..<count).map { index in
            Float(sin(2.0 * Double.pi * 440.0 * Double(index) / Double(sampleRate))) * 0.5
        }
        let (melSpec, nFrames) = extractor.extractRaw(audio)
        XCTAssertGreaterThan(nFrames, 10)
        XCTAssertEqual(melSpec.count, nFrames * 80)
        XCTAssertTrue(melSpec.allSatisfy(\.isFinite))

        for bin in 0..<80 {
            var sum: Float = 0
            for frame in 0..<nFrames {
                sum += melSpec[frame * 80 + bin]
            }
            let mean = sum / Float(nFrames)
            XCTAssertEqual(mean, 0, accuracy: 1e-4, "Bin \(bin) CMN mean should be zero")
        }
    }

    func testNormalizedQwen3ChunkHandlesMixedAcronymsAndPreservesPureEnglish() {
        XCTAssertEqual(LocalMLXTTSMapping.normalizedQwen3Chunk("SQL慢查询"), "SQL 慢查询")
        XCTAssertEqual(LocalMLXTTSMapping.normalizedQwen3Chunk("优化HTTP接口性能"), "优化 HTTP 接口性能")
        XCTAssertEqual(LocalMLXTTSMapping.normalizedQwen3Chunk("使用SwiftUI开发"), "使用 SwiftUI 开发")
        XCTAssertEqual(LocalMLXTTSMapping.normalizedQwen3Chunk("Hello WORLD API"), "Hello WORLD API")
        XCTAssertEqual(LocalMLXTTSMapping.normalizedQwen3Chunk("潜在O(N²)暴力循环"), "潜在 O(N 平方)暴力循环")
        XCTAssertEqual(
            LocalMLXTTSMapping.resolvedQwen3ChunkLanguage(for: "SQL", defaultLanguage: "chinese", voiceID: nil),
            "chinese"
        )
    }

    func testNormalizedQwen3ChunkReplacesDanglingTrailingPunctuation() {
        XCTAssertEqual(LocalMLXTTSMapping.normalizedQwen3Chunk("4. 性能调优："), "4、性能调优。")
        XCTAssertEqual(LocalMLXTTSMapping.normalizedQwen3Chunk("Step 4:"), "Step 4.")
        XCTAssertEqual(LocalMLXTTSMapping.normalizedQwen3Chunk("第一项；"), "第一项。")
        XCTAssertEqual(LocalMLXTTSMapping.normalizedQwen3Chunk("一气呵成——"), "一气呵成。")
        XCTAssertEqual(LocalMLXTTSMapping.normalizedQwen3Chunk("比如：每周六上午。"), "比如：每周六上午。")
        XCTAssertEqual(LocalMLXTTSMapping.normalizedQwen3Chunk("第一句。5. 打杂跑腿"), "第一句。5、打杂跑腿")
        XCTAssertEqual(LocalMLXTTSMapping.normalizedQwen3Chunk("圆周率是3.14"), "圆周率是3.14")
        XCTAssertEqual(LocalMLXTTSMapping.normalizedQwen3Chunk("升级到v2.1版本"), "升级到 v2.1 版本")
    }

    func testAdaptivePrebufferSecondsRespondsToRTFAndCooldown() {
        XCTAssertEqual(MLXTTSEngine.adaptivePrebufferSeconds(lastRTF: 0, secondsSinceLastEnd: .infinity, rate: 1.0), 0)
        XCTAssertEqual(MLXTTSEngine.adaptivePrebufferSeconds(lastRTF: 0.85, secondsSinceLastEnd: 0.5, rate: 1.0), 0)
        XCTAssertEqual(MLXTTSEngine.adaptivePrebufferSeconds(lastRTF: 1.05, secondsSinceLastEnd: 0.5, rate: 1.0), 2.8)
        XCTAssertEqual(MLXTTSEngine.adaptivePrebufferSeconds(lastRTF: 0.85, secondsSinceLastEnd: 0.5, rate: 1.25), 2.8)
        XCTAssertEqual(MLXTTSEngine.adaptivePrebufferSeconds(lastRTF: 1.05, secondsSinceLastEnd: 25.0, rate: 1.0), 0)
    }
}
