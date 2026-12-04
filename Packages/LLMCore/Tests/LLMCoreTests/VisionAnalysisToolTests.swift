// SPDX-License-Identifier: MIT

import XCTest
@testable import LLMCore

final class VisionAnalysisToolTests: XCTestCase {

    func testArgumentsParseStandardAndAliasKeys() {
        let standard = VisionAnalysisArguments.parse(
            from: #"{"prompt":"Summarize the attached table.","attachment":"report.pdf"}"#
        )
        XCTAssertEqual(standard?.prompt, "Summarize the attached table.")
        XCTAssertEqual(standard?.attachment, "report.pdf")

        let alias = VisionAnalysisArguments.parse(
            from: #"{"question":"  What is in this photo?  ","filename":"  "}"#
        )
        XCTAssertEqual(alias?.prompt, "What is in this photo?")
        XCTAssertNil(alias?.attachment)

        XCTAssertNil(VisionAnalysisArguments.parse(from: #"{"prompt":"   "}"#))
        XCTAssertNil(VisionAnalysisArguments.parse(from: #"{}"#))
        XCTAssertNil(VisionAnalysisArguments.parse(from: "not json"))
    }

    func testSchemaAndDefaultDisabledState() {
        XCTAssertFalse(
            BuiltInToolConfig.defaultEnabled.contains(.visionAnalysis),
            "vision_analysis must be disabled by default"
        )

        let tool = VisionAnalysisTool()
        XCTAssertEqual(tool.schema.name, "vision_analysis")
        XCTAssertEqual(tool.schema.parameters.map(\.name), ["prompt", "attachment"])
        XCTAssertTrue(tool.schema.parameters[0].required)
        XCTAssertFalse(tool.schema.parameters[1].required)
    }

    func testExecuteRoutesToExecutorAndHandlesErrors() async {
        let tool = VisionAnalysisTool { args in
            "Analyzed(\(args.attachment ?? "latest")): \(args.prompt)"
        }
        let ok = await tool.execute(argumentsJSON: #"{"prompt":"Extract totals","attachment":"invoice.xlsx"}"#)
        XCTAssertEqual(ok, "Analyzed(invoice.xlsx): Extract totals")

        let missingPrompt = await tool.execute(argumentsJSON: #"{"attachment":"invoice.xlsx"}"#)
        XCTAssertTrue(missingPrompt.hasPrefix("Error:"))

        let unconfigured = VisionAnalysisTool()
        let unconfiguredResult = await unconfigured.execute(argumentsJSON: #"{"prompt":"Inspect"}"#)
        XCTAssertTrue(unconfiguredResult.contains("not configured"))

        struct SampleError: LocalizedError {
            var errorDescription: String? { "Network timeout" }
        }
        let failing = VisionAnalysisTool { _ in throw SampleError() }
        let failedResult = await failing.execute(argumentsJSON: #"{"prompt":"Inspect"}"#)
        XCTAssertTrue(failedResult.contains("Network timeout"))
    }
}
