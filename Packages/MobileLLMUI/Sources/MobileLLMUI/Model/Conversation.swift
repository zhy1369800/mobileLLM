// SPDX-License-Identifier: MIT

import Foundation
import LLMCore
import AgentContracts
import AgentRuntime

/// One message in a conversation (DESIGN §2.4). Reasoning + answer are stored split so the thinking
/// disclosure can re-render a completed turn exactly as it streamed. `parentID` is plumbed for the
/// v1.0 edit/branch pager (the pager UI itself is deferred).
/// A tool the assistant invoked during a turn — its name, a short argument summary, and the result once
/// it returns (nil while running). Shown as an activity row and persisted with the message.
public struct ToolRun: Identifiable, Codable, Sendable, Equatable {
    public var id: UUID
    public var name: String
    public var arguments: String
    public var result: String?
    public var rawCallText: String?
    public var rawResponseText: String?
    public init(id: UUID = UUID(), name: String, arguments: String, result: String? = nil, rawCallText: String? = nil, rawResponseText: String? = nil) {
        self.id = id; self.name = name; self.arguments = arguments; self.result = result; self.rawCallText = rawCallText; self.rawResponseText = rawResponseText
    }
}

public extension ToolRun {
    /// The exact assistant turn captured before this tool's result, or nil when none should be emitted.
    var replayCallText: String? {
        guard let raw = rawCallText, !raw.isEmpty else { return nil }
        return raw
    }
}

/// A reference to one image the user attached to a turn. The bytes live as a FILE
/// (`attachments/<id>.jpg` under the conversation store root, written/deleted by `ConversationStore`),
/// never inlined into the conversation JSON — so a multi-MB photo doesn't bloat every record load, and a
/// hard-delete purges the pixels with the thread (the privacy promise, DESIGN §2.4).
public struct ImageRef: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public init(id: UUID = UUID()) { self.id = id }
    /// The on-disk filename under the store's `attachments/` directory.
    public var fileName: String { "\(id.uuidString).jpg" }
}

/// A text/document or media file attached to a user turn (TXT, MD, source code, PDF, audio, or video).
/// Extracted on-device as plain text (plus derived keyframes for local vision video) so both local and
/// cloud models can reason over it without inflating the visible chat bubble.
public struct FileAttachment: Identifiable, Codable, Sendable, Equatable {
    public enum MediaKind: String, Codable, Sendable, Equatable {
        case document
        case image
        case audio
        case video
    }

    public let id: UUID
    public var fileName: String
    public var fileExtension: String
    public var extractedText: String
    public var originalCharCount: Int
    public var isTruncated: Bool
    public var retainedPercent: Int
    /// Persisted raw file name under `attachments/` (set for PDFs, audio, and video so online APIs can send raw bytes).
    public var storedFileName: String?
    /// Raw file size in bytes when `storedFileName` is persisted.
    public var rawByteCount: Int?
    /// Explicit MIME type for raw persisted attachments (e.g. `audio/mpeg`, `video/mp4`, `application/pdf`).
    public var mimeType: String?
    /// Media category; nil in legacy records (inferred via `resolvedMediaKind`).
    public var mediaKind: MediaKind?
    /// Keyframe thumbnails extracted locally from a video attachment for local vision models.
    public var derivedImageRefs: [ImageRef]?
    /// True when the raw attachment was staged for cloud `vision_analysis` without on-device truncation.
    public var routedViaVisionTool: Bool?

    public var resolvedMediaKind: MediaKind {
        if let mediaKind { return mediaKind }
        let ext = fileExtension.lowercased()
        if MediaAttachmentExtractor.isAudioExtension(ext) { return .audio }
        if MediaAttachmentExtractor.isVideoExtension(ext) { return .video }
        if Self.isImageExtension(ext) { return .image }
        return .document
    }

    public static func isImageExtension(_ ext: String) -> Bool {
        ["jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tiff", "tif", "svg"]
            .contains(ext.lowercased())
    }

    public var symbolName: String {
        switch resolvedMediaKind {
        case .audio:
            return "waveform"
        case .video:
            return "film"
        case .image:
            return "photo"
        case .document:
            return fileExtension.lowercased() == "pdf" ? "doc.richtext" : "doc.text"
        }
    }

    public init(
        id: UUID = UUID(),
        fileName: String,
        fileExtension: String,
        extractedText: String,
        originalCharCount: Int,
        isTruncated: Bool = false,
        retainedPercent: Int = 100,
        storedFileName: String? = nil,
        rawByteCount: Int? = nil,
        mimeType: String? = nil,
        mediaKind: MediaKind? = nil,
        derivedImageRefs: [ImageRef]? = nil,
        routedViaVisionTool: Bool? = nil
    ) {
        self.id = id
        self.fileName = fileName
        self.fileExtension = fileExtension
        self.extractedText = extractedText
        self.originalCharCount = originalCharCount
        self.isTruncated = isTruncated
        self.retainedPercent = retainedPercent
        self.storedFileName = storedFileName
        self.rawByteCount = rawByteCount
        self.mimeType = mimeType
        self.mediaKind = mediaKind
        self.derivedImageRefs = derivedImageRefs
        self.routedViaVisionTool = routedViaVisionTool
    }
}

/// A durable snapshot of the model that generated one assistant turn. Conversation-level model identity
/// tracks only the thread's current selection, so it cannot label historical generation stats after a model
/// switch. IDs preserve machine identity; `displayName` keeps the footer meaningful if a catalog entry is
/// later renamed or removed.
public struct GenerationModel: Codable, Sendable, Equatable {
    public var modelID: String
    public var variantID: String
    public var displayName: String
    public var engine: EngineKind

    public init(modelID: String, variantID: String, displayName: String, engine: EngineKind) {
        self.modelID = modelID
        self.variantID = variantID
        self.displayName = displayName
        self.engine = engine
    }

    public init(_ loaded: LoadedModel) {
        self.init(modelID: loaded.model.id, variantID: loaded.variant.id,
                  displayName: loaded.model.displayName, engine: loaded.variant.engine)
    }
}

public struct Message: Identifiable, Codable, Sendable, Equatable {
    public enum Role: String, Codable, Sendable, Equatable {
        case system, user, assistant
    }

    /// Why an assistant turn ended with no answer text — the user tapped Stop, or generation errored.
    /// Drives the compact "Stopped / Failed — Retry" row instead of a ghost "0 tok" stats line. Optional
    /// → older records (and every normal turn) decode as nil.
    /// Why a committed turn has no text. `stopped` = the user stopped it; `noReply` = the model ended
    /// its turn having produced nothing (a real small-model outcome — labelling that "Stopped" blamed the
    /// user for the model's silence); `failed` = generation threw.
    public enum EmptyOutcome: String, Codable, Sendable, Equatable { case stopped, noReply, failed }

    public let id: UUID
    public var role: Role
    public var createdAt: Date
    /// The visible answer text (everything outside `<think>`).
    public var answer: String
    /// The `<think>` reasoning, if the turn produced any (nil for user/system turns).
    public var reasoning: String?
    /// Set when an assistant turn committed with an empty answer (interrupted before the first token or
    /// failed). nil for every turn that produced text.
    public var emptyOutcome: EmptyOutcome?
    /// Wall-clock the model spent inside its `<think>` block, persisted so the collapsed reasoning tile
    /// shows an honest "Thought for Xs" (optional → old records without it decode as nil).
    public var thinkingSeconds: Double?
    /// Tools the assistant called during this turn (empty/absent for non-tool turns; optional → old
    /// records decode as nil).
    public var toolRuns: [ToolRun]?
    /// End-of-generation stats for an assistant turn (nil while streaming / for non-assistant turns).
    public var stats: Stats?
    /// The exact model/variant that generated this assistant turn. Optional so conversations written by
    /// older app versions decode without migration; an absent value is rendered as an unknown model rather
    /// than incorrectly borrowing the thread's current selection.
    public var generatedBy: GenerationModel?
    /// The turn this message was branched/regenerated from (v1.0 branch pager).
    public var parentID: UUID?
    /// Images the user attached to this turn, as file references (bytes live under the store's
    /// `attachments/` dir — never inline here). Optional → old records without the key decode as nil,
    /// and a text-only turn re-encodes byte-identically (the synthesized Codable omits a nil key).
    public var attachments: [ImageRef]?
    /// Text/document files attached to this turn (TXT, MD, code, PDF). Optional → old records decode as nil.
    public var fileAttachments: [FileAttachment]?
    /// Message-anchored workflow record (spec §20/§23): the initiating message owns the live and
    /// completed workflow row. Optional → old records decode without one.
    public var workflowRecord: WorkflowMessageRecord?
    /// Stable provenance for a workflow's projected final answer. This persisted identity, rather
    /// than an in-memory map or answer-text heuristic, enforces exactly-once projection on relaunch.
    public var workflowResultID: UUID?

    public init(id: UUID = UUID(), role: Role, createdAt: Date = Date(),
                answer: String, reasoning: String? = nil, thinkingSeconds: Double? = nil,
                toolRuns: [ToolRun]? = nil, stats: Stats? = nil, parentID: UUID? = nil,
                emptyOutcome: EmptyOutcome? = nil, attachments: [ImageRef]? = nil,
                fileAttachments: [FileAttachment]? = nil,
                generatedBy: GenerationModel? = nil,
                workflowRecord: WorkflowMessageRecord? = nil,
                workflowResultID: UUID? = nil) {
        self.id = id
        self.role = role
        self.createdAt = createdAt
        self.answer = answer
        self.reasoning = reasoning
        self.thinkingSeconds = thinkingSeconds
        self.toolRuns = toolRuns
        self.stats = stats
        self.generatedBy = generatedBy
        self.parentID = parentID
        self.emptyOutcome = emptyOutcome
        self.attachments = attachments
        self.fileAttachments = fileAttachments
        self.workflowRecord = workflowRecord
        self.workflowResultID = workflowResultID
    }

    /// Plain text sent to the model for this turn: any attached document text blocks followed by
    /// the user's typed message (or `answer` alone when no files are attached).
    public var modelInputText: String {
        modelInputText(delegateAttachmentsToVisionTool: false)
    }

    public func modelInputText(delegateAttachmentsToVisionTool: Bool) -> String {
        Self.composeModelInputText(
            answer: answer,
            files: fileAttachments ?? [],
            images: attachments ?? [],
            delegateAttachmentsToVisionTool: delegateAttachmentsToVisionTool
        )
    }

    /// History text sent to the model for prior turns. Strips massive inline base64 markdown images
    /// from assistant replies so they do not bloat text token budgets across multi-turn image edits.
    public var modelHistoryText: String {
        modelHistoryText(delegateAttachmentsToVisionTool: false)
    }

    public func modelHistoryText(delegateAttachmentsToVisionTool: Bool) -> String {
        let base = modelInputText(delegateAttachmentsToVisionTool: delegateAttachmentsToVisionTool)
        guard role == .assistant else { return base }
        return Self.strippingInlineBase64Images(base)
    }

    public enum ExtractedMarkdownImage: Sendable, Equatable {
        case base64(data: Data, mimeType: String)
        case remote(URL)
        case localImage(fileName: String)
    }

    private static let inlineBase64ImageRegex = try! NSRegularExpression(
        pattern: #"!\[[^\]]*\]\((data:(?:image\/[a-zA-Z0-9.+-]+|application\/octet-stream);base64,[A-Za-z0-9+/=]+)\)"#,
        options: []
    )

    private static let markdownImageTargetRegex = try! NSRegularExpression(
        pattern: #"!\[[^\]]*\]\((data:(image\/[a-zA-Z0-9.+-]+|application\/octet-stream);base64,([A-Za-z0-9+/=]+)|https?:\/\/[^\s\)]+|mobilellm-image:\/\/[^\s\)]+)\)"#,
        options: []
    )

    /// Replaces inline `![alt](data:image/...;base64,...)` payloads with `[Generated image]`.
    public static func strippingInlineBase64Images(_ text: String) -> String {
        guard text.contains("data:image/") || text.contains("data:application/octet-stream;base64,") else {
            return text
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return inlineBase64ImageRegex.stringByReplacingMatches(
            in: text,
            options: [],
            range: range,
            withTemplate: "[Generated image]"
        )
    }

    /// Extracts base64 image payloads and remote image URLs from assistant markdown text.
    public static func extractedMarkdownImages(from text: String) -> [ExtractedMarkdownImage] {
        guard text.contains("![") else { return [] }
        let nsText = text as NSString
        let range = NSRange(location: 0, length: nsText.length)
        let matches = markdownImageTargetRegex.matches(in: text, options: [], range: range)
        var results: [ExtractedMarkdownImage] = []
        for match in matches {
            guard match.numberOfRanges >= 2 else { continue }
            let target = nsText.substring(with: match.range(at: 1))
            if target.hasPrefix("data:") {
                let rawMime = match.range(at: 2).location != NSNotFound
                    ? nsText.substring(with: match.range(at: 2))
                    : "image/png"
                let mimeType = rawMime.hasPrefix("image/") ? rawMime : "image/png"
                let base64 = match.range(at: 3).location != NSNotFound
                    ? nsText.substring(with: match.range(at: 3))
                    : ""
                if let data = Data(base64Encoded: base64), !data.isEmpty {
                    results.append(.base64(data: data, mimeType: mimeType))
                }
            } else if target.hasPrefix("mobilellm-image://") {
                let rawName = String(target.dropFirst("mobilellm-image://".count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let fileName = (rawName as NSString).lastPathComponent
                if !fileName.isEmpty, fileName != ".", fileName != ".." {
                    results.append(.localImage(fileName: fileName))
                }
            } else if let url = URL(string: target) {
                results.append(.remote(url))
            }
        }
        return results
    }

    public static func composeModelInputText(
        answer: String,
        files: [FileAttachment],
        images: [ImageRef] = [],
        delegateAttachmentsToVisionTool: Bool = false
    ) -> String {
        if delegateAttachmentsToVisionTool {
            var manifestLines: [String] = []
            for file in files {
                let kindLabel = file.mimeType ?? file.resolvedMediaKind.rawValue
                let sizeAttr = file.rawByteCount.map { " size=\"\($0) bytes\"" } ?? ""
                manifestLines.append("<attached_file name=\"\(file.fileName)\" type=\"\(kindLabel)\"\(sizeAttr) />")
            }
            for index in images.indices {
                manifestLines.append("<attached_image id=\"image_\(index + 1)\" />")
            }
            guard !manifestLines.isEmpty else { return answer }
            let manifest = manifestLines.joined(separator: "\n")
                + "\n[Use the vision_analysis tool to inspect the attached file(s)/image(s) and answer the user's request.]"
            let trimmedAnswer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedAnswer.isEmpty {
                return manifest
            }
            return "\(manifest)\n\n\(answer)"
        }

        guard !files.isEmpty else { return answer }
        let blocks = files.compactMap { file -> String? in
            let text = file.extractedText.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                if file.routedViaVisionTool == true {
                    let kindLabel = file.mimeType ?? file.resolvedMediaKind.rawValue
                    return "<attached_file name=\"\(file.fileName)\" type=\"\(kindLabel)\" />"
                }
                return nil
            }
            let meta = file.isTruncated ? " truncated=\"true\" retained=\"\(file.retainedPercent)%\"" : ""
            return "<file name=\"\(file.fileName)\"\(meta)>\n\(file.extractedText)\n</file>"
        }.joined(separator: "\n\n")
        let trimmedAnswer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        if blocks.isEmpty {
            return answer
        }
        if trimmedAnswer.isEmpty {
            return blocks
        }
        return "\(blocks)\n\n\(answer)"
    }

    var approximateTokens: Int {
        var count = TokenEstimate.tokens(in: modelInputText)
        if let runs = toolRuns {
            for run in runs {
                let callText = run.rawCallText ?? "\(run.name) \(run.arguments)"
                count += TokenEstimate.tokens(in: callText)
                if let res = run.result {
                    let respText = run.rawResponseText ?? res
                    count += TokenEstimate.tokens(in: respText)
                }
            }
        }
        return count
    }

    /// Whether this turn carries anything the engine should see — visible text, image/file attachments, or tool runs.
    var hasVisibleContent: Bool {
        !answer.isEmpty
            || !(attachments?.isEmpty ?? true)
            || !(fileAttachments?.isEmpty ?? true)
            || !(toolRuns?.isEmpty ?? true)
    }
}

/// A chat thread (DESIGN §2.4). Persisted one-record-per-file by `ConversationStore`; a lightweight
/// `ConversationIndexEntry` mirrors it in `index.json` for fast list rendering.
/// Per-thread sampling overrides: a nil field means "follow the global Settings value".
public struct ConversationSampling: Codable, Sendable, Equatable {
    public var temperature: Double?
    public var topP: Double?
    public var maxTokens: Int?

    public init(temperature: Double? = nil, topP: Double? = nil, maxTokens: Int? = nil) {
        self.temperature = temperature
        self.topP = topP
        self.maxTokens = maxTokens
    }
}

public struct Conversation: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var title: String
    public let createdAt: Date
    public var updatedAt: Date
    /// Optional reference to a named system prompt; MVP threads inline the system prompt from Settings.
    public var systemPromptID: String?
    public var modelID: String
    /// The variant's Hugging Face repo id (`LLMVariant.id`).
    public var variantID: String
    public var messages: [Message]
    public var pinned: Bool
    /// The skill activated for this thread (Skills v1), if any. Its instructions ride the system prompt on
    /// every turn (`ChatStore.systemPrompt(base:skill:)`). Optional → old records without the key decode as
    /// nil, and a skill-less thread re-encodes byte-identically (the synthesized Codable omits a nil key,
    /// exactly like `Message.attachments`).
    public var skillID: UUID?
    /// Multi-skill selection for this thread (Skills v2). When empty or 1 item, kept nil so
    /// single-skill and skill-less records stay byte-compatible with v1 Codable snapshots.
    public var skillIDs: [UUID]?
    /// The conversation-persistent tool policy (spec §14). Optional so pre-agent records decode as
    /// nil; a legacy conversation materializes the current global template exactly once on its first
    /// agent-runtime run, then persists the marker.
    public var toolPolicy: ConversationToolPolicy?
    /// Per-thread override for ONLINE service reasoning (nil = follow the service's "Allow reasoning"
    /// setting). Synthesized Codable decodes a missing key as nil, so old records are unaffected.
    public var onlineReasoningEnabled: Bool?
    /// Per-thread context-window override in tokens (nil = follow the app's global setting — the
    /// local `contextLength` or the online `onlineContextLength`). Missing key decodes as nil.
    public var contextLength: Int?
    /// Per-thread sampling overrides (nil = follow global Settings). Missing key decodes as nil.
    public var sampling: ConversationSampling?
    /// Per-thread approval-mode override (nil = follow the product default Safe preset). Adjustable
    /// at any time from the composer menu; frozen into each run. Missing key decodes as nil.
    public var approvalMode: AgentApprovalMode?
    /// Per-thread reasoning effort (nil = `.medium`). Applies when reasoning is enabled. Missing key
    /// decodes as nil.
    public var reasoningEffort: ReasoningEffort?
    /// Pure tag grouping for this conversation (spec §20 "Project"): a conversation may belong to any
    /// number of tags, and tags are shared across conversations. Optional → old records decode as nil.
    public var projectTags: [String]?
    /// Persistent summary generated when the conversation was compacted to fit within context (OGAM-style).
    /// Kept to preserve KV-cache prefix reuse across turns and sessions. Optional → old records decode as nil.
    public var compactionSummary: String?
    /// The last message folded into `compactionSummary`: it and everything before it no longer reach the
    /// model. Set together with the summary; if this message disappears (edit / regenerate) the summary is
    /// stale and ignored. Optional → old records decode as nil.
    public var compactionCutoffMessageID: UUID?
    /// The last message before a `/clear` context divider. Messages up to and including this ID stay
    /// visible in the thread for reading, but are excluded from model context, compaction, and token
    /// accounting. Optional → old records decode as nil.
    public var contextCutoffMessageID: UUID?

    public init(id: UUID = UUID(), title: String = "New Chat", createdAt: Date = Date(),
                updatedAt: Date = Date(), systemPromptID: String? = nil, modelID: String,
                variantID: String, messages: [Message] = [], pinned: Bool = false,
                skillID: UUID? = nil, skillIDs: [UUID]? = nil, toolPolicy: ConversationToolPolicy? = nil,
                onlineReasoningEnabled: Bool? = nil, contextLength: Int? = nil,
                sampling: ConversationSampling? = nil,
                approvalMode: AgentApprovalMode? = nil,
                reasoningEffort: ReasoningEffort? = nil,
                projectTags: [String]? = nil,
                compactionSummary: String? = nil,
                compactionCutoffMessageID: UUID? = nil,
                contextCutoffMessageID: UUID? = nil) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.systemPromptID = systemPromptID
        self.modelID = modelID
        self.variantID = variantID
        self.messages = messages
        self.pinned = pinned
        self.skillID = skillID
        self.skillIDs = skillIDs
        self.toolPolicy = toolPolicy
        self.onlineReasoningEnabled = onlineReasoningEnabled
        self.contextLength = contextLength
        self.sampling = sampling
        self.approvalMode = approvalMode
        self.reasoningEffort = reasoningEffort
        self.projectTags = projectTags
        self.compactionSummary = compactionSummary
        self.compactionCutoffMessageID = compactionCutoffMessageID
        self.contextCutoffMessageID = contextCutoffMessageID
    }

    /// Messages after `contextCutoffMessageID` (the `/clear` context divider), or all messages
    /// when no context divider is active or its anchor message no longer exists.
    public var messagesAfterContextClear: [Message] {
        guard let cutoffID = contextCutoffMessageID,
              let index = messages.firstIndex(where: { $0.id == cutoffID }) else {
            return messages
        }
        return Array(messages[(index + 1)...])
    }

    /// The conversation's project tags (empty when none are stored).
    public var projectTagList: [String] { projectTags ?? [] }

    /// Ordered, deduplicated skill ids active for this conversation (v1 `skillID` + v2 `skillIDs`).
    public var activeSkillIDs: [UUID] {
        get {
            if let ids = skillIDs, !ids.isEmpty {
                var seen = Set<UUID>()
                return ids.filter { seen.insert($0).inserted }
            }
            if let id = skillID { return [id] }
            return []
        }
        set {
            var seen = Set<UUID>()
            let deduped = newValue.filter { seen.insert($0).inserted }
            if deduped.isEmpty {
                skillID = nil
                skillIDs = nil
            } else if deduped.count == 1 {
                skillID = deduped[0]
                skillIDs = nil
            } else {
                skillID = deduped[0]
                skillIDs = deduped
            }
        }
    }

    /// Older workflow sends left the placeholder title untouched. Derive a readable label without
    /// overwriting an explicitly named conversation or its stored original messages.
    public var displayTitle: String {
        if title == "New Chat", let goal = messages.first(where: { $0.workflowRecord != nil })?.answer {
            return ConversationText.title(goal)
        }
        return title
    }

    /// A one-line preview for the conversation list (last user or assistant text).
    public var preview: String {
        for message in messages.reversed() where message.role != .system && !message.answer.isEmpty {
            return ConversationText.preview(message.answer)
        }
        return "No messages yet"
    }

    /// The index projection used for cheap list rendering + persistence consistency.
    var indexEntry: ConversationIndexEntry {
        ConversationIndexEntry(id: id, title: title, createdAt: createdAt, updatedAt: updatedAt,
                               modelID: modelID, messageCount: messages.count, pinned: pinned)
    }
}

/// The lightweight per-thread record kept in `index.json` so the list renders without loading every
/// full conversation file (DESIGN §2.4). `deletedAt` is the soft-delete tombstone.
public struct ConversationIndexEntry: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date
    public var modelID: String
    public var messageCount: Int
    public var pinned: Bool
    /// Set when the thread is soft-deleted; the underlying file is kept so the delete can be undone.
    public var deletedAt: Date?

    public init(id: UUID, title: String, createdAt: Date, updatedAt: Date, modelID: String,
                messageCount: Int, pinned: Bool, deletedAt: Date? = nil) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.modelID = modelID
        self.messageCount = messageCount
        self.pinned = pinned
        self.deletedAt = deletedAt
    }

    public var isDeleted: Bool { deletedAt != nil }
}
