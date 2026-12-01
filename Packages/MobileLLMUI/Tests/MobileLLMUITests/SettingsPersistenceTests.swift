// SPDX-License-Identifier: MIT

import XCTest
@testable import MobileLLMUI
import LLMCore
import AgentRuntime

/// Settings persistence across app versions, plus the context clamp. Both are places where a quiet
/// regression doesn't crash — it just silently changes what the user configured.
@MainActor
final class SettingsPersistenceTests: XCTestCase {

    private var defaults: UserDefaults!
    private let key = AppSettings.storageKey
    private let suite = "SettingsPersistenceTests"

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func write(_ json: String) { defaults.set(Data(json.utf8), forKey: key) }

    func testSandboxSettingsPersistOnlyNonsecretIdentityAndRequireExplicitEnablement() throws {
        let settings = AppSettings(defaults: defaults, keychain: nil)
        XCTAssertFalse(settings.sandboxEnabled)
        let connection = try OpenSandboxConnection(id: UUID(), endpoint: URL(string: "http://127.0.0.1:18281")!,
            image: "sha256:test", capabilities: [.workspaceFiles, .codeExecution])
        var changes = 0
        settings.onSandboxConfigurationChanged = { changes += 1 }
        try settings.configureSandbox(connection, apiKey: "sandbox-test-private-key")
        XCTAssertTrue(settings.sandboxEnabled)
        XCTAssertEqual(try settings.sandboxAPIKey(), "sandbox-test-private-key")
        XCTAssertFalse(String(decoding: try XCTUnwrap(defaults.data(forKey: key)), as: UTF8.self).contains("sandbox-test-private-key"))
        let restored = AppSettings(defaults: defaults, keychain: nil)
        XCTAssertEqual(restored.sandboxConnection, connection)
        XCTAssertNil(try restored.sandboxAPIKey(), "An unavailable credential must not be reconstructed from preferences")
        settings.sandboxEnabled = false
        XCTAssertFalse(AppSettings(defaults: defaults, keychain: nil).sandboxEnabled)
        try settings.disconnectSandbox()
        XCTAssertNil(settings.sandboxConnection)
        XCTAssertNil(try settings.sandboxAPIKey())
        XCTAssertGreaterThan(changes, 2)
    }

    // MARK: System prompt

    func testDeepSeekWebServicePersistsWithoutSilentlySwitchingOnAccountRemoval() {
        let settings = AppSettings(defaults: defaults)
        XCTAssertNil(settings.deepSeekWebServiceID)
        settings.upsertOnlineService(OnlineService(id: "search-account", name: "DeepSeek", baseURL: "https://api.deepseek.com/v1"))
        settings.deepSeekWebServiceID = "search-account"
        let restored = AppSettings(defaults: defaults)
        XCTAssertEqual(restored.deepSeekWebServiceID, "search-account")
        XCTAssertTrue(restored.onlineServices.first!.supportsDeepSeekWebAPI)
        restored.removeOnlineService(id: "search-account")
        XCTAssertEqual(AppSettings(defaults: defaults).deepSeekWebServiceID, "search-account",
                       "An unavailable selected service must fail closed rather than send the query elsewhere")
    }

    func testDeepSeekWebCredentialsAreOnlyEligibleForTheOfficialHTTPSService() {
        for baseURL in ["http://api.deepseek.com", "https://api.deepseek.com.evil.example", "https://user@api.deepseek.com", "https://api.deepseek.com:8443", "https://gateway.example/v1"] {
            XCTAssertFalse(OnlineService(name: "DeepSeek", baseURL: baseURL).supportsDeepSeekWebAPI, baseURL)
        }
        XCTAssertTrue(OnlineService(name: "DeepSeek", baseURL: "https://api.deepseek.com").supportsDeepSeekWebAPI)
    }

    func testFreshInstallStartsWithTheStockPrompt() {
        let settings = AppSettings(defaults: defaults)
        XCTAssertTrue(SystemPrompt.isStandard(settings.systemPrompt))
    }

    /// A v1 install has `systemPrompt: ""` and no seed marker — it should get the stock prompt once.
    func testSeedsTheStockPromptIntoAPreExistingInstall() {
        write(#"""
        {"defaultModelID":"bonsai-8b","systemPrompt":"","thinkingDefault":true,
         "thinkingDisplay":"autoCollapse","temperature":0.7,"topP":0.95,"topK":20,
         "repetitionPenalty":1.05,"maxTokens":1024,"contextLength":8192,"kvBits":4,
         "appearance":"system"}
        """#)
        XCTAssertTrue(SystemPrompt.isStandard(AppSettings(defaults: defaults).systemPrompt))
    }

    /// …but exactly once. Clearing the prompt on purpose must survive a relaunch, or the seed is a bug.
    func testDoesNotResurrectAPromptTheUserCleared() {
        let settings = AppSettings(defaults: defaults)
        settings.systemPrompt = ""                      // deliberate clear → persists with the seed marker
        XCTAssertEqual(AppSettings(defaults: defaults).systemPrompt, "")
    }

    func testKeepsACustomPrompt() {
        let settings = AppSettings(defaults: defaults)
        settings.systemPrompt = "Answer only in haiku."
        XCTAssertEqual(AppSettings(defaults: defaults).systemPrompt, "Answer only in haiku.")
    }

    func testSystemPromptPresetsLifecycleAndPersistence() {
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.systemPromptPresets.count, 1)
        XCTAssertTrue(settings.systemPromptPresets[0].isBuiltin)

        // Add a preset
        let custom = settings.addSystemPromptPreset(name: "Code Reviewer", prompt: "You are a code reviewer.")
        XCTAssertEqual(settings.systemPromptPresets.count, 2)

        // Select it
        settings.selectedSystemPromptID = custom.id
        XCTAssertEqual(settings.systemPrompt, "You are a code reviewer.")

        // Relaunch app
        let reloaded = AppSettings(defaults: defaults)
        XCTAssertEqual(reloaded.systemPromptPresets.count, 2)
        XCTAssertEqual(reloaded.selectedSystemPromptID, custom.id)
        XCTAssertEqual(reloaded.systemPrompt, "You are a code reviewer.")

        // Effective prompt for conversation
        XCTAssertEqual(reloaded.effectiveSystemPrompt(id: nil), "You are a code reviewer.")
        XCTAssertEqual(reloaded.effectiveSystemPrompt(id: SystemPrompt.standardPresetID), SystemPrompt.standard)

        // Delete custom preset
        reloaded.deleteSystemPromptPreset(id: custom.id)
        XCTAssertEqual(reloaded.systemPromptPresets.count, 1)
        XCTAssertEqual(reloaded.selectedSystemPromptID, SystemPrompt.standardPresetID)
        XCTAssertEqual(reloaded.systemPrompt, SystemPrompt.standard)

        // Attempting to delete builtin standard preset should fail safely
        reloaded.deleteSystemPromptPreset(id: SystemPrompt.standardPresetID)
        XCTAssertEqual(reloaded.systemPromptPresets.count, 1)
    }

    // MARK: MCP back-compat (through the whole snapshot)

    /// `MCPServer` grew fields after v1. Decoding is all-or-nothing inside the snapshot, so a server
    /// written by the old build must not take temperature/model/appearance down with it.
    func testOldMCPServerEntryDoesNotDestroyEveryOtherSetting() {
        write(#"""
        {"defaultModelID":"qwen35-9b","systemPrompt":"keep me","thinkingDefault":false,
         "thinkingDisplay":"autoCollapse","toolsEnabled":true,
         "mcpServers":[{"name":"DeepWiki","url":"https://mcp.deepwiki.com/mcp"}],
         "temperature":0.42,"topP":0.95,"topK":20,"repetitionPenalty":1.05,"maxTokens":1024,
         "contextLength":16384,"kvBits":4,"appearance":"dark"}
        """#)
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.temperature, 0.42, accuracy: 0.001)
        XCTAssertEqual(settings.defaultModelID, "qwen35-9b")
        XCTAssertEqual(settings.systemPrompt, "keep me")
        XCTAssertEqual(settings.mcpServers.count, 1)
        XCTAssertTrue(settings.mcpServers.first?.isEnabled ?? false)
    }

    // MARK: Built-in tool toggles (D2)

    /// The new tool fields survive a save/reload.
    func testToolToggleFieldsRoundTrip() {
        let settings = AppSettings(defaults: defaults)
        settings.disabledBuiltInTools = ["web_search", "location_info_tool"]
        settings.searchEngines = [.bing]
        let reloaded = AppSettings(defaults: defaults)
        XCTAssertEqual(reloaded.disabledBuiltInTools, ["web_search", "location_info_tool"])
        XCTAssertEqual(reloaded.searchEngines, [.bing])
    }

    // MARK: Online web-search backend

    /// Fresh installs and pre-feature snapshots search with the built-in engines (nothing leaves the
    /// device for a third-party model until the user picks one).
    func testWebSearchBackendDefaultsToBuiltIn() {
        XCTAssertNil(AppSettings(defaults: defaults).webSearchOnlineServiceID)
        write(#"""
        {"defaultModelID":"bonsai-8b","systemPrompt":"","thinkingDefault":true,
         "thinkingDisplay":"autoCollapse","temperature":0.7,"topP":0.95,"topK":20,
         "repetitionPenalty":1.05,"maxTokens":1024,"contextLength":8192,"kvBits":4,
         "appearance":"system"}
        """#)
        let legacy = AppSettings(defaults: defaults)
        XCTAssertNil(legacy.webSearchOnlineServiceID)
        XCTAssertNil(legacy.webSearchOnlineService)
    }

    func testWebSearchBackendRoundTripsAndResolvesTheService() {
        let settings = AppSettings(defaults: defaults)
        settings.upsertOnlineService(OnlineService(
            id: "svc-search", name: "Search", baseURL: "https://search.example.com/v1", modelID: "sonar"
        ))
        settings.webSearchOnlineServiceID = "svc-search"

        let reloaded = AppSettings(defaults: defaults)
        XCTAssertEqual(reloaded.webSearchOnlineServiceID, "svc-search")
        XCTAssertEqual(reloaded.webSearchOnlineService?.modelID, "sonar")
    }

    /// Deleting the selected service reverts web search to built-in visibly, rather than leaving a
    /// dangling id that would later resolve to nothing.
    func testRemovingTheSelectedServiceRevertsWebSearchToBuiltIn() {
        let settings = AppSettings(defaults: defaults)
        settings.upsertOnlineService(OnlineService(
            id: "svc-search", name: "Search", baseURL: "https://search.example.com/v1", modelID: "sonar"
        ))
        settings.webSearchOnlineServiceID = "svc-search"
        settings.removeOnlineService(id: "svc-search")

        XCTAssertNil(settings.webSearchOnlineServiceID)
        XCTAssertNil(AppSettings(defaults: defaults).webSearchOnlineServiceID)
    }

    /// The online-model toggle must survive a save/reload like every other setting; a fresh install
    /// starts with it off so no data egress happens by accident.
    func testOpenAIOnlineToggleRoundTripAndDefaultsOff() {
        XCTAssertFalse(AppSettings(defaults: defaults).openAIOnlineEnabled)

        let settings = AppSettings(defaults: defaults)
        settings.openAIBaseURL = "https://gateway.example.com/v1"
        settings.openAIModelID = "gpt-4o-mini"
        settings.openAIOnlineEnabled = true

        let reloaded = AppSettings(defaults: defaults)
        XCTAssertTrue(reloaded.openAIOnlineEnabled)
        XCTAssertEqual(reloaded.openAIModelID, "gpt-4o-mini")
        XCTAssertEqual(reloaded.openAIBaseURL, "https://gateway.example.com/v1")
    }

    /// Multiple services persist as a list, at most one is active, and enabling one deactivates the
    /// others — the single-active invariant survives a save/reload.
    func testMultipleOnlineServicesPersistWithSingleActive() {
        let settings = AppSettings(defaults: defaults)
        settings.upsertOnlineService(OnlineService(
            id: "svc-gateway",
            name: "Gateway",
            baseURL: "https://gateway.example.com/v1",
            modelID: "gateway-model"
        ))
        settings.upsertOnlineService(OnlineService(
            id: "svc-openai",
            name: "OpenAI",
            baseURL: "https://api.openai.com/v1",
            modelID: "gpt-4o-mini",
            isEnabled: true
        ))

        let reloaded = AppSettings(defaults: defaults)
        XCTAssertEqual(reloaded.onlineServices.count, 2)
        XCTAssertEqual(reloaded.onlineActiveService?.id, "svc-openai")
        XCTAssertEqual(reloaded.onlineModelID, "gpt-4o-mini")

        reloaded.setOnlineServiceEnabled(id: "svc-gateway", enabled: true)
        XCTAssertEqual(reloaded.onlineActiveService?.id, "svc-gateway")
        XCTAssertEqual(reloaded.onlineModelID, "gateway-model")
        XCTAssertEqual(
            reloaded.onlineServices.first { $0.id == "svc-openai" }?.isEnabled,
            false,
            "enabling one service must deactivate the other"
        )

        reloaded.removeOnlineService(id: "svc-gateway")
        XCTAssertEqual(reloaded.onlineServices.count, 1)
        XCTAssertEqual(reloaded.onlineServices.first?.id, "svc-openai")
    }

    /// Online context is its own preference (default 32K, not the local 8K) and persists independently.
    func testOnlineContextLengthPersistsIndependently() {
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.onlineContextLength, 32_768)

        settings.contextLength = 4_096
        settings.onlineContextLength = 65_536
        let reloaded = AppSettings(defaults: defaults)
        XCTAssertEqual(reloaded.contextLength, 4_096)
        XCTAssertEqual(reloaded.onlineContextLength, 65_536)
    }

    /// Pre-auto builds persisted 4096 as the only possible onlineMaxTokens (no UI exposed it). That
    /// value now means "auto" (0) so upgraded installs use the model's own maximum instead of an
    /// accidental product cap. Non-legacy explicit values survive untouched.
    func testLegacyOnlineMaxTokens4096MigratesToAuto() {
        write(#"""
        {"defaultModelID":"bonsai-8b","systemPrompt":"keep","thinkingDefault":true,
         "thinkingDisplay":"autoCollapse","temperature":0.7,"topP":0.95,"topK":20,
         "repetitionPenalty":1.05,"maxTokens":1024,"onlineMaxTokens":4096,
         "contextLength":8192,"kvBits":4,"appearance":"system"}
        """#)
        let migrated = AppSettings(defaults: defaults)
        XCTAssertEqual(migrated.onlineMaxTokens, 0)
        // The migration marker is stamped on first load, so an explicit 4096 chosen in the new UI
        // survives relaunch instead of being converted to auto again.
        migrated.onlineMaxTokens = 4_096
        XCTAssertEqual(AppSettings(defaults: defaults).onlineMaxTokens, 4_096)

        write(#"""
        {"defaultModelID":"bonsai-8b","systemPrompt":"keep","thinkingDefault":true,
         "thinkingDisplay":"autoCollapse","temperature":0.7,"topP":0.95,"topK":20,
         "repetitionPenalty":1.05,"maxTokens":1024,"onlineMaxTokens":8192,
         "contextLength":8192,"kvBits":4,"appearance":"system"}
        """#)
        XCTAssertEqual(AppSettings(defaults: defaults).onlineMaxTokens, 8_192)
    }

    /// Per-service model output metadata survives save/reload and feeds the runtime ceiling.
    func testOnlineServiceMaxOutputMetadataRoundTrips() {
        let settings = AppSettings(defaults: defaults)
        settings.upsertOnlineService(OnlineService(
            id: "svc-cap",
            name: "Capped",
            baseURL: "https://gateway.example.com/v1",
            modelID: "capped-model",
            maximumOutputTokens: 16_384
        ))
        let reloaded = AppSettings(defaults: defaults)
        XCTAssertEqual(reloaded.onlineServices.first?.maximumOutputTokens, 16_384)

        // Unknown stays nil through a save/reload (0 entered in the editor normalizes to nil).
        settings.upsertOnlineService(OnlineService(
            id: "svc-cap",
            name: "Capped",
            baseURL: "https://gateway.example.com/v1",
            modelID: "capped-model",
            maximumOutputTokens: nil
        ))
        XCTAssertNil(AppSettings(defaults: defaults).onlineServices.first?.maximumOutputTokens)
    }

    /// A pre-D2 snapshot (no tool fields at all) decodes to the defaults: the privacy-sensitive tools off,
    /// the full engine set on — so an upgraded install behaves exactly like a fresh one, and the surrounding
    /// settings are untouched (all-or-nothing decode).
    func testOldSnapshotDecodesWithToolDefaults() {
        write(#"""
        {"defaultModelID":"bonsai-8b","systemPrompt":"keep me","systemPromptSeeded":true,
         "thinkingDefault":true,"thinkingDisplay":"autoCollapse","toolsEnabled":true,
         "temperature":0.7,"topP":0.95,"topK":20,"repetitionPenalty":1.05,"maxTokens":1024,
         "contextLength":8192,"kvBits":4,"appearance":"system"}
        """#)
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.disabledBuiltInTools, AppSettings.defaultDisabledBuiltInTools)
        XCTAssertEqual(
            Set(settings.searchEngines),
            [.duckduckgo, .bing, .brave, .yahoo, .marginalia]
        )
        XCTAssertEqual(settings.builtInToolConfig.enabled, BuiltInToolConfig.defaultEnabled,
                       "the derived config matches D1's default-enabled set exactly")
        XCTAssertEqual(settings.systemPrompt, "keep me", "unrelated settings survive the added fields")
    }

    /// A pre-Brave install persisted the legacy two-engine default; loading it must migrate to the
    /// fresh-install three-engine default so the tool plan and the run ceiling stay in lockstep.
    func testLegacyTwoEngineDefaultMigratesToBrave() {
        write(#"""
        {"defaultModelID":"bonsai-8b","systemPrompt":"keep me","systemPromptSeeded":true,
         "thinkingDefault":true,"thinkingDisplay":"autoCollapse","toolsEnabled":true,
         "temperature":0.7,"topP":0.95,"topK":20,"repetitionPenalty":1.05,"maxTokens":1024,
         "contextLength":8192,"kvBits":4,"appearance":"system","searchEngines":["duckduckgo","bing"]}
        """#)
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.searchEngines, [.duckduckgo, .bing, .brave])
    }

    func testOpenAIServiceConfigRoundTripAndInvalidFallback() {
        write(#"""
        {"defaultModelID":"bonsai-8b","systemPrompt":"keep me","systemPromptSeeded":true,
         "thinkingDefault":true,"thinkingDisplay":"autoCollapse","toolsEnabled":true,
         "temperature":0.7,"topP":0.95,"topK":20,"repetitionPenalty":1.05,"maxTokens":1024,
         "contextLength":8192,"kvBits":4,"appearance":"system",
         "openAIBaseURL":"https://gateway.example.com/v1","openAIModelID":"gpt-4o-mini"}
        """#)
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.openAIBaseURL, "https://gateway.example.com/v1")
        XCTAssertEqual(settings.openAIModelID, "gpt-4o-mini")

        // A stored non-https or malformed base URL must never survive a load.
        write(#"""
        {"defaultModelID":"bonsai-8b","systemPrompt":"keep me","systemPromptSeeded":true,
         "thinkingDefault":true,"thinkingDisplay":"autoCollapse","toolsEnabled":true,
         "temperature":0.7,"topP":0.95,"topK":20,"repetitionPenalty":1.05,"maxTokens":1024,
         "contextLength":8192,"kvBits":4,"appearance":"system",
         "openAIBaseURL":"http://insecure.example","openAIModelID":"gpt-4o-mini"}
        """#)
        let reloaded = AppSettings(defaults: defaults)
        XCTAssertEqual(reloaded.openAIBaseURL, OpenAIServiceConfiguration.defaultBaseURL)
        XCTAssertEqual(reloaded.openAIModelID, "gpt-4o-mini",
                       "the model id is non-secret configuration and survives")
    }

    /// A fresh install disables exactly the three privacy-sensitive capabilities (four tool ids) and leaves
    /// every other built-in on.
    func testFreshInstallDisablesOnlyPrivacyTools() {
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.disabledBuiltInTools, AppSettings.defaultDisabledBuiltInTools)
        XCTAssertEqual(settings.builtInToolConfig.enabled, BuiltInToolConfig.defaultEnabled)
    }

    /// `builtInToolConfig` is the single mapping from the persisted toggles to the assembled registry:
    /// a disabled tool is dropped, one not disabled is enabled, and the engine priority order carries through.
    func testBuiltInToolConfigReflectsToggles() {
        let settings = AppSettings(defaults: defaults)
        settings.disabledBuiltInTools = ["web_search"]          // web_search off; calendar/etc. now on
        settings.searchEngines = [.bing, .duckduckgo]
        let config = settings.builtInToolConfig
        XCTAssertFalse(config.enabled.contains(.webSearch))
        XCTAssertTrue(config.enabled.contains(.calculator))
        XCTAssertTrue(config.enabled.contains(.calendarEvent), "not in the disabled set → enabled")
        XCTAssertEqual(config.searchEngines, [.bing, .duckduckgo], "engine priority order is preserved")
    }

    /// An empty engine selection can't produce a broken web_search tool — the config falls back to
    /// the full default engine set.
    func testBuiltInToolConfigFallsBackWhenNoEnginesChosen() {
        let settings = AppSettings(defaults: defaults)
        settings.searchEngines = []
        XCTAssertEqual(
            Set(settings.builtInToolConfig.searchEngines),
            [.duckduckgo, .bing, .brave, .yahoo, .marginalia]
        )
    }

    // MARK: Context clamp

    func testSamplingClampsContextToTheModelsNativeCeiling() {
        let settings = AppSettings(defaults: defaults)
        settings.contextLength = 32_768
        // No model → the raw request (nothing to clamp against).
        XCTAssertEqual(settings.sampling(thinking: false).contextTokenCap, 32_768)
        // A model that supports it → unchanged.
        let big = LLMCatalog.bonsai8b
        XCTAssertEqual(settings.sampling(thinking: false, model: big).contextTokenCap,
                       min(32_768, big.architecture.nativeContext))
    }

    // MARK: Speculative decoding persistence

    func testSpeculativeModeDefaultsToOffOnFreshInstall() {
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.speculativeMode, .off)
        XCTAssertEqual(settings.sampling(thinking: false).speculativeMode, .off)
    }

    func testSpeculativeModePersistsAndRoundTrips() {
        let settings = AppSettings(defaults: defaults)
        settings.speculativeMode = .promptLookup
        XCTAssertEqual(AppSettings(defaults: defaults).speculativeMode, .promptLookup)

        settings.speculativeMode = .mtp
        XCTAssertEqual(AppSettings(defaults: defaults).speculativeMode, .mtp)
        XCTAssertEqual(AppSettings(defaults: defaults).sampling(thinking: false).speculativeMode, .mtp)
    }

    func testLegacySnapshotDecodesWithSpeculativeModeOff() {
        write(#"""
        {"defaultModelID":"bonsai-8b","systemPrompt":"keep me","systemPromptSeeded":true,
         "thinkingDefault":true,"thinkingDisplay":"autoCollapse","toolsEnabled":false,
         "temperature":0.7,"topP":0.95,"topK":20,"repetitionPenalty":1.05,"maxTokens":1024,
         "contextLength":8192,"kvBits":4,"appearance":"system"}
        """#)
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.speculativeMode, .off)
    }

    // MARK: Hugging Face mirror persistence

    func testHuggingFaceMirrorDefaultsToTrueOnFreshInstall() {
        let settings = AppSettings(defaults: defaults)
        XCTAssertTrue(settings.useHuggingFaceMirror)
    }

    func testHuggingFaceMirrorPersistsAndRoundTrips() {
        let settings = AppSettings(defaults: defaults)
        settings.useHuggingFaceMirror = false
        XCTAssertFalse(AppSettings(defaults: defaults).useHuggingFaceMirror)

        settings.useHuggingFaceMirror = true
        XCTAssertTrue(AppSettings(defaults: defaults).useHuggingFaceMirror)
    }

    func testLegacySnapshotDecodesWithHuggingFaceMirrorDefaultTrue() {
        write(#"""
        {"defaultModelID":"bonsai-8b","systemPrompt":"keep me","systemPromptSeeded":true,
         "thinkingDefault":true,"thinkingDisplay":"autoCollapse","toolsEnabled":false,
         "temperature":0.7,"topP":0.95,"topK":20,"repetitionPenalty":1.05,"maxTokens":1024,
         "contextLength":8192,"kvBits":4,"appearance":"system"}
        """#)
        let settings = AppSettings(defaults: defaults)
        XCTAssertTrue(settings.useHuggingFaceMirror)
    }

    // MARK: Keep screen awake persistence

    func testKeepScreenAwakeDefaultsToFalseOnFreshInstall() {
        let settings = AppSettings(defaults: defaults)
        XCTAssertFalse(settings.keepScreenAwake)
    }

    func testKeepScreenAwakePersistsAndRoundTrips() {
        let settings = AppSettings(defaults: defaults)
        settings.keepScreenAwake = true
        XCTAssertTrue(AppSettings(defaults: defaults).keepScreenAwake)

        settings.keepScreenAwake = false
        XCTAssertFalse(AppSettings(defaults: defaults).keepScreenAwake)
    }

    func testLegacySnapshotDecodesWithKeepScreenAwakeDefaultFalse() {
        write(#"""
        {"defaultModelID":"bonsai-8b","systemPrompt":"keep me","systemPromptSeeded":true,
         "thinkingDefault":true,"thinkingDisplay":"autoCollapse","toolsEnabled":false,
         "temperature":0.7,"topP":0.95,"topK":20,"repetitionPenalty":1.05,"maxTokens":1024,
         "contextLength":8192,"kvBits":4,"appearance":"system"}
        """#)
        let settings = AppSettings(defaults: defaults)
        XCTAssertFalse(settings.keepScreenAwake)
    }

    /// Compaction costs an extra model pass, so it is opt-in: a fresh install and every pre-existing
    /// snapshot (which has no such key) must start with it off.
    func testAutoCompactionDefaultsToOffAndRoundTrips() {
        let settings = AppSettings(defaults: defaults)
        XCTAssertFalse(settings.autoCompactionEnabled)

        settings.autoCompactionEnabled = true
        XCTAssertTrue(AppSettings(defaults: defaults).autoCompactionEnabled)

        settings.autoCompactionEnabled = false
        XCTAssertFalse(AppSettings(defaults: defaults).autoCompactionEnabled)
    }

    func testLegacySnapshotDecodesWithAutoCompactionOff() {
        write(#"""
        {"defaultModelID":"bonsai-8b","systemPrompt":"keep me","systemPromptSeeded":true,
         "thinkingDefault":true,"thinkingDisplay":"autoCollapse","toolsEnabled":false,
         "temperature":0.7,"topP":0.95,"topK":20,"repetitionPenalty":1.05,"maxTokens":1024,
         "contextLength":8192,"kvBits":4,"appearance":"system"}
        """#)
        XCTAssertFalse(AppSettings(defaults: defaults).autoCompactionEnabled)
    }

    func testCompactionTargetAvailability() {
        let settings = AppSettings(defaults: defaults)
        XCTAssertTrue(settings.isCompactionTargetAvailable(.followCurrent))

        // Missing shortcut / online target
        XCTAssertFalse(settings.isCompactionTargetAvailable(.shortcut(id: "non-existent")))
        XCTAssertFalse(settings.isCompactionTargetAvailable(.online(serviceID: "non-existent")))

        // Active shortcut target
        let svc = ShortcutsService(id: "sc-1", name: "Summarizer", shortcutName: "MyShortcut")
        settings.shortcutsServices = [svc]
        XCTAssertTrue(settings.isCompactionTargetAvailable(.shortcut(id: "sc-1")))
        XCTAssertFalse(settings.isCompactionTargetAvailable(.shortcut(id: "sc-other")))

        // Active online target
        let online = OnlineService(id: "online-1", name: "Custom API", baseURL: "http://127.0.0.1:8000", isEnabled: true, modelID: "local-llama")
        settings.addOnlineService(online)
        XCTAssertTrue(settings.isCompactionTargetAvailable(.online(serviceID: "online-1")))
        XCTAssertFalse(settings.isCompactionTargetAvailable(.online(serviceID: "online-2")))
    }

    func testLegacyOnlineServiceJSONDecodesSupportsNativeWebSearchAsFalse() throws {
        let legacyJSON = #"""
        {
          "id": "svc-legacy",
          "name": "Legacy",
          "baseURL": "https://api.example.com/v1",
          "modelID": "gpt-4o",
          "maximumOutputTokens": 4096,
          "isEnabled": true
        }
        """#
        let decoded = try JSONDecoder().decode(OnlineService.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.id, "svc-legacy")
        XCTAssertFalse(decoded.supportsNativeWebSearch)
        XCTAssertFalse(decoded.disableAutoRetry)
    }

    func testOnlineServiceSupportsNativeWebSearchRoundTrips() {
        let settings = AppSettings(defaults: defaults)
        settings.upsertOnlineService(OnlineService(
            id: "svc-native-search",
            name: "Native Search",
            baseURL: "https://api.deepseek.com/v1",
            modelID: "deepseek-chat",
            isEnabled: true,
            supportsNativeWebSearch: true,
            disableAutoRetry: true
        ))

        let reloaded = AppSettings(defaults: defaults)
        let service = reloaded.onlineServices.first { $0.id == "svc-native-search" }
        XCTAssertEqual(service?.supportsNativeWebSearch, true)
        XCTAssertEqual(service?.disableAutoRetry, true)
    }

    func testVoiceBargeInSettingsDefaultRoundTripAndReset() throws {
        let fresh = AppSettings(defaults: defaults, keychain: nil)
        XCTAssertEqual(fresh.voiceBargeInMode, .free)
        XCTAssertEqual(fresh.voiceBargeInKeywords, "")
        XCTAssertEqual(fresh.parsedVoiceBargeInKeywords, [])

        write(#"""
        {"defaultModelID":"bonsai-8b","systemPrompt":"keep me","systemPromptSeeded":true,
         "thinkingDefault":true,"thinkingDisplay":"autoCollapse","toolsEnabled":false,
         "temperature":0.7,"topP":0.95,"topK":20,"repetitionPenalty":1.05,"maxTokens":1024,
         "contextLength":8192,"kvBits":4,"appearance":"system"}
        """#)
        let legacy = AppSettings(defaults: defaults, keychain: nil)
        XCTAssertEqual(legacy.voiceBargeInMode, .free)
        XCTAssertEqual(legacy.voiceBargeInKeywords, "")

        legacy.voiceBargeInMode = .keyword
        legacy.voiceBargeInKeywords = "停一下,等等,stop"

        let reloaded = AppSettings(defaults: defaults, keychain: nil)
        XCTAssertEqual(reloaded.voiceBargeInMode, .keyword)
        XCTAssertEqual(reloaded.voiceBargeInKeywords, "停一下,等等,stop")
        XCTAssertEqual(reloaded.parsedVoiceBargeInKeywords, ["停一下", "等等", "stop"])

        try reloaded.resetForDataErase()
        XCTAssertEqual(reloaded.voiceBargeInMode, .free)
        XCTAssertEqual(reloaded.voiceBargeInKeywords, "")
    }

    func testVoiceSubtitleSettingsDefaultTrueRoundTripMigrateLegacyKeyAndReset() throws {
        let fresh = AppSettings(defaults: defaults, keychain: nil)
        XCTAssertTrue(fresh.showVoiceSubtitles)
        XCTAssertTrue(fresh.autoFollowVoiceSubtitles)

        write(#"""
        {"defaultModelID":"bonsai-8b","systemPrompt":"keep me","systemPromptSeeded":true,
         "thinkingDefault":true,"thinkingDisplay":"autoCollapse","toolsEnabled":false,
         "temperature":0.7,"topP":0.95,"topK":20,"repetitionPenalty":1.05,"maxTokens":1024,
         "contextLength":8192,"kvBits":4,"appearance":"system"}
        """#)
        let legacyMissingKeys = AppSettings(defaults: defaults, keychain: nil)
        XCTAssertTrue(legacyMissingKeys.showVoiceSubtitles)
        XCTAssertTrue(legacyMissingKeys.autoFollowVoiceSubtitles)

        write(#"""
        {"defaultModelID":"bonsai-8b","systemPrompt":"keep me","systemPromptSeeded":true,
         "thinkingDefault":true,"thinkingDisplay":"autoCollapse","toolsEnabled":false,
         "voiceSubtitlesEnabled":false,
         "temperature":0.7,"topP":0.95,"topK":20,"repetitionPenalty":1.05,"maxTokens":1024,
         "contextLength":8192,"kvBits":4,"appearance":"system"}
        """#)
        let legacyKey = AppSettings(defaults: defaults, keychain: nil)
        XCTAssertFalse(legacyKey.showVoiceSubtitles)
        XCTAssertTrue(legacyKey.autoFollowVoiceSubtitles)

        legacyKey.showVoiceSubtitles = false
        legacyKey.autoFollowVoiceSubtitles = false
        let reloaded = AppSettings(defaults: defaults, keychain: nil)
        XCTAssertFalse(reloaded.showVoiceSubtitles)
        XCTAssertFalse(reloaded.autoFollowVoiceSubtitles)

        try reloaded.resetForDataErase()
        XCTAssertTrue(reloaded.showVoiceSubtitles)
        XCTAssertTrue(reloaded.autoFollowVoiceSubtitles)
    }

    func testImageGenerationSettingsRoundTripAndServiceDeletion() {
        let settings = AppSettings(defaults: defaults, keychain: nil)
        XCTAssertEqual(settings.imageGenBackendKind, .mcp)
        XCTAssertEqual(settings.imageGenMCPTool, "")
        XCTAssertNil(settings.imageGenOnlineServiceID)
        XCTAssertEqual(settings.imageGenCloudProtocol, .imagesAPI)

        settings.upsertOnlineService(OnlineService(
            id: "svc-img",
            name: "Image Gateway",
            baseURL: "https://api.example.com/v1",
            modelID: "gpt-image-1"
        ))
        settings.imageGenBackendKind = .cloudModel
        settings.imageGenMCPTool = "banana.generate"
        settings.imageGenOnlineServiceID = "svc-img"
        settings.imageGenCloudProtocol = .chatAPI

        let reloaded = AppSettings(defaults: defaults, keychain: nil)
        XCTAssertEqual(reloaded.imageGenBackendKind, .cloudModel)
        XCTAssertEqual(reloaded.imageGenMCPTool, "banana.generate")
        XCTAssertEqual(reloaded.imageGenOnlineServiceID, "svc-img")
        XCTAssertEqual(reloaded.imageGenCloudProtocol, .chatAPI)

        reloaded.removeOnlineService(id: "svc-img")
        XCTAssertNil(reloaded.imageGenOnlineServiceID)
    }
}
