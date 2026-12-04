// SPDX-License-Identifier: MIT

import Foundation

/// Resolves user-attached images and files from conversation messages and `ConversationStore`
/// into multimodal payloads for `OnlineCompletionClient.analyzeAttachments(...)`.
public enum VisionAttachmentResolver {
    public static let defaultMaxTotalBytes: UInt64 = 64 * 1024 * 1024

    public enum ResolveError: LocalizedError, Sendable, Equatable {
        case noAttachmentsInConversation
        case attachmentNotFound(requested: String, available: [String])
        case attachmentBytesUnavailable(String)
        case payloadTooLarge(maxMB: Int)

        public var errorDescription: String? {
            switch self {
            case .noAttachmentsInConversation:
                return "No attached files or images were found in this conversation."
            case let .attachmentNotFound(requested, available):
                if available.isEmpty {
                    return "Attachment '\(requested)' was not found."
                }
                return "Attachment '\(requested)' was not found. Available attachments: \(available.joined(separator: ", "))."
            case let .attachmentBytesUnavailable(name):
                return "Could not load bytes for attachment '\(name)'."
            case let .payloadTooLarge(maxMB):
                return "Selected attachments exceed the \(maxMB) MB request limit."
            }
        }
    }

    private struct Candidate {
        let id: String
        let shortImageAlias: String?
        let displayName: String
        let storedFileName: String?
        let mimeType: String
        let fallbackText: String?
    }

    public static func resolve(
        messages: [Message],
        store: ConversationStore,
        requestedAttachment: String?,
        maxTotalBytes: UInt64 = defaultMaxTotalBytes
    ) async throws -> [OnlineCompletionClient.MultimodalAttachment] {
        let userGroups: [[Candidate]] = messages.reversed().compactMap { message in
            guard message.role == .user else { return nil }
            var group: [Candidate] = []
            for file in message.fileAttachments ?? [] {
                let mime = file.mimeType ?? DocumentTextExtractor.inferMIMEType(forExtension: file.fileExtension)
                let fallback = file.extractedText.trimmingCharacters(in: .whitespacesAndNewlines)
                group.append(Candidate(
                    id: file.id.uuidString,
                    shortImageAlias: nil,
                    displayName: file.fileName,
                    storedFileName: file.storedFileName,
                    mimeType: mime,
                    fallbackText: fallback.isEmpty ? nil : fallback
                ))
            }
            for (index, ref) in (message.attachments ?? []).enumerated() {
                let alias = "image_\(index + 1)"
                group.append(Candidate(
                    id: ref.id.uuidString,
                    shortImageAlias: alias,
                    displayName: "\(alias).jpg",
                    storedFileName: ref.fileName,
                    mimeType: "image/jpeg",
                    fallbackText: nil
                ))
            }
            return group.isEmpty ? nil : group
        }

        guard !userGroups.isEmpty else {
            throw ResolveError.noAttachmentsInConversation
        }

        let trimmedRequest = requestedAttachment?.trimmingCharacters(in: .whitespacesAndNewlines)
        let selected: [Candidate]
        if let query = trimmedRequest, !query.isEmpty, query.caseInsensitiveCompare("all") != .orderedSame {
            let allCandidates = userGroups.flatMap { $0 }
            let exactMatches = allCandidates.filter { candidate in
                candidate.id.caseInsensitiveCompare(query) == .orderedSame
                    || candidate.displayName.caseInsensitiveCompare(query) == .orderedSame
                    || (candidate.shortImageAlias?.caseInsensitiveCompare(query) == .orderedSame)
                    || (candidate.storedFileName?.caseInsensitiveCompare(query) == .orderedSame)
            }
            if !exactMatches.isEmpty {
                selected = [exactMatches[0]]
            } else {
                let substringMatches = allCandidates.filter {
                    $0.displayName.localizedCaseInsensitiveContains(query)
                }
                guard let firstMatch = substringMatches.first else {
                    let availableNames = allCandidates.map(\.displayName)
                    throw ResolveError.attachmentNotFound(requested: query, available: availableNames)
                }
                selected = [firstMatch]
            }
        } else {
            selected = userGroups[0]
        }

        var payloads: [OnlineCompletionClient.MultimodalAttachment] = []
        var totalBytes: UInt64 = 0
        for candidate in selected {
            let rawData: Data?
            if let storedFileName = candidate.storedFileName {
                rawData = await store.attachmentFileData(storedFileName)
            } else {
                rawData = nil
            }

            if let data = rawData, !data.isEmpty {
                let (nextTotal, overflow) = totalBytes.addingReportingOverflow(UInt64(data.count))
                guard !overflow, nextTotal <= maxTotalBytes else {
                    throw ResolveError.payloadTooLarge(maxMB: Int(maxTotalBytes / (1024 * 1024)))
                }
                totalBytes = nextTotal
                payloads.append(OnlineCompletionClient.MultimodalAttachment(
                    fileName: candidate.displayName,
                    mimeType: candidate.mimeType,
                    data: data,
                    fallbackText: candidate.fallbackText
                ))
            } else if let fallback = candidate.fallbackText {
                payloads.append(OnlineCompletionClient.MultimodalAttachment(
                    fileName: candidate.displayName,
                    mimeType: candidate.mimeType,
                    data: Data(),
                    fallbackText: fallback
                ))
            } else {
                throw ResolveError.attachmentBytesUnavailable(candidate.displayName)
            }
        }
        return payloads
    }
}
