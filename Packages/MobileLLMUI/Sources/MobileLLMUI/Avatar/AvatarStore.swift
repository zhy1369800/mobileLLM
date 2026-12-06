// SPDX-License-Identifier: MIT

import Foundation
import Observation

/// Persistent metadata for a digital human avatar profile (built-in 3D or imported ARKit `.usdz` + optional
/// thinking/working loop video clip + optional bound voice & skill).
public struct AvatarProfile: Identifiable, Codable, Hashable, Sendable {
    public static let builtinDefaultID = "builtin:ink-companion"

    public static let builtinDefault = AvatarProfile(
        id: builtinDefaultID,
        name: "云墨",
        isBuiltin: true,
        modelFilename: nil,
        thinkingVideoFilename: nil,
        preferredVoiceID: nil,
        preferredSkillID: nil,
        createdAt: Date(timeIntervalSince1970: 0)
    )

    public let id: String
    public var name: String
    public let isBuiltin: Bool
    public var modelFilename: String?
    public var modelDisplayName: String?
    public var thinkingVideoFilename: String?
    public var preferredVoiceID: String?
    public var preferredSkillID: UUID?
    public let createdAt: Date
    public var portraitFilename: String?

    public init(
        id: String = "avatar:" + UUID().uuidString,
        name: String,
        isBuiltin: Bool = false,
        modelFilename: String? = nil,
        modelDisplayName: String? = nil,
        thinkingVideoFilename: String? = nil,
        preferredVoiceID: String? = nil,
        preferredSkillID: UUID? = nil,
        createdAt: Date = Date(),
        portraitFilename: String? = nil
    ) {
        self.id = id
        self.name = name
        self.isBuiltin = isBuiltin
        self.modelFilename = modelFilename
        self.modelDisplayName = modelDisplayName
        self.thinkingVideoFilename = thinkingVideoFilename
        self.preferredVoiceID = preferredVoiceID
        self.preferredSkillID = preferredSkillID
        self.createdAt = createdAt
        self.portraitFilename = portraitFilename
    }

    public var hasCustom3DModel: Bool {
        guard let modelFilename else { return false }
        return !modelFilename.isEmpty
    }

    public var hasThinkingVideo: Bool {
        guard let thinkingVideoFilename else { return false }
        return !thinkingVideoFilename.isEmpty
    }

    public var hasPortraitImage: Bool {
        guard let portraitFilename else { return false }
        return !portraitFilename.isEmpty
    }
}

public enum AvatarStoreError: LocalizedError, Sendable, Equatable {
    case emptyName
    case unsupportedModelFormat(String)
    case unsupportedVideoFormat(String)
    case unsupportedImageFormat(String)
    case fileTooLarge(limitMB: Int)
    case profileNotFound
    case cannotDeleteBuiltin

    public var errorDescription: String? {
        switch self {
        case .emptyName:
            return "请输入数字人形象名称。"
        case .unsupportedModelFormat(let ext):
            return "不支持的 3D 模型格式「.\(ext)」，请导入 .usdz、.scn 或 .usd 文件。"
        case .unsupportedVideoFormat(let ext):
            return "不支持的视频格式「.\(ext)」，请导入 .mp4、.mov 或 .m4v 文件。"
        case .unsupportedImageFormat(let ext):
            return "不支持的图片格式「.\(ext)」，请导入 .jpg、.jpeg、.png 或 .webp 文件。"
        case .fileTooLarge(let limitMB):
            return "所选文件超出体积限制（上限 \(limitMB) MB）。"
        case .profileNotFound:
            return "未找到该数字人形象。"
        case .cannotDeleteBuiltin:
            return "内置默认数字人不可删除。"
        }
    }
}

/// Stores digital human avatar profiles, imported `.usdz`/`.scn` models, portrait images,
/// and optional thinking/working context loop clips inside `avatars/`.
@MainActor
@Observable
public final class AvatarStore {
    public nonisolated static let supportedModelExtensions: Set<String> = ["usdz", "scn", "usd"]
    public nonisolated static let supportedVideoExtensions: Set<String> = ["mp4", "mov", "m4v"]
    public nonisolated static let supportedImageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp"]
    public nonisolated static let maxModelBytes: Int64 = 100 * 1024 * 1024
    public nonisolated static let maxVideoBytes: Int64 = 50 * 1024 * 1024
    public nonisolated static let maxImageBytes: Int64 = 15 * 1024 * 1024

    public let directory: URL
    public private(set) var profiles: [AvatarProfile] = [AvatarProfile.builtinDefault]

    @ObservationIgnored public var onProfileDeleted: ((_ profileID: String) -> Void)?

    private var manifestURL: URL {
        directory.appending(component: "profiles.json")
    }

    public init(directory: URL) {
        self.directory = directory
        load()
    }

    public func profile(id: String) -> AvatarProfile? {
        profiles.first { $0.id == id }
    }

    public func resolvedProfile(id: String) -> AvatarProfile {
        profile(id: id) ?? profiles.first ?? .builtinDefault
    }

    public func modelURL(for profile: AvatarProfile) -> URL? {
        guard let modelFilename = profile.modelFilename, !modelFilename.isEmpty else {
            return nil
        }
        let url = directory.appending(component: modelFilename)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    public func thinkingVideoURL(for profile: AvatarProfile) -> URL? {
        guard let filename = profile.thinkingVideoFilename, !filename.isEmpty else {
            return nil
        }
        let url = directory.appending(component: filename)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    public func portraitURL(for profile: AvatarProfile) -> URL? {
        guard let filename = profile.portraitFilename, !filename.isEmpty else {
            return nil
        }
        let url = directory.appending(component: filename)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    @discardableResult
    public func addProfile(
        name: String,
        modelSourceURL: URL? = nil,
        modelDisplayName: String? = nil,
        thinkingVideoSourceURL: URL? = nil,
        preferredVoiceID: String? = nil,
        preferredSkillID: UUID? = nil,
        portraitSourceURL: URL? = nil
    ) throws -> AvatarProfile {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw AvatarStoreError.emptyName }

        let copiedModelFilename = try modelSourceURL.map { try copyAsset($0, kind: .model) }
        let resolvedModelDisplayName: String? = copiedModelFilename == nil
            ? nil
            : Self.resolvedDisplayName(explicit: modelDisplayName, sourceURL: modelSourceURL)
        var copiedVideoFilename: String?
        var copiedPortraitFilename: String?
        do {
            copiedVideoFilename = try thinkingVideoSourceURL.map { try copyAsset($0, kind: .video) }
            copiedPortraitFilename = try portraitSourceURL.map { try copyAsset($0, kind: .image) }
            let profile = AvatarProfile(
                name: trimmedName,
                isBuiltin: false,
                modelFilename: copiedModelFilename,
                modelDisplayName: resolvedModelDisplayName,
                thinkingVideoFilename: copiedVideoFilename,
                preferredVoiceID: preferredVoiceID,
                preferredSkillID: preferredSkillID,
                portraitFilename: copiedPortraitFilename
            )
            // Keep built-in default pinned first; insert custom profiles right after it.
            let insertIndex = profiles.first?.isBuiltin == true ? 1 : 0
            profiles.insert(profile, at: insertIndex)
            do {
                try saveManifest()
            } catch {
                profiles.remove(at: insertIndex)
                throw error
            }
            return profile
        } catch {
            if let copiedModelFilename {
                try? FileManager.default.removeItem(at: directory.appending(component: copiedModelFilename))
            }
            if let copiedVideoFilename {
                try? FileManager.default.removeItem(at: directory.appending(component: copiedVideoFilename))
            }
            if let copiedPortraitFilename {
                try? FileManager.default.removeItem(at: directory.appending(component: copiedPortraitFilename))
            }
            throw error
        }
    }

    public func updateProfile(
        id: String,
        name: String,
        preferredVoiceID: String? = nil,
        preferredSkillID: UUID? = nil
    ) throws {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw AvatarStoreError.emptyName }
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else {
            throw AvatarStoreError.profileNotFound
        }
        profiles[idx].name = trimmedName
        profiles[idx].preferredVoiceID = preferredVoiceID
        profiles[idx].preferredSkillID = preferredSkillID
        try saveManifest()
    }

    public func attachModel(profileID: String, sourceURL: URL, displayName: String? = nil) throws {
        guard let idx = profiles.firstIndex(where: { $0.id == profileID }) else {
            throw AvatarStoreError.profileNotFound
        }
        let newFilename = try copyAsset(sourceURL, kind: .model)
        let oldFilename = profiles[idx].modelFilename
        let oldDisplayName = profiles[idx].modelDisplayName
        profiles[idx].modelFilename = newFilename
        profiles[idx].modelDisplayName = Self.resolvedDisplayName(explicit: displayName, sourceURL: sourceURL)
        do {
            try saveManifest()
            if let oldFilename, oldFilename != newFilename {
                try? FileManager.default.removeItem(at: directory.appending(component: oldFilename))
            }
        } catch {
            profiles[idx].modelFilename = oldFilename
            profiles[idx].modelDisplayName = oldDisplayName
            try? FileManager.default.removeItem(at: directory.appending(component: newFilename))
            throw error
        }
    }

    public func removeCustomModel(profileID: String) throws {
        guard let idx = profiles.firstIndex(where: { $0.id == profileID }) else {
            throw AvatarStoreError.profileNotFound
        }
        let oldFilename = profiles[idx].modelFilename
        profiles[idx].modelFilename = nil
        profiles[idx].modelDisplayName = nil
        try saveManifest()
        if let oldFilename {
            try? FileManager.default.removeItem(at: directory.appending(component: oldFilename))
        }
    }

    private static func resolvedDisplayName(explicit: String?, sourceURL: URL?) -> String? {
        if let explicit = explicit?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        guard let last = sourceURL?.lastPathComponent, !last.hasPrefix("avatar-stage-") else {
            return nil
        }
        return last
    }

    public func attachThinkingVideo(profileID: String, sourceURL: URL) throws {
        guard let idx = profiles.firstIndex(where: { $0.id == profileID }) else {
            throw AvatarStoreError.profileNotFound
        }
        let newFilename = try copyAsset(sourceURL, kind: .video)
        let oldFilename = profiles[idx].thinkingVideoFilename
        profiles[idx].thinkingVideoFilename = newFilename
        do {
            try saveManifest()
            if let oldFilename, oldFilename != newFilename {
                try? FileManager.default.removeItem(at: directory.appending(component: oldFilename))
            }
        } catch {
            profiles[idx].thinkingVideoFilename = oldFilename
            try? FileManager.default.removeItem(at: directory.appending(component: newFilename))
            throw error
        }
    }

    public func removeThinkingVideo(profileID: String) throws {
        guard let idx = profiles.firstIndex(where: { $0.id == profileID }) else {
            throw AvatarStoreError.profileNotFound
        }
        let oldFilename = profiles[idx].thinkingVideoFilename
        profiles[idx].thinkingVideoFilename = nil
        try saveManifest()
        if let oldFilename {
            try? FileManager.default.removeItem(at: directory.appending(component: oldFilename))
        }
    }

    public func attachPortraitImage(profileID: String, sourceURL: URL) throws {
        guard let idx = profiles.firstIndex(where: { $0.id == profileID }) else {
            throw AvatarStoreError.profileNotFound
        }
        let newFilename = try copyAsset(sourceURL, kind: .image)
        let oldFilename = profiles[idx].portraitFilename
        profiles[idx].portraitFilename = newFilename
        do {
            try saveManifest()
            if let oldFilename, oldFilename != newFilename {
                try? FileManager.default.removeItem(at: directory.appending(component: oldFilename))
            }
        } catch {
            profiles[idx].portraitFilename = oldFilename
            try? FileManager.default.removeItem(at: directory.appending(component: newFilename))
            throw error
        }
    }

    public func removePortraitImage(profileID: String) throws {
        guard let idx = profiles.firstIndex(where: { $0.id == profileID }) else {
            throw AvatarStoreError.profileNotFound
        }
        let oldFilename = profiles[idx].portraitFilename
        profiles[idx].portraitFilename = nil
        try saveManifest()
        if let oldFilename {
            try? FileManager.default.removeItem(at: directory.appending(component: oldFilename))
        }
    }

    public func delete(id: String) throws {
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else {
            throw AvatarStoreError.profileNotFound
        }
        guard !profiles[idx].isBuiltin else {
            throw AvatarStoreError.cannotDeleteBuiltin
        }
        let removed = profiles.remove(at: idx)
        if let modelFilename = removed.modelFilename {
            try? FileManager.default.removeItem(at: directory.appending(component: modelFilename))
        }
        if let videoFilename = removed.thinkingVideoFilename {
            try? FileManager.default.removeItem(at: directory.appending(component: videoFilename))
        }
        if let portraitFilename = removed.portraitFilename {
            try? FileManager.default.removeItem(at: directory.appending(component: portraitFilename))
        }
        try saveManifest()
        onProfileDeleted?(id)
    }

    public func eraseAllData() throws {
        profiles = [.builtinDefault]
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return }
        try fm.removeItem(at: directory)
    }

    // MARK: - Persistence & Asset Copying

    public enum ImportedAssetKind: Sendable {
        case model
        case video
        case image
    }

    /// Validates extension/size and copies a security-scoped File Provider URL into a durable temp file
    /// off the main actor immediately after picker dismissal.
    public nonisolated static func stageImportedFile(
        _ sourceURL: URL,
        kind: ImportedAssetKind
    ) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let ext = sourceURL.pathExtension.lowercased()
            let maxBytes: Int64
            switch kind {
            case .model:
                guard supportedModelExtensions.contains(ext) else {
                    throw AvatarStoreError.unsupportedModelFormat(ext)
                }
                maxBytes = maxModelBytes
            case .video:
                guard supportedVideoExtensions.contains(ext) else {
                    throw AvatarStoreError.unsupportedVideoFormat(ext)
                }
                maxBytes = maxVideoBytes
            case .image:
                guard supportedImageExtensions.contains(ext) else {
                    throw AvatarStoreError.unsupportedImageFormat(ext)
                }
                maxBytes = maxImageBytes
            }

            let scoped = sourceURL.startAccessingSecurityScopedResource()
            defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }

            try validateFileSize(at: sourceURL, maxBytes: maxBytes)

            let fm = FileManager.default
            let stagedURL = fm.temporaryDirectory
                .appending(component: "avatar-stage-\(UUID().uuidString).\(ext)")
            if fm.fileExists(atPath: stagedURL.path) {
                try fm.removeItem(at: stagedURL)
            }
            try fm.copyItem(at: sourceURL, to: stagedURL)
            return stagedURL
        }.value
    }

    private nonisolated static func validateFileSize(at url: URL, maxBytes: Int64) throws {
        let resourceSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        let attrSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
        if let byteCount = resourceSize ?? attrSize, byteCount > maxBytes {
            throw AvatarStoreError.fileTooLarge(limitMB: Int(maxBytes / (1024 * 1024)))
        }
    }

    private func copyAsset(_ sourceURL: URL, kind: ImportedAssetKind) throws -> String {
        let ext = sourceURL.pathExtension.lowercased()
        let maxBytes: Int64
        switch kind {
        case .model:
            guard Self.supportedModelExtensions.contains(ext) else {
                throw AvatarStoreError.unsupportedModelFormat(ext)
            }
            maxBytes = Self.maxModelBytes
        case .video:
            guard Self.supportedVideoExtensions.contains(ext) else {
                throw AvatarStoreError.unsupportedVideoFormat(ext)
            }
            maxBytes = Self.maxVideoBytes
        case .image:
            guard Self.supportedImageExtensions.contains(ext) else {
                throw AvatarStoreError.unsupportedImageFormat(ext)
            }
            maxBytes = Self.maxImageBytes
        }

        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let filename = "\(UUID().uuidString).\(ext)"
        let destination = directory.appending(component: filename)

        let isTempStaged = sourceURL.lastPathComponent.hasPrefix("avatar-stage-")
            && sourceURL.standardizedFileURL.path.hasPrefix(fm.temporaryDirectory.standardizedFileURL.path)

        let scoped = isTempStaged ? false : sourceURL.startAccessingSecurityScopedResource()
        defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
        try Self.validateFileSize(at: sourceURL, maxBytes: maxBytes)
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        if isTempStaged {
            do {
                try fm.moveItem(at: sourceURL, to: destination)
            } catch {
                try fm.copyItem(at: sourceURL, to: destination)
                try? fm.removeItem(at: sourceURL)
            }
        } else {
            try fm.copyItem(at: sourceURL, to: destination)
        }
        return filename
    }

    private func load() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: manifestURL.path),
              let data = try? Data(contentsOf: manifestURL),
              let decoded = try? JSONDecoder().decode([AvatarProfile].self, from: data) else {
            profiles = [.builtinDefault]
            return
        }

        var normalized: [AvatarProfile] = []
        for var profile in decoded {
            if let modelFilename = profile.modelFilename,
               !fm.fileExists(atPath: directory.appending(component: modelFilename).path) {
                profile.modelFilename = nil
            }
            if let videoFilename = profile.thinkingVideoFilename,
               !fm.fileExists(atPath: directory.appending(component: videoFilename).path) {
                profile.thinkingVideoFilename = nil
            }
            if let portraitFilename = profile.portraitFilename,
               !fm.fileExists(atPath: directory.appending(component: portraitFilename).path) {
                profile.portraitFilename = nil
            }
            normalized.append(profile)
        }

        if let builtinIdx = normalized.firstIndex(where: { $0.id == AvatarProfile.builtinDefaultID }) {
            let builtin = normalized.remove(at: builtinIdx)
            normalized.insert(builtin, at: 0)
        } else {
            normalized.insert(.builtinDefault, at: 0)
        }
        profiles = normalized
    }

    private func saveManifest() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(profiles)
        try data.write(to: manifestURL, options: [.atomic])
    }
}
