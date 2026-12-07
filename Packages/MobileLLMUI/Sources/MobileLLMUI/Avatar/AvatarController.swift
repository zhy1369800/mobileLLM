// SPDX-License-Identifier: MIT

import Foundation
import LLMCore
import Observation

/// Thread-safe box allowing 60fps SceneKit / Metal render loops to sample active micro-expressions
/// without touching SwiftUI `@Observable` properties from background render threads.
public final class AvatarExpressionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var request: AvatarExpressionRequest?

    public init() {}

    public func get() -> AvatarExpressionRequest? {
        lock.lock()
        let value = request
        lock.unlock()
        return value
    }

    public func set(_ newValue: AvatarExpressionRequest?) {
        lock.lock()
        request = newValue
        lock.unlock()
    }
}

/// Coordinates active avatar profile selection, pluggable rendering backends,
/// and transient micro-expression state driven either by UI controls or LLM tool calls.
@MainActor
@Observable
public final class AvatarController {
    public let store: AvatarStore
    public private(set) var currentExpression: AvatarExpressionRequest?

    private let settings: AppSettings
    @ObservationIgnored private let expressionBox = AvatarExpressionBox()
    @ObservationIgnored private var engines: [AvatarEngineKind: any AvatarEngine]
    @ObservationIgnored private var expressionClearTask: Task<Void, Never>?

    public init(
        store: AvatarStore,
        settings: AppSettings,
        builtin3DEngine: (any AvatarEngine)? = nil,
        localLipSyncEngine: (any AvatarEngine)? = nil,
        remoteStreamEngine: (any AvatarEngine)? = nil
    ) {
        self.store = store
        self.settings = settings
        self.engines = [
            .builtin3D: builtin3DEngine ?? Builtin3DAvatarEngine(),
            .localLipSync: localLipSyncEngine ?? UnconfiguredLocalLipSyncAvatarEngine(),
            .remoteStream: remoteStreamEngine ?? UnconfiguredRemoteStreamAvatarEngine(),
        ]
    }

    /// Registers or replaces an engine backend dynamically (for sideloaded CoreML/MLX or remote API plugins).
    public func registerEngine(_ engine: any AvatarEngine) {
        engines[engine.kind] = engine
    }

    public func engine(for kind: AvatarEngineKind) -> any AvatarEngine {
        engines[kind] ?? engines[.builtin3D] ?? UnconfiguredLocalLipSyncAvatarEngine()
    }

    public var activeEngineKind: AvatarEngineKind {
        settings.avatarEngineKind
    }

    public var activeEngine: any AvatarEngine {
        engine(for: settings.avatarEngineKind)
    }

    public var activeProfile: AvatarProfile {
        store.resolvedProfile(id: settings.selectedAvatarProfileID)
    }

    public var activeModelURL: URL? {
        store.modelURL(for: activeProfile)
    }

    public var activeThinkingVideoURL: URL? {
        store.thinkingVideoURL(for: activeProfile)
    }

    public var activePortraitURL: URL? {
        store.portraitURL(for: activeProfile)
    }

    public var activeIdleVideoURL: URL? {
        store.idleVideoURL(for: activeProfile)
    }

    public var activeExpressionLabel: String? {
        guard let currentExpression else { return nil }
        let elapsed = ProcessInfo.processInfo.systemUptime - currentExpression.issuedAt
        guard elapsed <= currentExpression.duration else { return nil }
        return currentExpression.expression.displayName
    }

    public nonisolated func currentExpressionRequest() -> AvatarExpressionRequest? {
        expressionBox.get()
    }

    public func selectProfile(_ id: String, chat: ChatStore? = nil) {
        let resolved = store.resolvedProfile(id: id)
        settings.selectedAvatarProfileID = resolved.id

        if let voiceID = resolved.preferredVoiceID, !voiceID.isEmpty {
            if ClonedVoiceProfile.isClonedVoiceID(voiceID) {
                settings.localMLXVoiceID = voiceID
            } else {
                switch settings.ttsEngineKind {
                case .localMLX:
                    settings.localMLXVoiceID = voiceID
                case .cloudOpenAI:
                    settings.cloudTTSVoice = voiceID
                case .appleSystem:
                    settings.ttsVoiceIdentifier = voiceID
                }
            }
        }

        if let skillID = resolved.preferredSkillID,
           let chat,
           chat.skillStore?.skill(id: skillID) != nil {
            chat.activateSkill(skillID)
        }
    }

    public func triggerExpression(
        _ expression: AvatarExpression,
        intensity: Float = 0.85,
        duration: TimeInterval = 3.0
    ) {
        expressionClearTask?.cancel()
        expressionClearTask = nil

        if expression == .neutral {
            currentExpression = nil
            expressionBox.set(nil)
            return
        }

        let clampedDuration = min(max(duration, 0.5), 10.0)
        let request = AvatarExpressionRequest(
            expression: expression,
            intensity: min(max(intensity, 0.1), 1.0),
            duration: clampedDuration,
            issuedAt: ProcessInfo.processInfo.systemUptime
        )
        currentExpression = request
        expressionBox.set(request)

        expressionClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(clampedDuration))
            guard !Task.isCancelled, let self else { return }
            if self.currentExpression == request {
                self.currentExpression = nil
                self.expressionBox.set(nil)
            }
        }
    }

    public func clearExpression() {
        expressionClearTask?.cancel()
        expressionClearTask = nil
        currentExpression = nil
        expressionBox.set(nil)
    }

    @discardableResult
    public func handleToolCommand(_ command: AvatarExpressionCommand) -> String {
        guard let expression = AvatarExpression(rawValue: command.expression) else {
            return "Unsupported avatar expression '\(command.expression)'."
        }
        triggerExpression(
            expression,
            intensity: Float(command.intensity),
            duration: command.duration
        )
        return "Triggered avatar expression '\(expression.rawValue)' (\(expression.displayName)) for \(String(format: "%.1f", command.duration))s."
    }
}
