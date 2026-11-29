// SPDX-License-Identifier: MIT

import XCTest
@testable import LLMCore

final class ImageGenerationToolTests: XCTestCase {
    func testArgumentsParsingUsesExpectedDefaults() {
        let parsed = ImageGenerationArguments.parse(from: #"{"prompt":"a cute cat"}"#)
        XCTAssertEqual(parsed?.prompt, "a cute cat")
        XCTAssertEqual(parsed?.width, 1024)
        XCTAssertEqual(parsed?.height, 1024)
        XCTAssertEqual(parsed?.numInferenceSteps, 9)
        XCTAssertEqual(parsed?.seed, 42)
        XCTAssertEqual(parsed?.randomizeSeed, true)
    }

    func testArgumentsParsingRespectsExplicitValuesAndBounds() {
        let json = """
        {
          "prompt": "cyberpunk city",
          "width": 768,
          "height": 1280,
          "num_inference_steps": 12,
          "seed": 123456,
          "randomize_seed": false,
          "image_url": "mobilellm-image://img_1234.png"
        }
        """
        let parsed = ImageGenerationArguments.parse(from: json)
        XCTAssertEqual(parsed?.prompt, "cyberpunk city")
        XCTAssertEqual(parsed?.width, 768)
        XCTAssertEqual(parsed?.height, 1280)
        XCTAssertEqual(parsed?.numInferenceSteps, 12)
        XCTAssertEqual(parsed?.seed, 123456)
        XCTAssertEqual(parsed?.randomizeSeed, false)
        XCTAssertEqual(parsed?.imageURL, "mobilellm-image://img_1234.png")
    }

    func testSchemaContainsAllSevenParameters() {
        let schema = ImageGenerationTool().schema
        XCTAssertEqual(schema.name, "generate_image")
        XCTAssertEqual(
            schema.parameters.map(\.name),
            ["prompt", "width", "height", "num_inference_steps", "seed", "randomize_seed", "image_url"]
        )
        XCTAssertTrue(schema.parameters.first { $0.name == "prompt" }?.required == true)
        XCTAssertTrue(schema.parameters.filter { $0.name != "prompt" }.allSatisfy { !$0.required })
    }
}
