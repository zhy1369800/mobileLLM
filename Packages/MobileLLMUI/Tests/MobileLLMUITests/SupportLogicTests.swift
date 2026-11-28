// SPDX-License-Identifier: MIT

import XCTest
import LLMCore
@testable import MobileLLMUI

/// Pure UI-support logic that had slipped through without tests: the markdown block splitter (incl.
/// mid-stream code fences), the compact number formatter, and the streaming "has content" gate.
final class SupportLogicTests: XCTestCase {

    // MARK: MarkdownBlock.parse

    func testParsesPlainProseAsOneBlock() {
        let blocks = MarkdownBlock.parse("Hello **world**, this is prose.")
        XCTAssertEqual(blocks.count, 1)
        guard case .prose(let s) = blocks[0].kind else { return XCTFail("expected prose") }
        XCTAssertTrue(s.contains("world"))
    }

    func testSplitsFencedCodeWithLanguage() {
        let blocks = MarkdownBlock.parse("Here:\n```swift\nlet x = 1\n```\nDone.")
        XCTAssertEqual(blocks.count, 3)   // prose, code, prose
        guard case .code(let lang, let code) = blocks[1].kind else { return XCTFail("expected code block") }
        XCTAssertEqual(lang, "swift")
        XCTAssertEqual(code, "let x = 1")
        XCTAssertEqual(blocks.map(\.id), [0, 1, 2], "block ids are stable position ids for view reuse")
    }

    func testUnterminatedFenceMidStreamRendersAsCode() {
        // While streaming, an opened-but-not-closed fence should still read as a code block.
        let blocks = MarkdownBlock.parse("```python\nprint(1)")
        XCTAssertEqual(blocks.count, 1)
        guard case .code(let lang, let code) = blocks[0].kind else { return XCTFail("expected code") }
        XCTAssertEqual(lang, "python")
        XCTAssertEqual(code, "print(1)")
    }

    func testEmptyTextYieldsNoBlocks() {
        XCTAssertTrue(MarkdownBlock.parse("").isEmpty)
        XCTAssertTrue(MarkdownBlock.parse("\n\n").isEmpty, "newline-only prose trims to nothing")
    }

    // MARK: Format.shortCount

    func testShortCount() {
        XCTAssertEqual(Format.shortCount(999), "999")
        XCTAssertEqual(Format.shortCount(1000), "1K")
        XCTAssertEqual(Format.shortCount(2048), "2K")
        XCTAssertEqual(Format.shortCount(363790), "363K")
    }

    // MARK: Format.context & compactTokenCount

    func testCompactTokenCountAndContextFormat() {
        XCTAssertEqual(Format.compactTokenCount(0), "0")
        XCTAssertEqual(Format.compactTokenCount(999), "999")
        XCTAssertEqual(Format.compactTokenCount(1000), "1k")
        XCTAssertEqual(Format.compactTokenCount(1200), "1.2k")
        XCTAssertEqual(Format.compactTokenCount(1240), "1.24k")
        XCTAssertEqual(Format.compactTokenCount(1245), "1.25k")
        XCTAssertEqual(Format.compactTokenCount(20845), "20.85k")
        XCTAssertEqual(Format.context(500, 8192), "500 / 8K")
        XCTAssertEqual(Format.context(20845, 32768), "20.85k / 32K")
    }

    func testAssistantInlineBase64StrippingAndExtraction() {
        let sampleBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let b64 = sampleBytes.base64EncodedString()
        let markdown = "Here is your cat:\n\n![cat](data:image/png;base64,\(b64))\n\nAnd remote:\n![dog](https://example.com/dog.jpg)"

        let assistant = Message(role: .assistant, answer: markdown)
        XCTAssertEqual(
            assistant.modelHistoryText,
            "Here is your cat:\n\n[Generated image]\n\nAnd remote:\n![dog](https://example.com/dog.jpg)"
        )

        let extracted = Message.extractedMarkdownImages(from: markdown)
        XCTAssertEqual(extracted.count, 2)
        XCTAssertEqual(extracted[0], .base64(data: sampleBytes, mimeType: "image/png"))
        XCTAssertEqual(extracted[1], .remote(URL(string: "https://example.com/dog.jpg")!))
    }

    func testBytesFormatsNonEmpty() {
        XCTAssertFalse(Format.bytes(2_740_937_888).isEmpty)   // platform-formatted, just not blank
    }

    // MARK: Format.statsFooter

    func testStatsFooterPreservesPositiveFractionalThroughput() {
        XCTAssertEqual(
            Format.statsFooter(stats(tokensPerSecond: 0.4), modelName: "Bonsai 8B"),
            "Bonsai 8B · 4 tok · 0.4 tok/s · stop: eos"
        )
    }

    func testStatsFooterUsesPositiveBoundForExtremelyLowThroughput() {
        XCTAssertEqual(
            Format.statsFooter(stats(tokensPerSecond: 0.004), modelName: "Bonsai 8B"),
            "Bonsai 8B · 4 tok · <0.1 tok/s · stop: eos"
        )
    }

    func testStatsFooterFormatsAccurateTenthsForNormalThroughput() {
        XCTAssertEqual(
            Format.statsFooter(stats(tokensPerSecond: 12.4), modelName: "Gemma 4 E2B"),
            "Gemma 4 E2B · 4 tok · 12.4 tok/s · stop: eos"
        )
    }

    func testStatsFooterMarksMaxTokensTruncation() {
        let truncated = Stats(promptTokens: 8, genTokens: 4, promptTPS: 3,
                              tokensPerSecond: 12.4, peakMemoryBytes: 0, stopReason: .maxTokens)
        XCTAssertEqual(
            Format.statsFooter(truncated, modelName: "Qwen3.5 4B"),
            "Qwen3.5 4B · 4 tok · 12.4 tok/s · stop: maxTokens ⚠︎ 已达上限 · 可能截断"
        )
    }

    func testStatsFooterMarksRepetitionInterception() {
        let intercepted = Stats(promptTokens: 8, genTokens: 4, promptTPS: 3,
                                tokensPerSecond: 12.4, peakMemoryBytes: 0, stopReason: .repetition)
        XCTAssertEqual(
            Format.statsFooter(intercepted, modelName: "Qwen3.5 4B"),
            "Qwen3.5 4B · 4 tok · 12.4 tok/s · stop: repetition ⚠︎ 异常复读拦截"
        )
    }

    private func stats(tokensPerSecond: Double) -> Stats {
        Stats(promptTokens: 8, genTokens: 4, promptTPS: 3,
              tokensPerSecond: tokensPerSecond, peakMemoryBytes: 0, stopReason: .eos)
    }

    // MARK: StreamingState.hasAnyContent

    func testStreamingHasContentGate() {
        var s = StreamingState(messageID: UUID())
        XCTAssertFalse(s.hasAnyContent, "a fresh warming stream has nothing to show")
        s.answer = "hi"
        XCTAssertTrue(s.hasAnyContent)
        s.answer = ""; s.reasoning = "thinking"
        XCTAssertTrue(s.hasAnyContent)
        // A tool call before any text also counts as content (so we don't show the warming shimmer).
        s.reasoning = ""
        s.toolActivity = [ToolRun(name: "calculator", arguments: "{}")]
        XCTAssertTrue(s.hasAnyContent)
    }

    func testToolFormattingPrettyJSON() {
        let raw = #"{"b":2,"a":1}"#
        let formatted = ToolFormatting.prettyJSON(orRaw: raw)
        XCTAssertTrue(formatted.contains("\n"))

        let nonJSON = "Deleted reminder 123"
        XCTAssertEqual(ToolFormatting.prettyJSON(orRaw: nonJSON), nonJSON)
    }

    // MARK: QuickNotificationCoordinator Contracts

    func testQuickNotificationCoordinatorIdentifiers() {
        XCTAssertEqual(QuickNotificationCoordinator.standbyCategoryIdentifier, "mobilellm.quick_chat.category.standby")
        XCTAssertEqual(QuickNotificationCoordinator.responseCategoryIdentifier, "mobilellm.quick_chat.category.response")
        XCTAssertEqual(QuickNotificationCoordinator.categoryIdentifier, QuickNotificationCoordinator.standbyCategoryIdentifier)
        XCTAssertEqual(QuickNotificationCoordinator.notificationIdentifier, "mobilellm.quick_chat.banner")
    }

    func testQuickNotificationCoordinatorPostMethodsDoNotCrash() {
        QuickNotificationCoordinator.postStandbyNotification()
        QuickNotificationCoordinator.postThinkingNotification()
        QuickNotificationCoordinator.postResponseNotification(text: "测试回答")
        QuickNotificationCoordinator.postCopiedNotification(text: "已复制内容")
        QuickNotificationCoordinator.postEmptyClipboardNotification()
        QuickNotificationCoordinator.dismissNotification()
    }
}
