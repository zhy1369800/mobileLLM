// SPDX-License-Identifier: MIT

import Foundation

/// Parsed arguments for `generate_image`, enforcing defaults and safe bounds.
public struct ImageGenerationArguments: Sendable, Equatable, Codable {
    public let prompt: String
    public let width: Int
    public let height: Int
    public let numInferenceSteps: Int
    public let seed: Int64
    public let randomizeSeed: Bool
    public let imageURL: String?

    public static let minSeed: Int64 = -9_007_199_254_740_991
    public static let maxSeed: Int64 = 9_007_199_254_740_991

    public init(
        prompt: String,
        width: Int = 1024,
        height: Int = 1024,
        numInferenceSteps: Int = 9,
        seed: Int64 = 42,
        randomizeSeed: Bool = true,
        imageURL: String? = nil
    ) {
        self.prompt = prompt
        self.width = max(64, min(4096, width))
        self.height = max(64, min(4096, height))
        self.numInferenceSteps = max(1, min(100, numInferenceSteps))
        self.seed = max(Self.minSeed, min(Self.maxSeed, seed))
        self.randomizeSeed = randomizeSeed
        let trimmedImageURL = imageURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.imageURL = (trimmedImageURL?.isEmpty == false) ? trimmedImageURL : nil
    }

    public static func parse(from argumentsJSON: String) -> ImageGenerationArguments? {
        guard let data = argumentsJSON.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let prompt = (raw["prompt"] as? String)?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              !prompt.isEmpty
        else { return nil }

        func intValue(_ key: String, fallback: Int) -> Int {
            if let num = raw[key] as? NSNumber { return num.intValue }
            if let str = raw[key] as? String, let parsed = Int(str) { return parsed }
            return fallback
        }

        func int64Value(_ key: String, fallback: Int64) -> Int64 {
            if let num = raw[key] as? NSNumber { return num.int64Value }
            if let str = raw[key] as? String, let parsed = Int64(str) { return parsed }
            return fallback
        }

        func boolValue(_ key: String, fallback: Bool) -> Bool {
            if let b = raw[key] as? Bool { return b }
            if let num = raw[key] as? NSNumber { return num.boolValue }
            if let str = raw[key] as? String {
                let lower = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if lower == "true" { return true }
                if lower == "false" { return false }
            }
            return fallback
        }

        return ImageGenerationArguments(
            prompt: prompt,
            width: intValue("width", fallback: 1024),
            height: intValue("height", fallback: 1024),
            numInferenceSteps: intValue("num_inference_steps", fallback: 9),
            seed: int64Value("seed", fallback: 42),
            randomizeSeed: boolValue("randomize_seed", fallback: true),
            imageURL: raw["image_url"] as? String
        )
    }

    public func toJSONObject() -> [String: Any] {
        var obj: [String: Any] = [
            "prompt": prompt,
            "width": width,
            "height": height,
            "num_inference_steps": numInferenceSteps,
            "seed": seed,
            "randomize_seed": randomizeSeed,
        ]
        if let imageURL {
            obj["image_url"] = imageURL
        }
        return obj
    }
}

/// Unified built-in image generation tool routed to either a configured MCP tool or a cloud model.
public struct ImageGenerationTool: Tool {
    private let executor: (@Sendable (ImageGenerationArguments) async throws -> String)?

    public init(executor: (@Sendable (ImageGenerationArguments) async throws -> String)? = nil) {
        self.executor = executor
    }

    public var schema: ToolSchema {
        ToolSchema(
            name: "generate_image",
            description: "Generate an image from a text prompt using the configured image generation backend. "
                + "Returns a concise status and a markdown image reference you should include in your reply.",
            parameters: [
                ToolParam(
                    name: "prompt",
                    kind: .string,
                    description: "Detailed visual description of the image to generate.",
                    required: true
                ),
                ToolParam(
                    name: "width",
                    kind: .number,
                    description: "Image width in pixels (default 1024).",
                    required: false
                ),
                ToolParam(
                    name: "height",
                    kind: .number,
                    description: "Image height in pixels (default 1024).",
                    required: false
                ),
                ToolParam(
                    name: "num_inference_steps",
                    kind: .number,
                    description: "Number of inference steps (default 9 for turbo models).",
                    required: false
                ),
                ToolParam(
                    name: "seed",
                    kind: .number,
                    description: "Random seed for reproducibility, from -9007199254740991 to 9007199254740991 (default 42).",
                    required: false
                ),
                ToolParam(
                    name: "randomize_seed",
                    kind: .boolean,
                    description: "Whether to randomize the seed on each generation (default true; set false to fix seed).",
                    required: false
                ),
                ToolParam(
                    name: "image_url",
                    kind: .string,
                    description: "Optional reference image URL or mobilellm-image:// reference for image-to-image editing.",
                    required: false
                ),
            ]
        )
    }

    public func execute(argumentsJSON: String) async -> String {
        guard let args = ImageGenerationArguments.parse(from: argumentsJSON) else {
            return "Error: missing or empty 'prompt'."
        }
        guard let executor else {
            return "Image generation backend is not configured. Configure an MCP tool or cloud model in Settings → Tools."
        }
        do {
            return try await executor(args)
        } catch {
            return "Image generation failed: \(error.localizedDescription)"
        }
    }
}
