// SPDX-License-Identifier: MIT

import Foundation

/// Parsed arguments for `vision_analysis`, enforcing a non-empty prompt and optional target attachment.
public struct VisionAnalysisArguments: Sendable, Equatable, Codable {
    public let prompt: String
    public let attachment: String?

    public init(prompt: String, attachment: String? = nil) {
        self.prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAttachment = attachment?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.attachment = (trimmedAttachment?.isEmpty == false) ? trimmedAttachment : nil
    }

    public static func parse(from argumentsJSON: String) -> VisionAnalysisArguments? {
        guard let data = argumentsJSON.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        let promptKeys = ["prompt", "question", "query", "instruction"]
        let rawPrompt = promptKeys.lazy
            .compactMap { raw[$0] as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })

        guard let rawPrompt else { return nil }

        let attachmentKeys = ["attachment", "file_name", "filename", "attachment_id", "file"]
        let rawAttachment = attachmentKeys.lazy
            .compactMap { raw[$0] as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })

        return VisionAnalysisArguments(prompt: rawPrompt, attachment: rawAttachment)
    }

    public func toJSONObject() -> [String: Any] {
        var obj: [String: Any] = ["prompt": prompt]
        if let attachment {
            obj["attachment"] = attachment
        }
        return obj
    }
}

/// Built-in multimodal inspection tool backed by a user-configured online multimodal service.
public struct VisionAnalysisTool: Tool {
    private let executor: (@Sendable (VisionAnalysisArguments) async throws -> String)?

    public init(executor: (@Sendable (VisionAnalysisArguments) async throws -> String)? = nil) {
        self.executor = executor
    }

    public var schema: ToolSchema {
        ToolSchema(
            name: "vision_analysis",
            description: "Analyze user-attached files or images (documents, PDFs, Office files, audio, video, or photos) "
                + "using the configured online multimodal model. Pass a clear question or extraction instruction in "
                + "'prompt', and optionally specify an attachment filename or id in 'attachment' (omit to analyze all "
                + "attachments from the latest attachment-bearing message).",
            parameters: [
                ToolParam(
                    name: "prompt",
                    kind: .string,
                    description: "Question or instructions for analyzing the attached file(s) or image(s).",
                    required: true
                ),
                ToolParam(
                    name: "attachment",
                    kind: .string,
                    description: "Optional filename or id of a specific attachment to inspect. Omit or pass 'all' to analyze all attachments from the latest message.",
                    required: false
                ),
            ]
        )
    }

    public func execute(argumentsJSON: String) async -> String {
        guard let args = VisionAnalysisArguments.parse(from: argumentsJSON) else {
            return "Error: vision_analysis requires a non-empty prompt."
        }
        guard let executor else {
            return "Error: Vision analysis backend is not configured. Select an online model in Settings → Tools."
        }
        do {
            return try await executor(args)
        } catch {
            return "Error: Vision analysis failed: \(error.localizedDescription)"
        }
    }
}
