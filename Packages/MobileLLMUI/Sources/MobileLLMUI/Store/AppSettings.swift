// SPDX-License-Identifier: MIT

import Foundation
import Observation
import AppRuntime
import LLMCore
#if os(iOS)
import UIKit
#endif
import AgentRuntime

public enum ImageGenerationBackendKind: String, Codable, Sendable, CaseIterable {
    case mcp
    case cloudModel
}

public enum ImageGenerationCloudProtocol: String, Codable, Sendable, CaseIterable {
    case imagesAPI
    case chatAPI
}

/// Thread-safe configuration mirror for `LoggingEngine` that can be read across concurrency boundaries.
public final class LoggingConfiguration: @unchecked Sendable {
    private let lock = NSLock()
    private var _isEnabled: Bool
    private var _defaultModelID: String

    public init(isEnabled: Bool = false, defaultModelID: String = "local-model") {
        self._isEnabled = isEnabled
        self._defaultModelID = defaultModelID
    }

    public var isEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isEnabled
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _isEnabled = newValue
        }
    }

    public var defaultModelID: String {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _defaultModelID
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _defaultModelID = newValue
        }
    }
}

public enum CompactionModelTarget: Codable, Equatable, Hashable, Sendable {
    case followCurrent
    case shortcut(id: String)
    case online(serviceID: String)
}

/// User preferences (DESIGN §4 Settings): the default model, chat behavior, sampling, and appearance.
/// `@Observable` so SwiftUI bindings drive it directly; changes persist to `UserDefaults` as one small
/// Codable snapshot (chat data itself lives in files — DESIGN §2.4).
@MainActor
@Observable
public final class AppSettings {

    public let loggingConfig: LoggingConfiguration

    // MARK: Model
    public var defaultModelID: String {
        didSet {
            loggingConfig.defaultModelID = defaultModelID
            persist()
        }
    }
    /// Which inference engine to prefer (Auto = greenest fit; or pin MLX / llama.cpp).
    public var enginePreference: EnginePreference { didSet { persist() } }

    // MARK: Behavior
    public var systemPromptPresets: [SystemPromptPreset] { didSet { persist() } }
    public var selectedSystemPromptID: String { didSet { persist() } }
    /// Backward-compatible accessor for the currently active system prompt text.
    public var systemPrompt: String {
        get { effectiveSystemPrompt(id: selectedSystemPromptID) }
        set { updateSelectedSystemPrompt(newValue) }
    }

    // MARK: - System Prompt Presets Management

    public func effectiveSystemPrompt(id: String?) -> String {
        if let id, let preset = systemPromptPresets.first(where: { $0.id == id }) {
            return preset.prompt
        }
        if let current = systemPromptPresets.first(where: { $0.id == selectedSystemPromptID }) {
            return current.prompt
        }
        return SystemPrompt.standard
    }

    public func preset(for id: String?) -> SystemPromptPreset? {
        guard let id else { return nil }
        return systemPromptPresets.first(where: { $0.id == id })
    }

    public var selectedSystemPromptPreset: SystemPromptPreset {
        systemPromptPresets.first(where: { $0.id == selectedSystemPromptID })
            ?? systemPromptPresets.first(where: { $0.id == SystemPrompt.standardPresetID })
            ?? SystemPrompt.defaultPresets[0]
    }

    public func updateSelectedSystemPrompt(_ text: String) {
        if let index = systemPromptPresets.firstIndex(where: { $0.id == selectedSystemPromptID }) {
            systemPromptPresets[index].prompt = text
            persist()
        } else {
            let newPreset = SystemPromptPreset(name: "Custom", prompt: text)
            systemPromptPresets.append(newPreset)
            selectedSystemPromptID = newPreset.id
        }
    }

    @discardableResult
    public func addSystemPromptPreset(name: String, prompt: String) -> SystemPromptPreset {
        let preset = SystemPromptPreset(name: name, prompt: prompt, isBuiltin: false)
        systemPromptPresets.append(preset)
        persist()
        return preset
    }

    public func updateSystemPromptPreset(id: String, name: String, prompt: String) {
        if let index = systemPromptPresets.firstIndex(where: { $0.id == id }) {
            if !systemPromptPresets[index].isBuiltin {
                systemPromptPresets[index].name = name
            }
            systemPromptPresets[index].prompt = prompt
            persist()
        }
    }

    public func deleteSystemPromptPreset(id: String) {
        guard let index = systemPromptPresets.firstIndex(where: { $0.id == id }),
              !systemPromptPresets[index].isBuiltin else { return }
        systemPromptPresets.remove(at: index)
        if selectedSystemPromptID == id {
            selectedSystemPromptID = SystemPrompt.standardPresetID
        }
        persist()
    }

    public func resetPresetToStandard(id: String) {
        if let index = systemPromptPresets.firstIndex(where: { $0.id == id }) {
            systemPromptPresets[index].prompt = SystemPrompt.standard
            persist()
        }
    }

    public var thinkingDefault: Bool { didSet { persist() } }
    public var thinkingDisplay: ThinkingDisplayMode { didSet { persist() } }
    /// Let the model call on-device tools (calculator, date/time) via the agent loop. Off by default —
    /// it adds a round-trip and only some models call tools reliably.
    public var toolsEnabled: Bool { didSet { persist() } }
    /// Keep all enabled tools exposed to the model across all turns (OGAM-style),
    /// bypassing keyword-based on-demand tool routing.
    public var alwaysExposeTools: Bool { didSet { persist() } }
    /// Summarize older messages once a local-model chat nears its context limit (OGAM-style), so the prompt
    /// prefix stays stable between compactions and the KV cache keeps hitting. Off by default.
    public var autoCompactionEnabled: Bool { didSet { persist() } }
    /// Target model to perform context compaction summaries: follow active, or a specific shortcuts/online model.
    public var compactionModelTarget: CompactionModelTarget { didSet { persist() } }

    /// Checks whether the given compaction target is available (i.e. not pointing to a deleted service).
    public func isCompactionTargetAvailable(_ target: CompactionModelTarget) -> Bool {
        switch target {
        case .followCurrent:
            return true
        case .shortcut(let id):
            return shortcutsServices.contains(where: { $0.id == id })
        case .online(let serviceID):
            return onlineServices.contains(where: { $0.id == serviceID })
        }
    }

    /// Whether the currently configured compaction target is valid and exists.
    public var isCompactionTargetAvailable: Bool {
        isCompactionTargetAvailable(compactionModelTarget)
    }
    /// Dictation language as a locale identifier (`nil` = follow the system). One recognizer = one
    /// language, so code-switching users pick explicitly via the mic's long-press menu.
    public var dictationLocale: String? { didSet { persist() } }

    // MARK: Speech (TTS)
    /// Automatically speak assistant answers sentence-by-sentence while streaming.
    public var autoSpeakResponses: Bool { didSet { persist() } }
    /// Playback speed multiplier for TTS (`0.5` ... `2.0`, default `1.0`).
    public var ttsSpeechRate: Double { didSet { persist() } }
    /// Optional preferred voice identifier (`nil` = auto-detect language per sentence).
    public var ttsVoiceIdentifier: String? { didSet { persist() } }
    /// Preferred speech synthesis backend (`appleSystem`, `localMLX`, or `cloudOpenAI`).
    public var ttsEngineKind: TTSEngineKind { didSet { persist() } }
    /// Selected downloaded `LocalTTSModelVariant.id` when `ttsEngineKind == .localMLX`.
    public var localMLXModelVariantID: String? { didSet { persist() } }
    /// Preset speaker identifier for local MLX neural voices (e.g. `"default_zh"` or `"Vivian"`).
    public var localMLXVoiceID: String { didSet { persist() } }
    /// CosyVoice3 Flow Matching ODE integration steps (`6` = Fast, `8` = Balanced, `10` = Quality).
    public var localMLXFlowSteps: Int { didSet { persist() } }
    /// Comma-separated max characters for Local MLX TTS batches #1, #2, #3, #4, and #5+.
    public var localMLXBatchLimits: String { didSet { persist() } }
    /// Base URL for Cloud TTS (`/v1/audio/speech` compatible).
    public var cloudTTSBaseURL: String { didSet { persist() } }
    /// Model identifier for Cloud TTS (e.g. `tts-1`, `gpt-4o-mini-tts`, `FunAudioLLM/CosyVoice2-0.5B`).
    public var cloudTTSModel: String { didSet { persist() } }
    /// Voice identifier for Cloud TTS (e.g. `alloy`, `nova`, or provider-specific voice ID).
    public var cloudTTSVoice: String { didSet { persist() } }
    /// Comma-separated max characters for Cloud TTS batches #1, #2, #3, #4, and #5+.
    public var cloudTTSBatchLimits: String { didSet { persist() } }
    /// Voice call barge-in mode (free voice interruption vs. keyword verification / manual only).
    public var voiceBargeInMode: VoiceBargeInMode { didSet { persist() } }
    /// Comma-separated keywords required to interrupt TTS when `voiceBargeInMode == .keyword`.
    /// Empty string disables automatic voice barge-in (manual tap-to-interrupt only).
    public var voiceBargeInKeywords: String { didSet { persist() } }

    public var parsedVoiceBargeInKeywords: [String] {
        VoiceBargeInKeywordMatcher.parseKeywords(voiceBargeInKeywords)
    }
    /// Whether interactive live subtitles are shown during voice calls.
    public var showVoiceSubtitles: Bool { didSet { persist() } }
    /// Whether voice call subtitles automatically scroll to follow live speech/generation.
    public var autoFollowVoiceSubtitles: Bool { didSet { persist() } }

    // MARK: Digital Human Avatar
    /// Visual stage shown inside `VoiceChatView` (`.orb` vs `.avatar`).
    public var avatarPresentationMode: AvatarPresentationMode { didSet { persist() } }
    /// Pluggable rendering backend (`.builtin3D`, `.localLipSync`, `.remoteStream`).
    public var avatarEngineKind: AvatarEngineKind { didSet { persist() } }
    /// Active avatar profile ID persisted across launches.
    public var selectedAvatarProfileID: String { didSet { persist() } }
    /// Endpoint base URL for future remote streaming/API avatar backends.
    public var remoteAvatarBaseURL: String { didSet { persist() } }
    /// Model or character identifier for remote avatar APIs.
    public var remoteAvatarModelID: String { didSet { persist() } }
    /// Local CoreML / MLX model path slot for future on-device lip-sync backends.
    public var localLipSyncModelPath: String { didSet { persist() } }

    public nonisolated static let cloudTTSKeychainServiceID = "mobilellm.cloud-tts"
    public nonisolated static let remoteAvatarKeychainServiceID = "mobilellm.remote-avatar"
    /// Remote MCP servers whose tools join the agent's tool set when tools are on. Bearer tokens are kept
    /// in the Keychain, not this snapshot (A2.9) — the didSet reconciles them on every change.
    public var mcpServers: [MCPServer] {
        didSet {
            if !loading { syncMCPTokens(old: oldValue) }
            persist()
        }
    }
    /// Which built-in tools the user deselected (raw `ToolID` values). Stored as the *disabled* set so
    /// existing choices survive upgrades; the privacy-sensitive tools (calendar / reminders / location)
    /// start deselected until the user opts in.
    public var disabledBuiltInTools: Set<String> { didSet { persist() } }
    /// Web-search engine priority — the first that returns results wins, the rest are fall-through. At least
    /// one is kept while `web_search` is on (the UI enforces it); an empty list falls back to both.
    public var searchEngines: [SearchEngine] { didSet { persist() } }
    /// Where `web_search` gets its results. nil = the built-in engines above. Otherwise the id of an
    /// online service that searches server-side: the query leaves the device for that service, so it
    /// goes through the agent runtime's data-egress approval like any other online call.
    public var webSearchOnlineServiceID: String? { didSet { persist() } }

    /// Where `generate_image` runs: `.mcp` (via `mcpname.tool_name`) or `.cloudModel` (via an online service).
    public var imageGenBackendKind: ImageGenerationBackendKind { didSet { persist() } }
    /// Configured MCP tool in `mcpname.tool_name` format (matches MCP server display name).
    public var imageGenMCPTool: String { didSet { persist() } }
    /// Selected online service id when `imageGenBackendKind == .cloudModel`.
    public var imageGenOnlineServiceID: String? { didSet { persist() } }
    /// Wire protocol used by the selected cloud image generation service.
    public var imageGenCloudProtocol: ImageGenerationCloudProtocol { didSet { persist() } }

    // MARK: Download & Mirror
    /// Selected online service id for the `vision_analysis` tool, or nil when using on-device extraction.
    public var visionOnlineServiceID: String? { didSet { persist() } }

    /// Whether to use domestic mirror (hf-mirror.com) for Hugging Face downloads and community queries.
    public var useHuggingFaceMirror: Bool {
        didSet {
            UserDefaults.standard.set(useHuggingFaceMirror, forKey: HuggingFaceEndpoint.userDefaultsKey)
            persist()
        }
    }

    /// nil retains public search engines/direct page reads. A selected account stays selected if
    /// removed or made unavailable, so an in-flight or future request cannot silently change service.
    public var deepSeekWebServiceID: String? { didSet { persist() } }
    public private(set) var sandboxConnection: OpenSandboxConnection? { didSet { persist(); notifySandboxChange() } }
    public var sandboxEnabled: Bool { didSet { persist(); notifySandboxChange() } }
    @ObservationIgnored public var onSandboxConfigurationChanged: (@MainActor () -> Void)?
    @ObservationIgnored private var sandboxSessionKey: String?

    public func configureSandbox(_ connection: OpenSandboxConnection, apiKey: String) throws {
        guard !apiKey.isEmpty, apiKey.utf8.count <= 4096 else { throw OpenSandboxError.invalidConfiguration }
        try keychain?.save(apiKey, account: "sandbox." + connection.id.uuidString)
        if let old = sandboxConnection, old.id != connection.id { try keychain?.delete(account: "sandbox." + old.id.uuidString) }
        sandboxSessionKey = apiKey
        sandboxConnection = connection
        sandboxEnabled = true
    }

    public func sandboxAPIKey() throws -> String? {
        guard let connection = sandboxConnection else { return nil }
        return try sandboxSessionKey ?? keychain?.readString(account: "sandbox." + connection.id.uuidString)
    }

    public func disconnectSandbox() throws {
        if let connection = sandboxConnection { try keychain?.delete(account: "sandbox." + connection.id.uuidString) }
        sandboxSessionKey = nil; sandboxEnabled = false; sandboxConnection = nil
    }

    private func notifySandboxChange() { if !loading { onSandboxConfigurationChanged?() } }

    // MARK: Online models
    /// Configured OpenAI-compatible services. Each keeps its own base URL / model id / Keychain key,
    /// and at most one is enabled at a time (the active online model).
    public private(set) var onlineServices: [OnlineService] {
        didSet { persist() }
    }

    /// The service currently armed as the online model, or nil when none is enabled with a model id.
    public var onlineActiveService: OnlineService? {
        onlineServices.first { $0.isEnabled && !modelID(of: $0).isEmpty }
    }

    /// Stable service id of the active online model (nil = online off).
    public var onlineServiceID: String? { onlineActiveService?.id }

    /// Model identifier of the active online service (nil = online off or no model id configured).
    public var onlineModelID: String? {
        onlineActiveService.map(modelID(of:)).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Legacy single-service accessor: the FIRST configured service (the one the Mac-local config and
    /// test env seed). Kept so existing call sites, seeding, and tests keep working unchanged.
    public var openAIBaseURL: String {
        get { onlineServices.first?.baseURL ?? OpenAIServiceConfiguration.defaultBaseURL }
        set {
            ensureDefaultService()
            onlineServices[0].baseURL = OpenAIServiceConfiguration.normalizedBaseURL(newValue)
                ?? OpenAIServiceConfiguration.defaultBaseURL
        }
    }

    public var openAIModelID: String? {
        get { onlineServices.first?.modelID }
        set {
            ensureDefaultService()
            onlineServices[0].modelID = newValue
        }
    }

    /// Whether ANY online service is armed (legacy single-service toggle semantics).
    public var openAIOnlineEnabled: Bool {
        get { onlineServices.contains { $0.isEnabled } }
        set {
            if newValue {
                ensureDefaultService()
                setOnlineServiceEnabled(id: OnlineService.defaultID, enabled: true)
            } else {
                onlineServices = onlineServices.map { $0.withEnabled(false) }
            }
        }
    }

    // MARK: Shortcuts models
    /// Configured Shortcuts automation services. Each maps a display name to a shortcut in iOS Shortcuts app.
    public private(set) var shortcutsServices: [ShortcutsService] {
        didSet { persist() }
    }

    /// The currently active shortcuts service, or nil if none is enabled.
    public var shortcutsActiveService: ShortcutsService? {
        shortcutsServices.first { $0.isEnabled }
    }

    /// Backwards compatibility accessors.
    public var shortcutsModelActive: Bool { shortcutsActiveService != nil }
    public var shortcutsModelName: String { shortcutsActiveService?.name ?? "" }
    public var shortcutsShortcutName: String { shortcutsActiveService?.shortcutName ?? "" }

    /// Sets which shortcuts service is enabled (at most one enabled at a time).
    public func setShortcutsServiceEnabled(id: String, enabled: Bool) {
        shortcutsServices = shortcutsServices.map {
            if $0.id == id {
                return $0.withEnabled(enabled)
            } else if enabled {
                return $0.withEnabled(false)
            } else {
                return $0
            }
        }
    }

    /// Disables all shortcuts services (e.g. when picking an on-device or online model).
    public func disableAllShortcutsServices() {
        shortcutsServices = shortcutsServices.map { $0.withEnabled(false) }
    }

    /// Add or replace one shortcuts service.
    public func upsertShortcutsService(_ service: ShortcutsService) {
        var updated = shortcutsServices
        if let idx = updated.firstIndex(where: { $0.id == service.id }) {
            updated[idx] = service
        } else {
            updated.append(service)
        }
        shortcutsServices = updated
    }

    /// Remove a shortcuts service.
    public func removeShortcutsService(id: String) {
        shortcutsServices.removeAll { $0.id == id }
    }

    /// Add or replace one service. Enabling it disables every other service (single active online model).
    public func upsertOnlineService(_ service: OnlineService) {
        var normalized = service
        if normalized.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            normalized.name = Self.displayName(for: normalized.baseURL)
        }
        normalized.baseURL = OpenAIServiceConfiguration.normalizedBaseURL(normalized.baseURL)
            ?? OpenAIServiceConfiguration.defaultBaseURL
        var updated = onlineServices
        if let index = updated.firstIndex(where: { $0.id == normalized.id }) {
            updated[index] = normalized
        } else {
            updated.append(normalized)
        }
        if normalized.isEnabled {
            updated = updated.map { $0.id == normalized.id ? $0 : $0.withEnabled(false) }
        }
        onlineServices = updated
    }

    /// Enable/disable one service; enabling deactivates the others.
    public func setOnlineServiceEnabled(id: String, enabled: Bool) {
        guard let index = onlineServices.firstIndex(where: { $0.id == id }) else { return }
        if enabled {
            onlineServices = onlineServices.enumerated().map { offset, service in
                service.withEnabled(offset == index)
            }
        } else {
            onlineServices[index] = onlineServices[index].withEnabled(false)
        }
    }

    /// Remove a service (the caller also deletes its Keychain key).
    public func removeOnlineService(id: String) {
        onlineServices.removeAll { $0.id == id }
        // A deleted service must not leave web search pointing at nothing; revert visibly to built-in.
        if webSearchOnlineServiceID == id { webSearchOnlineServiceID = nil }
        if imageGenOnlineServiceID == id { imageGenOnlineServiceID = nil }
        if visionOnlineServiceID == id { visionOnlineServiceID = nil }
    }

    private func modelID(of service: OnlineService) -> String {
        service.modelID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func ensureDefaultService() {
        guard !onlineServices.contains(where: { $0.id == OnlineService.defaultID }) else { return }
        onlineServices.insert(
            OnlineService(
                id: OnlineService.defaultID,
                name: "OpenAI",
                baseURL: OpenAIServiceConfiguration.defaultBaseURL
            ),
            at: 0
        )
    }

    private static func displayName(for baseURL: String) -> String {
        URL(string: baseURL)?.host ?? "Online service"
    }

    // MARK: Sampling
    public var temperature: Double { didSet { persist() } }
    public var topP: Double { didSet { persist() } }
    public var topK: Int { didSet { persist() } }
    public var repetitionPenalty: Double { didSet { persist() } }
    public var maxTokens: Int { didSet { persist() } }
    /// Output-token budget for ONLINE runs (independent of the local `maxTokens`). 0 = auto: the
    /// wire limit is omitted so the service uses the selected model's own default/maximum.
    public var onlineMaxTokens: Int { didSet { persist() } }
    public var contextLength: Int { didSet { persist() } }
    /// Context window for ONLINE services. Device RAM isn't the binding constraint (the service owns
    /// the KV cache), so this is independent of `contextLength` and defaults to a larger window.
    public var onlineContextLength: Int { didSet { persist() } }
    /// KV-cache quantization width; 0 = unquantized (advanced).
    public var kvBits: Int { didSet { persist() } }
    /// Speculative decoding mode (.off = standard autoregressive, .promptLookup, .mtp).
    public var speculativeMode: SpeculativeMode { didSet { persist() } }
    /// Maximum tokens allowed inside `<think>` before forcing `</think>` closure; `0` = auto-bounded only by maxTokens.
    public var thinkingBudget: Int { didSet { persist() } }
    /// Prefill batch size (`n_batch` and `n_ubatch` in llama.cpp).
    public var prefillBatchSize: Int { didSet { persist() } }

    // MARK: iOS 26 background continuation

    /// Explicit opt-in for continued background processing (spec §19.2). Defaults OFF: ordinary
    /// open-ended chat runs are never submitted by default, and even with this on, only eligible
    /// finite runs with a truthful bounded progress model may be submitted.
    public var continuedProcessingEnabled: Bool { didSet { persist() } }

    /// Explicit opt-in for recording local model request and response logs. Defaults OFF.
    public var localModelLoggingEnabled: Bool {
        didSet {
            loggingConfig.isEnabled = localModelLoggingEnabled
            persist()
        }
    }

    // MARK: Appearance
    public var appearance: AppearanceMode { didSet { persist() } }

    /// Keep the screen awake while the app is in the foreground (iOS only).
    /// Whether quick notification assistant with text input is enabled.
    public var quickNotificationEnabled: Bool {
        didSet {
            persist()
            if quickNotificationEnabled {
                Task { _ = await QuickNotificationCoordinator.requestAuthorization() }
            } else {
                QuickNotificationCoordinator.dismissNotification()
            }
        }
    }
    /// Whether picture-in-picture floating window is enabled (iOS only).
    public var pipWindowEnabled: Bool { didSet { persist() } }
    /// Whether KV snapshot checkpoints on disk are enabled for edit-resend caching.
    public var kvCheckpointsEnabled: Bool { didSet { persist() } }

    public var keepScreenAwake: Bool {
        didSet {
            applyIdleTimer()
            persist()
        }
    }

    public var isDownloadingProvider: (@MainActor () -> Bool)?

    /// Synchronize the iOS idle timer with the user preference and active background tasks.
    /// Pass `forceRefresh: true` after system UI (camera, Control Center, lock screen) may have
    /// invalidated SpringBoard's idle-timer assertion while leaving UIKit's cached flag `true`.
    public func applyIdleTimer(isDownloading: Bool? = nil, forceRefresh: Bool = false) {
        #if os(iOS)
        let downloading = isDownloading ?? (isDownloadingProvider?() ?? false)
        let target = keepScreenAwake || downloading
        if forceRefresh && target && UIApplication.shared.isIdleTimerDisabled {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        UIApplication.shared.isIdleTimerDisabled = target
        NSLog("[IdleTimer] applyIdleTimer keepScreenAwake=%@ downloading=%@ force=%@ -> isIdleTimerDisabled=%@",
              keepScreenAwake ? "true" : "false",
              downloading ? "true" : "false",
              forceRefresh ? "true" : "false",
              target ? "true" : "false")
        #endif
    }

    public static let storageKey = AppConfigurationKeys.settingsStorageKey
    private let defaults: UserDefaults
    private let key = AppSettings.storageKey
    private let fallbackDefaultModelID: String
    /// Suppresses `persist()` during the initial load so `didSet` doesn't re-write while decoding.
    private var loading = true
    /// Where MCP bearer tokens live (A2.9). Optional so tests can opt out; nil = tokens simply aren't
    /// persisted (they still work in memory for the session).
    private let keychain: KeychainBox?

    /// Default Keychain scope for MCP bearer tokens: reverse-DNS, stored this-device-only + off-backup.
    public nonisolated static var defaultKeychainService: String { "\(Bundle.main.bundleIdentifier ?? "mobileLLM").mcp" }

    public init(defaults: UserDefaults = .standard,
                fallbackDefaultModelID: String = "bonsai-8b",
                keychain: KeychainBox? = KeychainBox(service: AppSettings.defaultKeychainService)) {
        self.defaults = defaults
        self.keychain = keychain
        self.fallbackDefaultModelID = fallbackDefaultModelID
        var outputBudgetMigrated = false
        let snap = Self.loadSnapshot(from: defaults, key: key)
        let initialModelID = snap?.defaultModelID ?? fallbackDefaultModelID
        let initialLoggingEnabled = snap?.localModelLoggingEnabled ?? false
        self.loggingConfig = LoggingConfiguration(isEnabled: initialLoggingEnabled, defaultModelID: initialModelID)
        defaultModelID = initialModelID
        enginePreference = snap?.enginePreference ?? .auto
        // The stock prompt arrived after v1 shipped with no prompt at all, so seed it once into installs
        // that predate it. `systemPromptSeeded` is what makes that a migration and not a bug: without it,
        // "" is indistinguishable from "the user cleared it on purpose" and every launch would undo them.
        var loadedPresets = snap?.systemPromptPresets ?? []
        var loadedSelectedID = snap?.selectedSystemPromptID ?? SystemPrompt.standardPresetID

        if !loadedPresets.contains(where: { $0.id == SystemPrompt.standardPresetID }) {
            loadedPresets.insert(SystemPrompt.defaultPresets[0], at: 0)
        }

        if snap?.systemPromptPresets == nil, let snap {
            let legacyPrompt = (snap.systemPromptSeeded != true && snap.systemPrompt.isEmpty)
                ? SystemPrompt.standard : snap.systemPrompt
            if !SystemPrompt.isStandard(legacyPrompt) {
                let custom = SystemPromptPreset(name: "Custom Prompt", prompt: legacyPrompt, isBuiltin: false)
                loadedPresets.append(custom)
                loadedSelectedID = custom.id
            } else {
                loadedSelectedID = SystemPrompt.standardPresetID
            }
        }

        if !loadedPresets.contains(where: { $0.id == loadedSelectedID }) {
            loadedSelectedID = SystemPrompt.standardPresetID
        }

        self.systemPromptPresets = loadedPresets
        self.selectedSystemPromptID = loadedSelectedID
        thinkingDefault = snap?.thinkingDefault ?? true
        thinkingDisplay = snap?.thinkingDisplay ?? .autoCollapse
        toolsEnabled = snap?.toolsEnabled ?? false
        alwaysExposeTools = snap?.alwaysExposeTools ?? false
        autoCompactionEnabled = snap?.autoCompactionEnabled ?? false
        compactionModelTarget = snap?.compactionModelTarget ?? .followCurrent
        dictationLocale = snap?.dictationLocale ?? nil
        autoSpeakResponses = snap?.autoSpeakResponses ?? false
        ttsSpeechRate = snap?.ttsSpeechRate ?? 1.0
        ttsVoiceIdentifier = snap?.ttsVoiceIdentifier ?? nil
        ttsEngineKind = snap?.ttsEngineKind ?? .appleSystem
        localMLXModelVariantID = snap?.localMLXModelVariantID
        localMLXVoiceID = snap?.localMLXVoiceID ?? LocalTTSModelCatalog.defaultVoiceID
        localMLXFlowSteps = Self.normalizedLocalMLXFlowSteps(snap?.localMLXFlowSteps ?? 6)
        localMLXBatchLimits = snap?.localMLXBatchLimits ?? Self.defaultLocalMLXBatchLimitsString
        cloudTTSBaseURL = snap?.cloudTTSBaseURL ?? "https://api.openai.com/v1"
        cloudTTSModel = snap?.cloudTTSModel ?? "tts-1"
        cloudTTSVoice = snap?.cloudTTSVoice ?? "alloy"
        cloudTTSBatchLimits = snap?.cloudTTSBatchLimits ?? Self.defaultLocalMLXBatchLimitsString
        voiceBargeInMode = snap?.voiceBargeInMode ?? .free
        voiceBargeInKeywords = snap?.voiceBargeInKeywords ?? ""
        showVoiceSubtitles = snap?.showVoiceSubtitles ?? snap?.voiceSubtitlesEnabled ?? true
        autoFollowVoiceSubtitles = snap?.autoFollowVoiceSubtitles ?? true
        avatarPresentationMode = snap?.avatarPresentationMode ?? .orb
        avatarEngineKind = snap?.avatarEngineKind ?? .builtin3D
        selectedAvatarProfileID = snap?.selectedAvatarProfileID ?? AvatarProfile.builtinDefaultID
        remoteAvatarBaseURL = snap?.remoteAvatarBaseURL ?? ""
        remoteAvatarModelID = snap?.remoteAvatarModelID ?? ""
        localLipSyncModelPath = snap?.localLipSyncModelPath ?? ""
        let (servers, migrated) = Self.loadMCPServers(from: snap, keychain: keychain)
        mcpServers = servers
        // Absent in pre-D2 snapshots → the default disabled set (privacy tools off), matching
        // `BuiltInToolConfig.defaultEnabled`, so an upgraded install behaves exactly like a fresh one.
        var loadedDisabledTools = snap?.disabledBuiltInTools ?? Self.defaultDisabledBuiltInTools
        var visionToolDefaultMigrated = false
        if snap?.disabledBuiltInTools != nil, snap?.visionToolDefaultApplied != true {
            loadedDisabledTools.insert(ToolID.visionAnalysis.rawValue)
            visionToolDefaultMigrated = true
        }
        var avatarExpressionToolDefaultMigrated = false
        if snap?.disabledBuiltInTools != nil, snap?.avatarExpressionToolDefaultApplied != true {
            loadedDisabledTools.insert(ToolID.setAvatarExpression.rawValue)
            avatarExpressionToolDefaultMigrated = true
        }
        disabledBuiltInTools = loadedDisabledTools
        var loadedEngines = snap?.searchEngines
            ?? [.duckduckgo, .bing, .brave, .yahoo, .marginalia]
        // Upgrade: installs that predate the Brave fallback kept the legacy two-engine default. Adding
        // Brave matches the fresh-install default and keeps the executor engine list and the run
        // ceiling in lockstep (the plan must never name a fallback the ceiling did not grant).
        if loadedEngines == [.duckduckgo, .bing] {
            loadedEngines = [.duckduckgo, .bing, .brave]
        }
        searchEngines = loadedEngines
        webSearchOnlineServiceID = snap?.webSearchOnlineServiceID
        imageGenBackendKind = snap?.imageGenBackendKind ?? .mcp
        imageGenMCPTool = snap?.imageGenMCPTool ?? ""
        imageGenOnlineServiceID = snap?.imageGenOnlineServiceID
        imageGenCloudProtocol = snap?.imageGenCloudProtocol ?? .imagesAPI
        visionOnlineServiceID = snap?.visionOnlineServiceID
        deepSeekWebServiceID = snap?.deepSeekWebServiceID
        sandboxConnection = snap?.sandboxConnection
        sandboxEnabled = snap?.sandboxEnabled ?? false
        if let services = snap?.onlineServices, !services.isEmpty {
            onlineServices = services
        } else if snap?.openAIBaseURL != nil || snap?.openAIModelID != nil
                    || snap?.openAIOnlineEnabled == true
        {
            // Single-service era migration: keep the default id so the already-stored Keychain key
            // (account "responses-api-key") keeps working without re-entry.
            onlineServices = [
                OnlineService(
                    id: OnlineService.defaultID,
                    name: "OpenAI",
                    baseURL: snap?.openAIBaseURL
                        .flatMap(OpenAIServiceConfiguration.normalizedBaseURL)
                        ?? OpenAIServiceConfiguration.defaultBaseURL,
                    modelID: snap?.openAIModelID,
                    isEnabled: snap?.openAIOnlineEnabled ?? false
                ),
            ]
        } else {
            onlineServices = []
        }
        if let services = snap?.shortcutsServices, !services.isEmpty {
            shortcutsServices = services
        } else if let legacyName = snap?.shortcutsModelName, let legacyShortcut = snap?.shortcutsShortcutName {
            shortcutsServices = [
                ShortcutsService(name: legacyName, shortcutName: legacyShortcut, isEnabled: snap?.shortcutsModelActive ?? false)
            ]
        } else {
            shortcutsServices = [
                ShortcutsService(name: "豆包", shortcutName: "发消息问豆包", isEnabled: false)
            ]
        }
        temperature = snap?.temperature ?? 0.7
        topP = snap?.topP ?? 0.95
        topK = snap?.topK ?? 20
        repetitionPenalty = snap?.repetitionPenalty ?? 1.05
        maxTokens = snap?.maxTokens ?? 1024
        // 0 = auto: omit the wire limit so the online service uses the model's own default/maximum.
        // The pre-auto builds persisted 4096 as the only possible value (no UI exposed it), so a
        // snapshot without the one-time migration marker converts 4096 to auto. Once the marker is
        // written, an explicit 4096 chosen in the new UI is a real user setting and survives.
        let storedOnlineMax = snap?.onlineMaxTokens
        if snap?.onlineMaxTokensAutoMigrated == true {
            onlineMaxTokens = storedOnlineMax ?? 0
        } else {
            onlineMaxTokens = storedOnlineMax == nil ? 0 : (storedOnlineMax == 4096 ? 0 : storedOnlineMax!)
            outputBudgetMigrated = storedOnlineMax == 4096
        }
        contextLength = snap?.contextLength ?? 8192
        onlineContextLength = snap?.onlineContextLength ?? 32_768
        kvBits = snap?.kvBits ?? 8
        speculativeMode = snap?.speculativeMode ?? .off
        thinkingBudget = snap?.thinkingBudget ?? 512
        prefillBatchSize = snap?.prefillBatchSize ?? 512
        continuedProcessingEnabled = snap?.continuedProcessingEnabled ?? false
        localModelLoggingEnabled = snap?.localModelLoggingEnabled ?? false
        appearance = snap?.appearance ?? .system
        keepScreenAwake = snap?.keepScreenAwake ?? false
        quickNotificationEnabled = snap?.quickNotificationEnabled ?? false
        pipWindowEnabled = snap?.pipWindowEnabled ?? false
        kvCheckpointsEnabled = snap?.kvCheckpointsEnabled ?? false
        let initialMirror = snap?.useHuggingFaceMirror ?? (UserDefaults.standard.object(forKey: HuggingFaceEndpoint.userDefaultsKey) as? Bool ?? true)
        useHuggingFaceMirror = initialMirror
        UserDefaults.standard.set(initialMirror, forKey: HuggingFaceEndpoint.userDefaultsKey)
        loading = false
        applyIdleTimer()
        // First launch after an update: any plaintext token was just moved into the Keychain — re-persist
        // now so the scrubbed snapshot (no plaintext) replaces the one still on disk. The same pass
        // stamps the output-budget migration marker so a later explicit 4096 is never re-migrated.
        if migrated || outputBudgetMigrated || visionToolDefaultMigrated || avatarExpressionToolDefaultMigrated { persist() }
    }

    /// Decode the persisted MCP servers, moving any legacy plaintext token into the Keychain and hydrating
    /// marked servers' tokens back from it. Returns whether a plaintext token was migrated (→ re-persist).
    private static func loadMCPServers(from snap: Snapshot?, keychain: KeychainBox?) -> (servers: [MCPServer], migrated: Bool) {
        let markers = snap?.mcpTokenMarkers ?? []
        var migrated = false
        let servers = (snap?.mcpServers ?? []).map { server -> MCPServer in
            var s = server
            if let plaintext = server.token, !plaintext.isEmpty {
                // Legacy: the token rode along in UserDefaults. Move it to the Keychain — and only mark it
                // migrated when the save actually LANDED; scrubbing the plaintext on a failed save would
                // destroy the only copy of the secret.
                if let keychain, (try? keychain.save(plaintext, account: server.id)) != nil {
                    migrated = true
                }
            } else if markers.contains(server.id), let keychain {
                s.token = (try? keychain.readString(account: server.id)) ?? nil
            }
            return s
        }
        return (servers, migrated)
    }

    /// Reconcile the Keychain with the current server list: store each server's token, and delete tokens
    /// for servers that were removed. Runs only after the initial load (guarded in the didSet).
    private func syncMCPTokens(old: [MCPServer]) {
        guard let keychain else { return }
        let currentIDs = Set(mcpServers.map(\.id))
        for server in old where !currentIDs.contains(server.id) {
            try? keychain.delete(account: server.id)   // removed → drop its secret
        }
        for server in mcpServers {
            if let token = server.token, !token.isEmpty {
                try? keychain.save(token, account: server.id)
            } else {
                try? keychain.delete(account: server.id)
            }
        }
    }

    /// Build the engine `Sampling` from the current settings + a per-turn thinking override.
    ///
    /// `contextLength` is a *request*: pass the model in and it's clamped to what that model was actually
    /// trained for, since asking a 4K checkpoint for 32K doesn't extend it, it degrades it. (Live case:
    /// Explore models, where the global setting has no idea what it's aimed at.)
    public func sampling(thinking: Bool, model: LLMModel? = nil) -> Sampling {
        Sampling(temperature: temperature, topP: topP, topK: topK,
                 repetitionPenalty: repetitionPenalty, maxTokens: maxTokens, thinking: thinking,
                 contextTokenCap: effectiveContext(for: model), kvBits: kvBits,
                 speculativeMode: speculativeMode,
                 thinkingBudget: thinkingBudget,
                 prefillBatchSize: prefillBatchSize,
                 kvCheckpointsEnabled: kvCheckpointsEnabled)
    }

    /// The context the engine really gets for a model — the setting, clamped by the model's native ceiling.
    public func effectiveContext(for model: LLMModel?) -> Int {
        guard let model else { return contextLength }
        return ContextPolicy.effective(requested: contextLength, model: model)
    }

    // MARK: - Built-in tool config

    /// The built-in tools OFF on a fresh install / in a pre-D2 snapshot: everything NOT in the config's
    /// default-enabled set — i.e. the privacy-sensitive calendar / reminders / location tools. Derived from
    /// `BuiltInToolConfig.defaultEnabled` so the two never drift.
    public static let defaultDisabledBuiltInTools: Set<String> =
        Set(ToolID.allCases.map(\.rawValue))
            .subtracting(BuiltInToolConfig.defaultEnabled.map(\.rawValue))

    /// The tool set to assemble, derived from the persisted toggles: every `ToolID` except the disabled
    /// ones, plus the chosen search-engine order (falling back to both if somehow empty). Fed to
    /// `ToolRegistry.assemble(config:…)` — the single mapping from Settings to the live registry.
    public var builtInToolConfig: BuiltInToolConfig {
        let enabled = Set(ToolID.allCases).subtracting(disabledBuiltInTools.compactMap(ToolID.init(rawValue:)))
        let engines = searchEngines.isEmpty
            ? [SearchEngine.duckduckgo, .bing, .brave, .yahoo, .marginalia]
            : searchEngines
        return BuiltInToolConfig(searchEngines: engines, enabled: enabled)
    }

    /// The online service selected as the `web_search` backend, or nil when the built-in engines are used
    /// (or the selection no longer exists). Deliberately NOT validated here: a selected-but-incomplete
    /// service must fail loudly at call time rather than silently fall back to a different third party.
    public var webSearchOnlineService: OnlineService? {
        guard let id = webSearchOnlineServiceID else { return nil }
        return onlineServices.first { $0.id == id }
    }

    public var imageGenOnlineService: OnlineService? {
        guard let id = imageGenOnlineServiceID else { return nil }
        return onlineServices.first { $0.id == id }
    }

    /// The online multimodal service selected as the `vision_analysis` backend, or nil when on-device
    /// file/image extraction is used.
    public var visionOnlineService: OnlineService? {
        guard let id = visionOnlineServiceID else { return nil }
        return onlineServices.first { $0.id == id }
    }

    /// True when both the Tools master switch and the `vision_analysis` built-in switch are enabled.
    public var isVisionToolEnabled: Bool {
        toolsEnabled && !disabledBuiltInTools.contains(ToolID.visionAnalysis.rawValue)
    }

    /// True when the `vision_analysis` tool is enabled and bound to an existing online multimodal service.
    public var hasConfiguredCloudVisionTool: Bool {
        isVisionToolEnabled && visionOnlineService != nil
    }

    /// Whether the model may use what it remembers about the user — the one gate the prompt injector, the
    /// memory screen, and the tools all read, written by both the Manage-tools "Memory" switch and the
    /// Memory screen's own. Keyed on `recall` because reading memory is what it authorizes: the
    /// system-prompt block IS an automatic recall, so a user who switched memory off must not keep getting
    /// it silently by another route.
    ///
    /// Deliberately NOT gated on `toolsEnabled` — the block calls nothing, so facts still reach a model
    /// given no tools. The Memory screen carries the same switch because it is the natural place to review
    /// and control the facts independently of tool calling.
    ///
    /// The setter moves `remember` with `recall`, matching the Manage-tools row (one feature, one switch):
    /// leaving `remember` on while memory is off would keep writing notes the model can never read.
    public var memoryEnabled: Bool {
        get { !disabledBuiltInTools.contains(ToolID.recall.rawValue) }
        set {
            var disabled = disabledBuiltInTools
            for id in [ToolID.remember, ToolID.recall] {
                if newValue { disabled.remove(id.rawValue) } else { disabled.insert(id.rawValue) }
            }
            disabledBuiltInTools = disabled
        }
    }

    // MARK: - Persistence

    private struct Snapshot: Codable {
        var defaultModelID: String
        /// Optional so an older persisted snapshot (pre-engine-picker) still decodes; defaults to `.auto`.
        var enginePreference: EnginePreference?
        var systemPrompt: String
        /// One-time marker that the stock prompt has been offered; absent in pre-v1.1 snapshots.
        var systemPromptSeeded: Bool? = true
        var systemPromptPresets: [SystemPromptPreset]? = nil
        var selectedSystemPromptID: String? = nil
        var thinkingDefault: Bool
        var thinkingDisplay: ThinkingDisplayMode
        var toolsEnabled: Bool? = false   // optional → old snapshots decode
        var alwaysExposeTools: Bool? = false
        var autoCompactionEnabled: Bool? = false
        var compactionModelTarget: CompactionModelTarget? = .followCurrent
        var dictationLocale: String? = nil
        var autoSpeakResponses: Bool? = false
        var ttsSpeechRate: Double? = 1.0
        var ttsVoiceIdentifier: String? = nil
        var ttsEngineKind: TTSEngineKind? = .appleSystem
        var localMLXModelVariantID: String? = nil
        var localMLXVoiceID: String? = nil
        var localMLXFlowSteps: Int? = nil
        var localMLXBatchLimits: String? = nil
        var cloudTTSBaseURL: String? = nil
        var cloudTTSModel: String? = nil
        var cloudTTSVoice: String? = nil
        var cloudTTSBatchLimits: String? = nil
        var voiceBargeInMode: VoiceBargeInMode? = nil
        var voiceBargeInKeywords: String? = nil
        /// Legacy decode-only fallback for `showVoiceSubtitles`.
        var voiceSubtitlesEnabled: Bool? = nil
        var showVoiceSubtitles: Bool? = nil
        var autoFollowVoiceSubtitles: Bool? = nil
        var avatarPresentationMode: AvatarPresentationMode? = nil
        var avatarEngineKind: AvatarEngineKind? = nil
        var selectedAvatarProfileID: String? = nil
        var remoteAvatarBaseURL: String? = nil
        var remoteAvatarModelID: String? = nil
        var localLipSyncModelPath: String? = nil
        var mcpServers: [MCPServer]? = []
        /// Ids of servers whose bearer token lives in the Keychain (A2.9). Absent in pre-migration
        /// snapshots — the loader then treats any inline `token` as legacy plaintext to migrate.
        var mcpTokenMarkers: Set<String>? = []
        /// Built-in tool toggles (D2). Optional → a pre-D2 snapshot decodes and the loader supplies the
        /// defaults (privacy tools off; both search engines on).
        var disabledBuiltInTools: Set<String>? = nil
        var searchEngines: [SearchEngine]? = nil
        var webSearchOnlineServiceID: String? = nil
        var imageGenBackendKind: ImageGenerationBackendKind? = nil
        var imageGenMCPTool: String? = nil
        var imageGenOnlineServiceID: String? = nil
        var imageGenCloudProtocol: ImageGenerationCloudProtocol? = nil
        var visionOnlineServiceID: String? = nil
        var visionToolDefaultApplied: Bool? = nil
        var avatarExpressionToolDefaultApplied: Bool? = nil
        var deepSeekWebServiceID: String? = nil
        var sandboxConnection: OpenSandboxConnection? = nil
        var sandboxEnabled: Bool? = nil
        var openAIBaseURL: String? = nil
        var openAIModelID: String? = nil
        var openAIOnlineEnabled: Bool? = nil
        var onlineServices: [OnlineService]? = nil
        var shortcutsModelEnabled: Bool? = nil
        var shortcutsModelName: String? = nil
        var shortcutsShortcutName: String? = nil
        var shortcutsModelActive: Bool? = nil
        var shortcutsServices: [ShortcutsService]? = nil
        var temperature: Double
        var topP: Double
        var topK: Int
        var repetitionPenalty: Double
        var maxTokens: Int
        var onlineMaxTokens: Int? = nil
        /// One-time marker that the pre-auto 4096 default has been migrated to auto (0).
        var onlineMaxTokensAutoMigrated: Bool? = nil
        var contextLength: Int
        var onlineContextLength: Int? = nil
        var kvBits: Int
        var speculativeMode: SpeculativeMode? = nil
        var thinkingBudget: Int? = nil
        var prefillBatchSize: Int? = nil
        var continuedProcessingEnabled: Bool? = nil
        var localModelLoggingEnabled: Bool? = nil
        var appearance: AppearanceMode
        var keepScreenAwake: Bool? = false
        var quickNotificationEnabled: Bool? = false
        var pipWindowEnabled: Bool? = false
        var useHuggingFaceMirror: Bool? = nil
        var kvCheckpointsEnabled: Bool? = false
    }

    private func persist() {
        guard !loading else { return }
        // NEVER write a bearer token to UserDefaults (it rides device backups) — scrub them out and keep
        // only a marker of which servers have one. The secrets live in the Keychain (A2.9).
        let scrubbed = mcpServers.map { server -> MCPServer in var s = server; s.token = nil; return s }
        let markers = Set(mcpServers.filter { $0.token?.isEmpty == false }.map(\.id))
        let defaultService = onlineServices.first
        let snap = Snapshot(defaultModelID: defaultModelID, enginePreference: enginePreference,
                            systemPrompt: systemPrompt, systemPromptSeeded: true,
                            systemPromptPresets: systemPromptPresets,
                            selectedSystemPromptID: selectedSystemPromptID,
                            thinkingDefault: thinkingDefault, thinkingDisplay: thinkingDisplay,
                            toolsEnabled: toolsEnabled,
                            alwaysExposeTools: alwaysExposeTools,
                            autoCompactionEnabled: autoCompactionEnabled,
                            compactionModelTarget: compactionModelTarget,
                            dictationLocale: dictationLocale,
                            autoSpeakResponses: autoSpeakResponses,
                            ttsSpeechRate: ttsSpeechRate,
                            ttsVoiceIdentifier: ttsVoiceIdentifier,
                            ttsEngineKind: ttsEngineKind,
                            localMLXModelVariantID: localMLXModelVariantID,
                            localMLXVoiceID: localMLXVoiceID,
                            localMLXFlowSteps: localMLXFlowSteps,
                            localMLXBatchLimits: localMLXBatchLimits,
                            cloudTTSBaseURL: cloudTTSBaseURL,
                            cloudTTSModel: cloudTTSModel,
                            cloudTTSVoice: cloudTTSVoice,
                            cloudTTSBatchLimits: cloudTTSBatchLimits,
                            voiceBargeInMode: voiceBargeInMode,
                            voiceBargeInKeywords: voiceBargeInKeywords,
                            showVoiceSubtitles: showVoiceSubtitles,
                            autoFollowVoiceSubtitles: autoFollowVoiceSubtitles,
                            avatarPresentationMode: avatarPresentationMode,
                            avatarEngineKind: avatarEngineKind,
                            selectedAvatarProfileID: selectedAvatarProfileID,
                            remoteAvatarBaseURL: remoteAvatarBaseURL,
                            remoteAvatarModelID: remoteAvatarModelID,
                            localLipSyncModelPath: localLipSyncModelPath,
                            mcpServers: scrubbed, mcpTokenMarkers: markers,
                            disabledBuiltInTools: disabledBuiltInTools, searchEngines: searchEngines,
                            webSearchOnlineServiceID: webSearchOnlineServiceID,
                            imageGenBackendKind: imageGenBackendKind,
                            imageGenMCPTool: imageGenMCPTool,
                            imageGenOnlineServiceID: imageGenOnlineServiceID,
                            imageGenCloudProtocol: imageGenCloudProtocol,
                            visionOnlineServiceID: visionOnlineServiceID,
                            visionToolDefaultApplied: true,
                            avatarExpressionToolDefaultApplied: true,
                            deepSeekWebServiceID: deepSeekWebServiceID,
                            sandboxConnection: sandboxConnection, sandboxEnabled: sandboxEnabled,
                            openAIBaseURL: defaultService?.baseURL,
                            openAIModelID: defaultService?.modelID,
                            openAIOnlineEnabled: defaultService?.isEnabled ?? false,
                            onlineServices: onlineServices,
                            shortcutsModelEnabled: shortcutsModelActive,
                            shortcutsModelName: shortcutsModelName,
                            shortcutsShortcutName: shortcutsShortcutName,
                            shortcutsModelActive: shortcutsModelActive,
                            shortcutsServices: shortcutsServices,
                            temperature: temperature, topP: topP, topK: topK,
                            repetitionPenalty: repetitionPenalty, maxTokens: maxTokens,
                            onlineMaxTokens: onlineMaxTokens,
                            onlineMaxTokensAutoMigrated: true,
                            contextLength: contextLength, onlineContextLength: onlineContextLength,
                            kvBits: kvBits,
                            speculativeMode: speculativeMode,
                            thinkingBudget: thinkingBudget,
                            prefillBatchSize: prefillBatchSize,
                            continuedProcessingEnabled: continuedProcessingEnabled,
                            localModelLoggingEnabled: localModelLoggingEnabled,
                            appearance: appearance,
                            keepScreenAwake: keepScreenAwake,
                            quickNotificationEnabled: quickNotificationEnabled,
                            pipWindowEnabled: pipWindowEnabled,
                            useHuggingFaceMirror: useHuggingFaceMirror,
                            kvCheckpointsEnabled: kvCheckpointsEnabled)
        if let data = try? JSONEncoder().encode(snap) { defaults.set(data, forKey: key) }
    }

    private static func loadSnapshot(from defaults: UserDefaults, key: String) -> Snapshot? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Snapshot.self, from: data)
    }

    /// Restore the exact fresh-install settings and remove every MCP credential owned by this app's
    /// Keychain service. All in-memory properties are reset even if Keychain refuses deletion; that
    /// failure is thrown so the full-app erase UI can report the remaining secret truthfully.
    public func resetForDataErase() throws {
        var keychainFailure: Error?
        do {
            try keychain?.deleteAll()
        } catch {
            keychainFailure = error
        }

        loading = true
        defaultModelID = fallbackDefaultModelID
        enginePreference = .auto
        systemPromptPresets = SystemPrompt.defaultPresets
        selectedSystemPromptID = SystemPrompt.standardPresetID
        thinkingDefault = true
        thinkingDisplay = .autoCollapse
        toolsEnabled = false
        alwaysExposeTools = false
        autoCompactionEnabled = false
        compactionModelTarget = .followCurrent
        dictationLocale = nil
        ttsEngineKind = .appleSystem
        localMLXModelVariantID = nil
        localMLXVoiceID = LocalTTSModelCatalog.defaultVoiceID
        localMLXFlowSteps = 6
        localMLXBatchLimits = Self.defaultLocalMLXBatchLimitsString
        cloudTTSBatchLimits = Self.defaultLocalMLXBatchLimitsString
        voiceBargeInMode = .free
        voiceBargeInKeywords = ""
        showVoiceSubtitles = true
        autoFollowVoiceSubtitles = true
        avatarPresentationMode = .orb
        avatarEngineKind = .builtin3D
        selectedAvatarProfileID = AvatarProfile.builtinDefaultID
        remoteAvatarBaseURL = ""
        remoteAvatarModelID = ""
        localLipSyncModelPath = ""
        mcpServers = []
        onlineServices = []
        shortcutsServices = [ShortcutsService(name: "豆包", shortcutName: "发消息问豆包", isEnabled: false)]
        disabledBuiltInTools = Self.defaultDisabledBuiltInTools
        searchEngines = [.duckduckgo, .bing, .brave, .yahoo, .marginalia]
        webSearchOnlineServiceID = nil
        imageGenBackendKind = .mcp
        imageGenMCPTool = ""
        imageGenOnlineServiceID = nil
        imageGenCloudProtocol = .imagesAPI
        visionOnlineServiceID = nil
        deepSeekWebServiceID = nil
        sandboxConnection = nil; sandboxEnabled = false; sandboxSessionKey = nil
        temperature = 0.7
        topP = 0.95
        topK = 40
        repetitionPenalty = 1.05
        maxTokens = 1024
        onlineMaxTokens = 0
        contextLength = 8192
        onlineContextLength = 32_768
        kvBits = 8
        speculativeMode = .off
        thinkingBudget = 512
        prefillBatchSize = 512
        continuedProcessingEnabled = false
        localModelLoggingEnabled = false
        appearance = .system
        keepScreenAwake = false
        quickNotificationEnabled = false
        pipWindowEnabled = false
        kvCheckpointsEnabled = false
        useHuggingFaceMirror = true
        UserDefaults.standard.set(true, forKey: HuggingFaceEndpoint.userDefaultsKey)
        loading = false
        applyIdleTimer()
        defaults.removeObject(forKey: key)
        onSandboxConfigurationChanged?()

        if let keychainFailure { throw keychainFailure }
    }
}

// MARK: - Auto engine policy

public extension AppSettings {
    /// Pure Auto-policy: pick which `LLMVariant` to run for a model on this device given the engine
    /// preference. `.auto` chooses the greenest fit via the governor; ties break to the device-preferred
    /// engine — **MLX on Mac, llama.cpp on iPhone** (mmap'd weights favor the memory-tight phone) — then
    /// to the model's default quant, then to the smaller download. The explicit `.mlx` / `.llamaCpp`
    /// pin that engine's best variant, falling back to the other engine only if the model lacks it.
    ///
    /// Nonisolated + pure so it's unit-testable off the main actor; the governor call is MLX-free.
    nonisolated static func preferredVariant(for model: LLMModel, device: DeviceTier,
                                             preference: EnginePreference, context: Int) -> LLMVariant {
        var candidates: [LLMVariant]
        if let pinned = preference.pinnedEngine {
            let scoped = model.variants(for: pinned)
            candidates = scoped.isEmpty ? model.variants : scoped
        } else {
            candidates = model.variants
        }
        #if targetEnvironment(simulator)
        // MLX can't run in the simulator — never auto-pick it there when a GGUF exists (llama.cpp
        // drops to CPU and works). Activation has its own hard guard; this keeps Auto from steering
        // into it in the first place.
        let simulatorSafe = candidates.filter { $0.engine == .llamaCpp }
        if !simulatorSafe.isEmpty { candidates = simulatorSafe }
        #endif
        guard !candidates.isEmpty else { return model.defaultVariantValue }

        let tieBreakEngine: EngineKind = device.isPhone ? .llamaCpp : .mlx

        // Higher key wins: greenest fit, then the device-preferred engine, then the default quant, then
        // the smaller download (negated so smaller = larger key).
        func key(_ v: LLMVariant) -> (Int, Int, Int, Int64) {
            let fit = LLMMemoryGovernor.plan(model: model, variant: v, device: device, context: context)
            let fitRank = fit == .comfortable ? 2 : (fit.isSupported ? 1 : 0)
            let enginePref = v.engine == tieBreakEngine ? 1 : 0
            let quantPref = v.quant == model.defaultVariant ? 1 : 0
            return (fitRank, enginePref, quantPref, -v.totalOnDiskBytes)
        }
        return candidates.max { key($0) < key($1) } ?? model.defaultVariantValue
    }

    nonisolated static func normalizedLocalMLXFlowSteps(_ value: Int) -> Int {
        switch value {
        case 6, 8, 10: return value
        default: return 6
        }
    }

    nonisolated static let defaultLocalMLXBatchLimitsString = "24,28,38,55,75"
    nonisolated static let defaultLocalMLXBatchLimits = [24, 28, 38, 55, 75]

    /// Parses comma-separated character limits for Local MLX batches #1..#5+,
    /// clamping each value to 8...120 and padding missing slots cleanly.
    nonisolated static func parsedLocalMLXBatchLimits(_ raw: String) -> [Int] {
        let normalized = raw.replacingOccurrences(of: "，", with: ",")
        let parsed = normalized
            .split(separator: ",")
            .compactMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .map { min(max($0, 8), 120) }
        guard !parsed.isEmpty else {
            return defaultLocalMLXBatchLimits
        }
        if parsed.count >= 5 {
            return Array(parsed.prefix(5))
        }
        let last = parsed.last ?? 75
        return parsed + Array(repeating: last, count: 5 - parsed.count)
    }
}
