// SPDX-License-Identifier: MIT

import XCTest
@testable import LLMCore

private actor ExpressionCommandRecorder {
    private(set) var commands: [AvatarExpressionCommand] = []

    func record(_ command: AvatarExpressionCommand) -> String {
        commands.append(command)
        return "Applied \(command.expression)"
    }
}

final class AvatarExpressionToolTests: XCTestCase {
    func testValidCommandClampsIntensityAndDuration() async {
        let recorder = ExpressionCommandRecorder()
        let tool = AvatarExpressionTool { command in
            await recorder.record(command)
        }

        let result = await tool.execute(
            argumentsJSON: #"{"expression":"wink","intensity":2.5,"duration":25.0}"#
        )
        XCTAssertEqual(result, "Applied wink")

        let recorded = await recorder.commands
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded.first?.expression, "wink")
        XCTAssertEqual(recorded.first?.intensity ?? 0, 1.0, accuracy: 0.001)
        XCTAssertEqual(recorded.first?.duration ?? 0, 10.0, accuracy: 0.001)
    }

    func testAliasNormalizationMapsToCanonicalExpressions() async {
        let recorder = ExpressionCommandRecorder()
        let tool = AvatarExpressionTool { command in
            await recorder.record(command)
        }

        _ = await tool.execute(argumentsJSON: #"{"expression":"cute"}"#)
        _ = await tool.execute(argumentsJSON: #"{"expression":"cheek_puff"}"#)
        _ = await tool.execute(argumentsJSON: #"{"expression":"happy"}"#)

        let recorded = await recorder.commands
        XCTAssertEqual(recorded.map(\.expression), ["wink", "puff_cheeks", "smile"])
    }

    func testInvalidExpressionReturnsHelpfulError() async {
        let tool = AvatarExpressionTool()
        let result = await tool.execute(argumentsJSON: #"{"expression":"laser_eyes"}"#)
        XCTAssertTrue(result.hasPrefix("Error:"))
        XCTAssertTrue(result.contains("puff_cheeks"))
    }

    func testDisabledByDefaultAndRequiresExecutorWhenInvoked() async {
        XCTAssertFalse(
            BuiltInToolConfig.defaultEnabled.contains(.setAvatarExpression),
            "set_avatar_expression must be opt-in so text chat does not advertise it by default"
        )

        let unconfiguredRegistry = ToolRegistry.assemble()
        XCTAssertNil(unconfiguredRegistry.tool(named: "set_avatar_expression"))

        let unconfiguredTool = AvatarExpressionTool()
        let unconfiguredResult = await unconfiguredTool.execute(argumentsJSON: #"{"expression":"smile"}"#)
        XCTAssertTrue(unconfiguredResult.hasPrefix("Error:"))

        let recorder = ExpressionCommandRecorder()
        let enabledConfig = BuiltInToolConfig(enabled: [.setAvatarExpression])
        let enabledRegistry = ToolRegistry.assemble(
            config: enabledConfig,
            avatarExpressionExecutor: { command in
                await recorder.record(command)
            }
        )
        let tool = enabledRegistry.tool(named: "set_avatar_expression")
        XCTAssertNotNil(tool)
        let output = await tool?.execute(argumentsJSON: #"{"expression":"smile"}"#)
        XCTAssertEqual(output, "Applied smile")
    }
}
