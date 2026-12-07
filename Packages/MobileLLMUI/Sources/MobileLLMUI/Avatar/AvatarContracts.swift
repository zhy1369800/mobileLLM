// SPDX-License-Identifier: MIT

import AppUI
import Foundation
import LLMCore
import SwiftUI

/// Selects the visual stage shown inside `VoiceChatView`.
public enum AvatarPresentationMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case orb
    case avatar

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .orb: return "水墨粒子球"
        case .avatar: return "数字人"
        }
    }

    public var shortLabel: String {
        switch self {
        case .orb: return "粒子球"
        case .avatar: return "数字人"
        }
    }

    public var systemImage: String {
        switch self {
        case .orb: return "circle.hexagongrid"
        case .avatar: return "person.crop.rectangle"
        }
    }
}

/// Pluggable digital human rendering backend.
/// Mirrors `TTSEngineKind` so native 3D, future on-device lip-sync (CoreML/MLX),
/// and future remote streaming/API renderers share one stage, audio clock, and expression protocol.
public enum AvatarEngineKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case builtin3D
    case localLipSync
    case remoteStream

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .builtin3D: return "原生 3D (SceneKit)"
        case .localLipSync: return "端侧嘴型 (CoreML / MLX)"
        case .remoteStream: return "远端 Ditto 数字人流"
        }
    }

    public var shortLabel: String {
        switch self {
        case .builtin3D: return "原生 3D"
        case .localLipSync: return "端侧嘴型"
        case .remoteStream: return "远端 Ditto"
        }
    }

    public var summary: String {
        switch self {
        case .builtin3D:
            return "内置 3D 头像与导入 ARKit .usdz 模型，60fps 端侧口型与微表情驱动。"
        case .localLipSync:
            return "扩展槽位：后续接入本地 CoreML / MLX 嘴型模型（如 LiteAvatar / FeatherTalk / MuseTalk）。"
        case .remoteStream:
            return "对接自建 Ditto 实时数字人服务（WebSocket 16kHz 音频驱动），支持 Bearer Token 鉴权、AI 人像底图与微表情同步。"
        }
    }

    public var systemImage: String {
        switch self {
        case .builtin3D: return "cube.transparent"
        case .localLipSync: return "cpu"
        case .remoteStream: return "cloud"
        }
    }
}

/// Controllable digital human facial micro-expressions, usable both from UI and `set_avatar_expression`.
public enum AvatarExpression: String, CaseIterable, Codable, Sendable, Identifiable {
    case neutral
    case smile
    case wink
    case pout
    case puffCheeks = "puff_cheeks"
    case shy
    case surprised
    case thinking

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .neutral: return "自然"
        case .smile: return "微笑"
        case .wink: return "Wink"
        case .pout: return "嘟嘴"
        case .puffCheeks: return "鼓腮帮子"
        case .shy: return "害羞"
        case .surprised: return "惊讶"
        case .thinking: return "思考"
        }
    }

    public var systemImage: String {
        switch self {
        case .neutral: return "face.smiling"
        case .smile: return "face.smiling.inverse"
        case .wink: return "eye"
        case .pout: return "mouth"
        case .puffCheeks: return "wind"
        case .shy: return "sparkles"
        case .surprised: return "exclamationmark.circle"
        case .thinking: return "brain"
        }
    }

    public init?(toolName: String) {
        guard let canonical = AvatarExpressionCommand.canonicalExpression(for: toolName) else {
            return nil
        }
        self.init(rawValue: canonical)
    }
}

/// Thread-safe expression trigger snapshot read by high-frequency render loops.
public struct AvatarExpressionRequest: Equatable, Sendable {
    public let expression: AvatarExpression
    public let intensity: Float
    public let duration: TimeInterval
    public let issuedAt: TimeInterval

    public init(
        expression: AvatarExpression,
        intensity: Float,
        duration: TimeInterval,
        issuedAt: TimeInterval
    ) {
        self.expression = expression
        self.intensity = min(max(intensity, 0), 1)
        self.duration = max(duration, 0.2)
        self.issuedAt = issuedAt
    }
}

/// Standard ARKit blendshape names supported by `.usdz` / `.scn` facial rigs and the built-in 3D rig.
public enum ARKitBlendShape: String, CaseIterable, Sendable {
    case eyeBlinkLeft
    case eyeBlinkRight
    case eyeSquintLeft
    case eyeSquintRight
    case eyeWideLeft
    case eyeWideRight
    case eyeLookUpLeft
    case eyeLookUpRight
    case eyeLookDownLeft
    case eyeLookDownRight
    case eyeLookInLeft
    case eyeLookOutLeft
    case eyeLookInRight
    case eyeLookOutRight
    case jawOpen
    case jawForward
    case mouthClose
    case mouthFunnel
    case mouthPucker
    case mouthSmileLeft
    case mouthSmileRight
    case mouthFrownLeft
    case mouthFrownRight
    case mouthStretchLeft
    case mouthStretchRight
    case mouthPressLeft
    case mouthPressRight
    case mouthDimpleLeft
    case mouthDimpleRight
    case browInnerUp
    case browDownLeft
    case browDownRight
    case browOuterUpLeft
    case browOuterUpRight
    case cheekPuff
    case cheekSquintLeft
    case cheekSquintRight
    case noseSneerLeft
    case noseSneerRight

    private static let lowercaseLookup: [String: ARKitBlendShape] = Dictionary(
        uniqueKeysWithValues: allCases.map { ($0.rawValue.lowercased(), $0) }
    )

    /// Matches a SceneKit/USDZ morpher target name (case-insensitive, stripping common mesh prefixes
    /// and Blender-generated numeric deduplication suffixes such as `jawOpen3` or `jawOpen.001`).
    public static func matching(_ rawName: String) -> ARKitBlendShape? {
        let lower = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let exact = lowercaseLookup[lower] { return exact }
        let trimmedDigits = lower.replacingOccurrences(
            of: #"(?:[._]?\d+)$"#,
            with: "",
            options: .regularExpression
        )
        if let match = lowercaseLookup[trimmedDigits] { return match }
        for candidate in [lower, trimmedDigits] {
            for separator in [".", ":", "/"] {
                if let suffix = candidate.split(separator: Character(separator)).last,
                   let match = lowercaseLookup[String(suffix)] {
                    return match
                }
            }
            if let underscoreRange = candidate.range(of: "_", options: .backwards) {
                let suffix = String(candidate[underscoreRange.upperBound...])
                if let match = lowercaseLookup[suffix] {
                    return match
                }
            }
        }
        return nil
    }
}

/// Evaluated per-frame facial weights and head pose emitted by `AvatarAnimator`.
public struct AvatarPoseFrame: Equatable, Sendable {
    public var blendShapes: [ARKitBlendShape: Float]
    public var headPitch: Float
    public var headYaw: Float
    public var headRoll: Float
    public var breathingOffset: Float
    public var blushAmount: Float

    public init(
        blendShapes: [ARKitBlendShape: Float] = [:],
        headPitch: Float = 0,
        headYaw: Float = 0,
        headRoll: Float = 0,
        breathingOffset: Float = 0,
        blushAmount: Float = 0
    ) {
        self.blendShapes = blendShapes
        self.headPitch = headPitch
        self.headYaw = headYaw
        self.headRoll = headRoll
        self.breathingOffset = breathingOffset
        self.blushAmount = blushAmount
    }

    public func weight(for shape: ARKitBlendShape) -> Float {
        blendShapes[shape] ?? 0
    }
}

/// Dependencies and live signal providers handed to an `AvatarEngine` when constructing its stage view.
public struct AvatarStageRenderContext {
    public let profile: AvatarProfile
    public let modelURL: URL?
    public let portraitURL: URL?
    public let idleVideoURL: URL?
    public let isIdleVideoPlaybackAllowed: Bool
    public let voiceState: VoiceChatState
    public let isPaused: Bool
    public let preferredFPS: Int
    public let topSafeAreaInset: CGFloat
    public let remoteBaseURL: String
    public let remoteModelID: String
    public let remoteAPIKeyProvider: @MainActor () -> String
    public let remoteCredentialRevision: UInt64
    public let localLipSyncModelPath: String
    public let visemeProvider: @Sendable () -> AvatarVisemeFrame
    public let levelProvider: @Sendable () -> Float
    public let spokenSentenceProvider: @MainActor () -> String
    public let expressionProvider: @Sendable () -> AvatarExpressionRequest?
    public let onTap: @MainActor () -> Void

    public init(
        profile: AvatarProfile,
        modelURL: URL?,
        portraitURL: URL? = nil,
        idleVideoURL: URL? = nil,
        isIdleVideoPlaybackAllowed: Bool = false,
        voiceState: VoiceChatState,
        isPaused: Bool,
        preferredFPS: Int = 60,
        topSafeAreaInset: CGFloat = 0,
        remoteBaseURL: String,
        remoteModelID: String,
        remoteAPIKeyProvider: @escaping @MainActor () -> String = { "" },
        remoteCredentialRevision: UInt64 = 0,
        localLipSyncModelPath: String,
        visemeProvider: @escaping @Sendable () -> AvatarVisemeFrame,
        levelProvider: @escaping @Sendable () -> Float,
        spokenSentenceProvider: @escaping @MainActor () -> String,
        expressionProvider: @escaping @Sendable () -> AvatarExpressionRequest?,
        onTap: @escaping @MainActor () -> Void
    ) {
        self.profile = profile
        self.modelURL = modelURL
        self.portraitURL = portraitURL
        self.idleVideoURL = idleVideoURL
        self.isIdleVideoPlaybackAllowed = isIdleVideoPlaybackAllowed
        self.voiceState = voiceState
        self.isPaused = isPaused
        self.preferredFPS = preferredFPS
        self.topSafeAreaInset = topSafeAreaInset
        self.remoteBaseURL = remoteBaseURL
        self.remoteModelID = remoteModelID
        self.remoteAPIKeyProvider = remoteAPIKeyProvider
        self.remoteCredentialRevision = remoteCredentialRevision
        self.localLipSyncModelPath = localLipSyncModelPath
        self.visemeProvider = visemeProvider
        self.levelProvider = levelProvider
        self.spokenSentenceProvider = spokenSentenceProvider
        self.expressionProvider = expressionProvider
        self.onTap = onTap
    }
}

/// Unified pluggable contract for all digital human rendering backends (native 3D, local lip-sync, remote API).
@MainActor
public protocol AvatarEngine: AnyObject {
    var kind: AvatarEngineKind { get }
    var displayName: String { get }
    var isReady: Bool { get }
    var unavailableReason: String? { get }
    var supportsExpressions: Bool { get }
    var supportsCustomUSDZ: Bool { get }
    func makeStageView(context: AvatarStageRenderContext) -> AnyView
}

public extension AvatarEngine {
    var unavailableReason: String? { nil }
    var supportsExpressions: Bool { false }
    var supportsCustomUSDZ: Bool { false }
}

/// Default placeholder engine for the on-device lip-sync slot until an external CoreML/MLX package is injected.
@MainActor
public final class UnconfiguredLocalLipSyncAvatarEngine: AvatarEngine {
    public let kind: AvatarEngineKind = .localLipSync
    public let displayName: String = AvatarEngineKind.localLipSync.displayName
    public let isReady: Bool = false
    public let unavailableReason: String? = "尚未接入端侧嘴型引擎（LiteAvatar / FeatherTalk / MuseTalk CoreML）。"

    public init() {}

    public func makeStageView(context: AvatarStageRenderContext) -> AnyView {
        AnyView(
            UnconfiguredAvatarEngineView(
                icon: kind.systemImage,
                title: "端侧真人口型引擎未安装",
                detail: unavailableReason ?? "",
                configuredHint: context.localLipSyncModelPath.isEmpty
                    ? "请在数字人管理中指定模型路径，或切换回「原生 3D」。"
                    : "已保存模型路径：\(context.localLipSyncModelPath)",
                onTap: context.onTap
            )
        )
    }
}

/// Default placeholder engine for the remote streaming / API slot until a remote WebRTC/HTTP backend is injected.
@MainActor
public final class UnconfiguredRemoteStreamAvatarEngine: AvatarEngine {
    public let kind: AvatarEngineKind = .remoteStream
    public let displayName: String = AvatarEngineKind.remoteStream.displayName
    public let isReady: Bool = false
    public let unavailableReason: String? = "尚未接入远端 Ditto 数字人服务。"

    public init() {}

    public func makeStageView(context: AvatarStageRenderContext) -> AnyView {
        AnyView(
            UnconfiguredAvatarEngineView(
                icon: kind.systemImage,
                title: "远端数字人流未连接",
                detail: unavailableReason ?? "",
                configuredHint: context.remoteBaseURL.isEmpty
                    ? "请在数字人管理中填写服务地址与模型 ID，或切换回「原生 3D」。"
                    : "已配置地址：\(context.remoteBaseURL)",
                onTap: context.onTap
            )
        )
    }
}

private struct UnconfiguredAvatarEngineView: View {
    let icon: String
    let title: String
    let detail: String
    let configuredHint: String
    let onTap: @MainActor () -> Void

    var body: some View {
        VStack(spacing: Theme.Space.sm) {
            Image(systemName: icon)
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(Theme.accent)
            Text(title)
                .font(.headline)
                .foregroundStyle(Theme.textPrimary)
            Text(detail)
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
            Text(configuredHint)
                .font(.caption2)
                .foregroundStyle(Theme.textTertiary)
                .multilineTextAlignment(.center)
        }
        .padding(Theme.Space.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { onTap() }
    }
}
