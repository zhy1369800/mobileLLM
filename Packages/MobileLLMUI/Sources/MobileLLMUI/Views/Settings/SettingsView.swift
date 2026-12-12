// SPDX-License-Identifier: MIT

import SwiftUI
import Combine
import AppUI
import LLMCore

/// Settings (DESIGN §4): assistant, models/connections, conversation/reasoning, generation/engine,
/// app/system, data & privacy, and about. Section/row builders in a clean studio style.
struct SettingsView: View {
    let container: AppContainer
    @Bindable var settings: AppSettings
    @State private var confirmDeleteChats = false
    @State private var confirmEraseAll = false
    @State private var eraseError: String?
    @State private var storageBytes: Int64 = 0
    @State private var showTools = false
    @State private var showSystemPrompt = false
    @State private var showSkills = false
    @State private var showMemory = false
    @State private var showOpenAI = false
    @State private var showShortcuts = false
    @State private var showLocalLogs = false
    @State private var showVoiceCloneSheet = false
    @State private var isAdvancedExpanded = false
    @State private var isVoiceCallOptionsExpanded = false
    private enum FocusField: Hashable {
        case bargeInKeywords
        case cloudTTSBaseURL
        case cloudTTSAPIKey
        case cloudTTSModel
        case cloudTTSVoice
    }

    @State private var availableVoices: [TTSVoiceInfo] = []
    @State private var cloudTTSAPIKey: String = ""
    @FocusState private var focusedField: FocusField?

    init(container: AppContainer) {
        self.container = container
        self._settings = Bindable(wrappedValue: container.settings)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.xl) {
                assistantSection
                modelsSection
                conversationSection
                speechSection
                samplingSection
                systemSection
                privacySection
                aboutSection
            }
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(Theme.Space.xl)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.bg)
        #if os(iOS)
        .toolbar {
            if focusedField != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        focusedField = nil
                    }
                }
            }
        }
        #endif
        .task {
            if container.speech.engine is AppleSystemTTSEngine {
                availableVoices = await Task.detached(priority: .utility) {
                    AppleSystemTTSEngine.loadAvailableVoices()
                }.value
            } else {
                availableVoices = container.speech.availableVoices()
            }
            storageBytes = await container.conversationStore.storageBytes()
            await container.localModelLogs.reloadAsync()
        }
        .alert("Delete all chats?", isPresented: $confirmDeleteChats) {
            Button("Delete all chats", role: .destructive) { deleteAllChats() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes every conversation and image attachment on this device. Models, memory, skills, "
                 + "settings, and MCP credentials are kept. This can't be undone.")
        }
        .alert("Erase all app data?", isPresented: $confirmEraseAll) {
            Button("Erase everything", role: .destructive) { eraseAllAppData() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Returns mobileLLM to a fresh install. It permanently removes chats and attachments, "
                 + "memory, custom skills, settings, MCP credentials, community-model records, and every "
                 + "downloaded model. Calendar events or reminders already created outside the app are "
                 + "not changed. This can't be undone.")
        }
        .alert("Some data wasn't erased",
               isPresented: Binding(get: { eraseError != nil },
                                    set: { if !$0 { eraseError = nil } })) {
            Button("OK", role: .cancel) { eraseError = nil }
        } message: {
            Text(eraseError ?? "Try the erase again.")
        }
        // A sheet, not a push: the macOS detail column isn't inside a NavigationStack.
        .sheet(isPresented: $showTools, onDismiss: {
            container.chat.applyCurrentToolSelectionToActiveConversation()
        }) {
            NavigationStack {
                ToolsView(settings: settings,
                          eventStore: container.toolEventStore,
                          locationProvider: container.toolLocationProvider,
                          shortcutExecutor: container.toolShortcutExecutor)
            }
            #if os(macOS)
            .frame(minWidth: 520, minHeight: 560)
            #endif
        }
        .sheet(isPresented: $showSystemPrompt) {
            NavigationStack { SystemPromptManagementView(settings: settings) }
            #if os(macOS)
            .frame(minWidth: 520, minHeight: 520)
            #endif
        }
        .sheet(isPresented: $showSkills) {
            NavigationStack { SkillsView(store: container.skills) }
            #if os(macOS)
            .frame(minWidth: 520, minHeight: 560)
            #endif
        }
        .sheet(isPresented: $showMemory) {
            NavigationStack { MemoryView(book: container.memory, settings: settings) }
            #if os(macOS)
            .frame(minWidth: 520, minHeight: 560)
            #endif
        }
        .sheet(isPresented: $showOpenAI) {
            NavigationStack {
                OnlineServicesView(settings: settings, store: container.openAICredentials)
            }
            #if os(macOS)
            .frame(minWidth: 520, minHeight: 440)
            #endif
        }
        .sheet(isPresented: $showShortcuts) {
            NavigationStack {
                ShortcutsServicesSheet(settings: settings)
            }
            #if os(macOS)
            .frame(minWidth: 520, minHeight: 440)
            #endif
        }
        .sheet(isPresented: $showLocalLogs) {
            NavigationStack {
                LocalModelLogsView(logStore: container.localModelLogs)
            }
            #if os(macOS)
            .frame(minWidth: 520, minHeight: 560)
            #endif
        }
    }

    /// One-line status for the system-prompt row: the active preset and preview.
    private var systemPromptSummary: String {
        let preset = settings.selectedSystemPromptPreset
        let text = preset.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "\(preset.name) · Off" }
        if preset.isBuiltin && SystemPrompt.isStandard(text) { return "Standard prompt" }
        let preview = text.replacingOccurrences(of: "\n", with: " ").prefix(40)
        return "\(preset.name) · \(preview)"
    }

    // MARK: Model

    // There is deliberately NO "default model" or "engine preference" here anymore: conversations
    // remember their own model, an explicitly opened thread restores its choice, and a new chat uses the
    // last-used identity. Launch restores that identity without loading weights and leaves history
    // unselected. `settings.defaultModelID` is the auto-tracked fallback, never user-facing.

    // MARK: Assistant & Capabilities

    private var assistantSection: some View {
        section("Assistant & Capabilities", icon: "sparkles") {
            // A row, not an inline editor — the full-height TextEditor ate half the settings screen.
            navRow("System prompt", subtitle: systemPromptSummary, icon: "text.quote") {
                showSystemPrompt = true
            }
            hairline
            navRow("Skills", subtitle: SkillsView.summary(for: container.skills), icon: "sparkles") {
                showSkills = true
            }
            hairline
            navRow("Memory", subtitle: MemoryView.summary(book: container.memory, settings: settings), icon: "bookmark") {
                showMemory = true
            }
            // The count comes from a mirror of the durable store; a chat that saved a fact while Settings was
            // on screen must not leave the row reading "Nothing saved yet".
            .task { await container.memory.refresh() }
            hairline
            navRow("Tools", subtitle: ToolsView.summary(for: settings), icon: "wrench.and.screwdriver") {
                showTools = true
            }
        }
    }

    // MARK: Models & Connections

    private var modelsSection: some View {
        section("Models & Connections", icon: "network") {
            navRow("Online services", subtitle: onlineSummary, icon: "key.horizontal") {
                showOpenAI = true
            }
            .accessibilityLabel("Online services")
            .accessibilityValue("\(settings.onlineServices.count) services")
            hairline
            navRow("Shortcuts models", subtitle: shortcutsSummary, icon: "command") {
                showShortcuts = true
            }
            .accessibilityLabel("Shortcuts models")
            .accessibilityValue("\(settings.shortcutsServices.count) models")
            hairline
            toggleRow(
                "Use domestic mirror for models",
                subtitle: "Accelerate model downloads via hf-mirror.com.",
                isOn: $settings.useHuggingFaceMirror
            )
        }
    }

    private var onlineSummary: String {
        if let service = settings.onlineActiveService {
            return "\(settings.onlineServices.count) service\(settings.onlineServices.count == 1 ? "" : "s") · On · \(service.name)"
        }
        if settings.onlineServices.isEmpty {
            return "No services configured"
        }
        return "\(settings.onlineServices.count) service\(settings.onlineServices.count == 1 ? "" : "s") · Off"
    }

    private var shortcutsSummary: String {
        let count = settings.shortcutsServices.count
        if count == 0 {
            return "No shortcut models configured"
        }
        return "\(count) shortcut model\(count == 1 ? "" : "s")"
    }

    // MARK: Conversation & Reasoning

    private var conversationSection: some View {
        section("Conversation & Reasoning", icon: "text.bubble") {
            toggleRow("Thinking mode by default", isOn: $settings.thinkingDefault)
            VStack(alignment: .leading, spacing: 6) {
                Text("Show reasoning").font(.subheadline).foregroundStyle(Theme.textSecondary)
                Segmented(selection: $settings.thinkingDisplay, options: ThinkingDisplayMode.allCases) { $0.label }
            }
            hairline
            toggleRow("Auto-compact conversations", isOn: $settings.autoCompactionEnabled)
            if settings.autoCompactionEnabled {
                compactionModelPickerRow
            }
            hairline
            contextRow
        }
    }

    // MARK: Speech & Voice Output

    private var speechSection: some View {
        section("Speech & Voice Output", icon: "speaker.wave.2") {
            toggleRow(
                "Auto-speak responses",
                subtitle: "Stream assistant replies sentence by sentence while generating.",
                isOn: $settings.autoSpeakResponses
            )
            hairline
            VStack(alignment: .leading, spacing: 6) {
                Text("Voice engine").font(.subheadline).foregroundStyle(Theme.textSecondary)
                Segmented(selection: $settings.ttsEngineKind, options: TTSEngineKind.allCases) { $0.segmentedLabel }
                    .onChange(of: settings.ttsEngineKind) { _, _ in
                        container.speech.stop(suppressCurrentTurn: false)
                    }
            }
            switch settings.ttsEngineKind {
            case .appleSystem:
                hairline
                speechVoicePickerRow
            case .localMLX:
                hairline
                localMLXTTSSettingsRows
            case .cloudOpenAI:
                hairline
                cloudTTSSettingsRows
            }
            hairline
            sliderRow("Speech rate", value: $settings.ttsSpeechRate, range: 0.5...2.0, step: 0.1, format: "%.1fx")
            hairline
            HStack {
                let isCloudTTSMissingConfig = settings.ttsEngineKind == .cloudOpenAI
                    && (cloudTTSAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || CloudTTSEngine.speechEndpoint(from: settings.cloudTTSBaseURL) == nil)
                let isLocalMLXNotReady = settings.ttsEngineKind == .localMLX
                    && container.speech.localMLXEngine?.isReady != true
                let canPreviewSelectedVoice = !isCloudTTSMissingConfig && !isLocalMLXNotReady

                VStack(alignment: .leading, spacing: 2) {
                    Text("Preview voice")
                        .font(.subheadline)
                        .foregroundStyle(Theme.textSecondary)
                    if isCloudTTSMissingConfig {
                        Text("Configure Base URL & API Key above to test Cloud TTS.")
                            .font(.caption)
                            .foregroundStyle(Theme.textTertiary)
                    } else if isLocalMLXNotReady {
                        Text(resolvedInstalledLocalMLXVariant == nil
                             ? "Download a local voice model in Models → Voice to test Local MLX."
                             : "Local MLX engine is unavailable on this device.")
                            .font(.caption)
                            .foregroundStyle(Theme.textTertiary)
                    } else if let previewError = container.speech.lastPlaybackError {
                        Text(previewError)
                            .font(.caption)
                            .foregroundStyle(Theme.danger)
                    }
                }
                Spacer()
                Button {
                    if container.speech.isSpeaking {
                        container.speech.stop(suppressCurrentTurn: false)
                    } else {
                        container.speech.speakMessage(
                            text: "Hello! 你好，这是实时语音播报效果预览。",
                            messageID: nil,
                            allowFallback: false
                        )
                    }
                } label: {
                    Label(
                        container.speech.isSpeaking ? "Stop" : "Test voice",
                        systemImage: container.speech.isSpeaking ? "stop.circle.fill" : "play.circle.fill"
                    )
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
                .disabled(!container.speech.isSpeaking && !canPreviewSelectedVoice)
                .opacity(!container.speech.isSpeaking && !canPreviewSelectedVoice ? 0.45 : 1.0)
            }
            hairline
            Button {
                withAnimation(Motion.spring) {
                    isVoiceCallOptionsExpanded.toggle()
                }
            } label: {
                HStack {
                    Text("Voice Call & Barge-in")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.textPrimary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textTertiary)
                        .rotationEffect(.degrees(isVoiceCallOptionsExpanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isVoiceCallOptionsExpanded {
                hairline
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    toggleRow(
                        "Voice call subtitles",
                        subtitle: "Show live captions during calls.",
                        isOn: $settings.showVoiceSubtitles
                    )
                    hairline
                    voiceBargeInSettingsRows
                }
            }
        }
        .onAppear {
            cloudTTSAPIKey = container.cloudTTSAPIKey()
        }
        .onChange(of: settings.ttsEngineKind) { _, _ in
            container.speech.clearPlaybackError()
        }
        .onChange(of: settings.localMLXVoiceID) { _, _ in
            container.speech.clearPlaybackError()
        }
        .onChange(of: settings.localMLXModelVariantID) { _, _ in
            container.speech.clearPlaybackError()
        }
        .onChange(of: settings.cloudTTSVoice) { _, _ in
            container.speech.clearPlaybackError()
        }
    }

    private var voiceBargeInSettingsRows: some View {
        let parsedKeywords = settings.parsedVoiceBargeInKeywords

        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Voice call barge-in")
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                Segmented(selection: $settings.voiceBargeInMode, options: VoiceBargeInMode.allCases) {
                    $0.displayName
                }
                .onChange(of: settings.voiceBargeInMode) { _, _ in
                    container.voiceChat.refreshBargeInSettings()
                }
            }

            Group {
                switch settings.voiceBargeInMode {
                case .free:
                    Text("Interrupt automatically when you speak during playback.")
                case .keyword:
                    if parsedKeywords.isEmpty {
                        Text("No keywords configured — manual tap-to-interrupt only.")
                    } else {
                        Text("Interrupt only when a preset keyword is spoken, or tap the orb.")
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(Theme.textTertiary)

            if settings.voiceBargeInMode == .keyword {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Keywords (comma-separated)")
                            .font(.caption)
                            .foregroundStyle(Theme.textTertiary)
                        Spacer()
                        Menu {
                            Button("停一下,等等,打断") { settings.voiceBargeInKeywords = "停一下,等等,打断" }
                            Button("停,别说了,换个话题") { settings.voiceBargeInKeywords = "停,别说了,换个话题" }
                            Button("stop,wait,hold on") { settings.voiceBargeInKeywords = "stop,wait,hold on" }
                            Divider()
                            Button("Clear (manual tap only)") { settings.voiceBargeInKeywords = "" }
                        } label: {
                            Text("Presets")
                                .font(.caption)
                                .foregroundStyle(Theme.accent)
                        }
                    }

                    TextField("e.g. 停一下,等等,stop", text: $settings.voiceBargeInKeywords)
                        .textFieldStyle(.roundedBorder)
                        .font(.subheadline)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .bargeInKeywords)
                        .submitLabel(.done)
                        .onSubmit { focusedField = nil }
                        .onChange(of: settings.voiceBargeInKeywords) { _, _ in
                            container.voiceChat.refreshBargeInSettings()
                        }

                    if parsedKeywords.isEmpty {
                        Text("Leave blank to allow manual tap-to-interrupt only.")
                            .font(.caption)
                            .foregroundStyle(Theme.textTertiary)
                    } else {
                        Text("Active (\(parsedKeywords.count)): \(parsedKeywords.joined(separator: " · "))")
                            .font(.caption)
                            .foregroundStyle(Theme.textTertiary)
                    }
                }
            }
        }
    }

    private var cloudTTSSettingsRows: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if !settings.onlineServices.isEmpty {
                HStack {
                    Text("Endpoint").font(.subheadline).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Menu {
                        ForEach(settings.onlineServices) { service in
                            Button(service.name.isEmpty ? service.baseURL : service.name) {
                                settings.cloudTTSBaseURL = service.baseURL
                                if let key = try? container.openAICredentials.loadAPIKey(serviceID: service.id),
                                   !key.isEmpty {
                                    cloudTTSAPIKey = key
                                    container.saveCloudTTSAPIKey(key)
                                }
                            }
                        }
                    } label: {
                        menuLabel("Import from Online service")
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Base URL").font(.caption).foregroundStyle(Theme.textTertiary)
                TextField("https://api.openai.com/v1", text: $settings.cloudTTSBaseURL)
                    .textFieldStyle(.roundedBorder)
                    .font(.subheadline)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .cloudTTSBaseURL)
                    .submitLabel(.done)
                    .onSubmit { focusedField = nil }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("API Key").font(.caption).foregroundStyle(Theme.textTertiary)
                SecureField("sk-...", text: $cloudTTSAPIKey)
                    .textFieldStyle(.roundedBorder)
                    .font(.subheadline)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .cloudTTSAPIKey)
                    .submitLabel(.done)
                    .onSubmit { focusedField = nil }
                    .onChange(of: cloudTTSAPIKey) { _, newValue in
                        if newValue != container.cloudTTSAPIKey() {
                            container.saveCloudTTSAPIKey(newValue)
                        }
                    }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Model").font(.caption).foregroundStyle(Theme.textTertiary)
                    Spacer()
                    Menu {
                        Button("tts-1 (OpenAI)") { settings.cloudTTSModel = "tts-1" }
                        Button("gpt-4o-mini-tts (OpenAI)") { settings.cloudTTSModel = "gpt-4o-mini-tts" }
                        Button("FunAudioLLM/CosyVoice2-0.5B (SiliconFlow)") {
                            settings.cloudTTSModel = "FunAudioLLM/CosyVoice2-0.5B"
                        }
                    } label: {
                        Text("Presets").font(.caption).foregroundStyle(Theme.accent)
                    }
                }
                TextField("tts-1", text: $settings.cloudTTSModel)
                    .textFieldStyle(.roundedBorder)
                    .font(.subheadline)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .cloudTTSModel)
                    .submitLabel(.done)
                    .onSubmit { focusedField = nil }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Voice").font(.caption).foregroundStyle(Theme.textTertiary)
                    Spacer()
                    Menu {
                        Section("OpenAI") {
                            ForEach(["alloy", "nova", "shimmer", "coral", "sage"], id: \.self) { v in
                                Button(v) { settings.cloudTTSVoice = v }
                            }
                        }
                        Section("SiliconFlow CosyVoice2") {
                            ForEach([
                                "FunAudioLLM/CosyVoice2-0.5B:alex",
                                "FunAudioLLM/CosyVoice2-0.5B:anna",
                                "FunAudioLLM/CosyVoice2-0.5B:bella",
                                "FunAudioLLM/CosyVoice2-0.5B:david",
                            ], id: \.self) { v in
                                Button(v) { settings.cloudTTSVoice = v }
                            }
                        }
                    } label: {
                        Text("Presets").font(.caption).foregroundStyle(Theme.accent)
                    }
                }
                TextField("alloy", text: $settings.cloudTTSVoice)
                    .textFieldStyle(.roundedBorder)
                    .font(.subheadline)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .cloudTTSVoice)
                    .submitLabel(.done)
                    .onSubmit { focusedField = nil }
            }

            batchLimitsFieldRow(binding: $settings.cloudTTSBatchLimits)
        }
    }

    private var resolvedInstalledLocalMLXVariant: (model: LocalTTSModel, variant: LocalTTSModelVariant)? {
        if let selectedID = settings.localMLXModelVariantID,
           let found = LocalTTSModelCatalog.variant(id: selectedID),
           container.voiceModels.isInstalled(found.variant) {
            return found
        }
        for model in container.voiceModels.catalog {
            if let installedVariant = model.variants.first(where: { container.voiceModels.isInstalled($0) }) {
                return (model, installedVariant)
            }
        }
        return nil
    }

    private var localMLXTTSSettingsRows: some View {
        let installed = resolvedInstalledLocalMLXVariant
        let activeModel = installed?.model ?? LocalTTSModelCatalog.defaultModel
        let presets = activeModel.presetVoices
        let clonedVoices = container.voiceClones.profiles
        let selectedClone = clonedVoices.first(where: { $0.id == settings.localMLXVoiceID })
        let selectedPreset = presets.first(where: { $0.id == settings.localMLXVoiceID })
        let speakerLabel = selectedClone.map { "🎙 \($0.name)" }
            ?? selectedPreset.map { "\($0.name) (\($0.language))" }
            ?? settings.localMLXVoiceID
        let isCosyVoiceActive = activeModel.id == LocalTTSModelCatalog.cosyVoice305B.id
        let supportsVoiceCloning = LocalTTSModelCatalog.supportsVoiceCloning(modelID: activeModel.id)
        let installedCloningVariantID: String? = {
            let cloningModels = LocalTTSModelCatalog.all.filter {
                LocalTTSModelCatalog.supportsVoiceCloning(modelID: $0.id)
            }
            if let currentID = settings.localMLXModelVariantID,
               let match = cloningModels.lazy.flatMap(\.variants).first(where: {
                   $0.id == currentID && container.voiceModels.isInstalled($0)
               }) {
                return match.id
            }
            return cloningModels.lazy.flatMap(\.variants)
                .first { container.voiceModels.isInstalled($0) }?
                .id
        }()

        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Local voice model").font(.subheadline).foregroundStyle(Theme.textSecondary)
                    Text(installed.map { "\($0.model.displayName) · \($0.variant.quant.displayName)" }
                         ?? "Not downloaded")
                        .font(.caption)
                        .foregroundStyle(installed == nil ? Theme.fitAmber : Theme.textTertiary)
                }
                Spacer()
                Button("Models → Voice") {
                    container.requestedVoiceModelsFilter = true
                    container.navigationRequest = .models
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.accent)
                .buttonStyle(.plain)
            }

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Voice cloning").font(.subheadline).foregroundStyle(Theme.textSecondary)
                    Text(clonedVoices.isEmpty ? "Record or import 5–15s audio" : "\(clonedVoices.count) cloned voice(s) saved")
                        .font(.caption).foregroundStyle(Theme.textTertiary)
                }
                Spacer()
                Button(clonedVoices.isEmpty ? "Clone Voice" : "Manage") {
                    showVoiceCloneSheet = true
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.accent)
                .buttonStyle(.plain)
            }
            .sheet(isPresented: $showVoiceCloneSheet) {
                VoiceCloneSheet(
                    voiceClones: container.voiceClones,
                    settings: settings,
                    supportsVoiceCloning: supportsVoiceCloning,
                    installedCloningVariantID: installedCloningVariantID
                )
            }

            HStack {
                Text("Speaker").font(.subheadline).foregroundStyle(Theme.textSecondary)
                Spacer()
                Menu {
                    if !clonedVoices.isEmpty {
                        Section("Cloned Voices") {
                            ForEach(clonedVoices) { clone in
                                Button {
                                    settings.localMLXVoiceID = clone.id
                                } label: {
                                    let label = "🎙 \(clone.name)"
                                    if settings.localMLXVoiceID == clone.id {
                                        Label(label, systemImage: "checkmark")
                                    } else {
                                        Text(label)
                                    }
                                }
                            }
                        }
                    }
                    Section("Preset Voices") {
                        ForEach(presets) { preset in
                            Button {
                                settings.localMLXVoiceID = preset.id
                            } label: {
                                let label = "\(preset.name) · \(preset.language)"
                                if settings.localMLXVoiceID == preset.id {
                                    Label(label, systemImage: "checkmark")
                                } else {
                                    Text(label)
                                }
                            }
                        }
                    }
                } label: {
                    menuLabel(speakerLabel)
                }
            }

            if isCosyVoiceActive {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Flow steps").font(.subheadline).foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Text(flowStepsDescription(settings.localMLXFlowSteps))
                            .font(.caption)
                            .foregroundStyle(Theme.textTertiary)
                    }
                    Picker("Flow steps", selection: $settings.localMLXFlowSteps) {
                        Text("6 · Fast").tag(6)
                        Text("8 · Balanced").tag(8)
                        Text("10 · Quality").tag(10)
                    }
                    .pickerStyle(.segmented)
                }
            }

            batchLimitsFieldRow(binding: $settings.localMLXBatchLimits)

            if selectedClone != nil && !supportsVoiceCloning {
                Text("Cloned voices require CosyVoice3 0.5B or Qwen3-TTS 0.6B Base. Switch in Models → Voice.")
                    .font(.caption).foregroundStyle(Theme.fitAmber)
            }

            if installed == nil {
                Text("Download CosyVoice3 0.5B in Models → Voice. Best paired with Cloud LLM.")
                    .font(.caption).foregroundStyle(Theme.textTertiary)
            }
        }
    }

    private func batchLimitsFieldRow(binding: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Batch limits (1–5)").font(.subheadline).foregroundStyle(Theme.textSecondary)
                Spacer()
                Text(AppSettings.parsedLocalMLXBatchLimits(binding.wrappedValue)
                    .map(String.init)
                    .joined(separator: " · "))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.textTertiary)
            }
            TextField("24,28,38,55,75", text: binding)
                .textFieldStyle(.roundedBorder)
                .font(.subheadline.monospacedDigit())
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.numbersAndPunctuation)
                #endif
            Text("Max chars for batch #1–#4 and #5+ (comma-separated).")
                .font(.caption)
                .foregroundStyle(Theme.textTertiary)
        }
    }

    private func flowStepsDescription(_ steps: Int) -> String {
        switch steps {
        case 6: return "Faster response, slight detail trade-off"
        case 8: return "Good balance of speed & quality"
        default: return "Default full quality"
        }
    }

    private var selectedVoiceLabel: String {
        guard let id = settings.ttsVoiceIdentifier, !id.isEmpty else {
            return "Auto (match language)"
        }
        if let voice = availableVoices.first(where: { $0.id == id }) {
            return "\(voice.name) (\(voice.language))"
        }
        return "Custom voice"
    }

    private var speechVoicePickerRow: some View {
        HStack {
            Text("Voice").font(.subheadline).foregroundStyle(Theme.textSecondary)
            Spacer()
            Menu {
                Button {
                    settings.ttsVoiceIdentifier = nil
                } label: {
                    if settings.ttsVoiceIdentifier == nil {
                        Label("Auto (match language)", systemImage: "checkmark")
                    } else {
                        Text("Auto (match language)")
                    }
                }
                let languageGroups: [(title: String, prefix: String)] = [
                    ("Chinese", "zh"),
                    ("English", "en"),
                    ("Japanese", "ja"),
                    ("Korean", "ko"),
                ]
                ForEach(languageGroups, id: \.prefix) { group in
                    let voices = availableVoices.filter { $0.language.lowercased().hasPrefix(group.prefix) }
                    if !voices.isEmpty {
                        Section(group.title) {
                            ForEach(voices.prefix(15)) { voice in
                                Button {
                                    settings.ttsVoiceIdentifier = voice.id
                                } label: {
                                    let qualitySuffix = voice.qualityLabel.map { " · \($0)" } ?? ""
                                    let title = "\(voice.name) (\(voice.language)\(qualitySuffix))"
                                    if settings.ttsVoiceIdentifier == voice.id {
                                        Label(title, systemImage: "checkmark")
                                    } else {
                                        Text(title)
                                    }
                                }
                            }
                        }
                    }
                }
            } label: {
                menuLabel(selectedVoiceLabel)
            }
        }
    }

    private var isCompactionTargetMissing: Bool {
        !settings.isCompactionTargetAvailable
    }

    private var compactionModelLabel: String {
        switch settings.compactionModelTarget {
        case .followCurrent:
            return "Follow active model"
        case .shortcut(let id):
            if let svc = settings.shortcutsServices.first(where: { $0.id == id }) {
                return svc.name
            }
            return "Shortcut missing (reselect)"
        case .online(let serviceID):
            if let svc = settings.onlineServices.first(where: { $0.id == serviceID }) {
                return svc.name.isEmpty ? (svc.modelID ?? "Online API") : svc.name
            }
            return "Online service missing (reselect)"
        }
    }

    @ViewBuilder private var compactionModelPickerRow: some View {
        HStack {
            Text("Compaction model").font(.subheadline).foregroundStyle(Theme.textSecondary)
            Spacer()
            Menu {
                if isCompactionTargetMissing {
                    Button(role: .destructive) {
                        settings.compactionModelTarget = .followCurrent
                    } label: {
                        Label("Target unavailable — tap to reset", systemImage: "exclamationmark.triangle")
                    }
                    Divider()
                }

                Button {
                    settings.compactionModelTarget = .followCurrent
                } label: {
                    if settings.compactionModelTarget == .followCurrent {
                        Label("Follow active model", systemImage: "checkmark")
                    } else {
                        Text("Follow active model")
                    }
                }

                if !settings.shortcutsServices.isEmpty {
                    Divider()
                    ForEach(settings.shortcutsServices) { service in
                        Button {
                            settings.compactionModelTarget = .shortcut(id: service.id)
                        } label: {
                            let isSelected = settings.compactionModelTarget == .shortcut(id: service.id)
                            if isSelected {
                                Label("Shortcut: \(service.name)", systemImage: "checkmark")
                            } else {
                                Text("Shortcut: \(service.name)")
                            }
                        }
                    }
                }

                if !settings.onlineServices.isEmpty {
                    Divider()
                    ForEach(settings.onlineServices) { service in
                        Button {
                            settings.compactionModelTarget = .online(serviceID: service.id)
                        } label: {
                            let title = service.name.isEmpty ? (service.modelID ?? "Online") : service.name
                            let isSelected = settings.compactionModelTarget == .online(serviceID: service.id)
                            if isSelected {
                                Label("Online: \(title)", systemImage: "checkmark")
                            } else {
                                Text("Online: \(title)")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    if isCompactionTargetMissing {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                    }
                    Text(compactionModelLabel)
                    Image(systemName: "chevron.up.chevron.down").font(.caption2)
                }
                .foregroundStyle(isCompactionTargetMissing ? Color.orange : Theme.accent)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private var localModelLogsRow: some View {
        navRow("Local model request logs", subtitle: localLogsSummary, icon: "doc.text.magnifyingglass") {
            showLocalLogs = true
        }
    }

    private var localLogsSummary: String {
        let count = container.localModelLogs.entries.count
        return count == 0 ? "No logs recorded" : "\(count) logged"
    }

    // MARK: Generation & Engine

    private var samplingSection: some View {
        section("Generation & Engine", icon: "slider.horizontal.3") {
            sliderRow("Temperature", value: $settings.temperature, range: 0...1.5, step: 0.05, format: "%.2f")
            hairline
            sliderRow("Top-p", value: $settings.topP, range: 0...1, step: 0.01, format: "%.2f")
            hairline
            stepperRow("Max tokens", value: $settings.maxTokens, range: 128...4096, step: 128)
            hairline
            HStack {
                Text("Thinking budget").font(.subheadline).foregroundStyle(Theme.textSecondary)
                Spacer()
                Menu {
                    ForEach([256, 512, 1_024, 2_048, 4_096], id: \.self) { value in
                        Button("\(value) tokens") { settings.thinkingBudget = value }
                    }
                    Divider()
                    Button("Auto (up to Max tokens)") { settings.thinkingBudget = 0 }
                } label: {
                    menuLabel(settings.thinkingBudget == 0 ? "Auto" : "\(settings.thinkingBudget)")
                }
                .fixedSize()
            }
            if settings.openAIOnlineEnabled {
                hairline
                HStack {
                    Text("Online max output").font(.subheadline).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Menu {
                        Button("Auto (model max)") { settings.onlineMaxTokens = 0 }
                        Divider()
                        ForEach([512, 1_024, 2_048, 4_096, 8_192, 16_384, 32_768, 65_536],
                                id: \.self)
                        { value in
                            Button("\(value)") { settings.onlineMaxTokens = value }
                        }
                    } label: {
                        menuLabel(settings.onlineMaxTokens == 0 ? "Auto" : "\(settings.onlineMaxTokens)")
                    }
                    .fixedSize()
                }
            }
            hairline
            Button {
                withAnimation(Motion.spring) {
                    isAdvancedExpanded.toggle()
                }
            } label: {
                HStack {
                    Text("Advanced & Diagnostics")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.textPrimary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textTertiary)
                        .rotationEffect(.degrees(isAdvancedExpanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isAdvancedExpanded {
                hairline
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    stepperRow("Top-k", value: $settings.topK, range: 0...100, step: 5)
                    hairline
                    sliderRow("Repetition penalty", value: $settings.repetitionPenalty, range: 1...1.5, step: 0.01, format: "%.2f")
                    hairline
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("KV cache").font(.subheadline).foregroundStyle(Theme.textSecondary)
                            Spacer()
                            Menu {
                                Button("Full (unquantized)") { settings.kvBits = 0 }
                                Button("4-bit") { settings.kvBits = 4 }
                                Button("6-bit (K4+V8)") { settings.kvBits = 6 }
                                Button("8-bit") { settings.kvBits = 8 }
                            } label: {
                                menuLabel(settings.kvBits == 0 ? "Full"
                                     : settings.kvBits == 6 ? "6-bit (K4+V8)"
                                     : "\(settings.kvBits)-bit")
                            }
                            .fixedSize()
                        }
                        Text("8-bit recommended (balanced quality & RAM); 4-bit saves memory.")
                            .font(.caption).foregroundStyle(Theme.textTertiary)
                    }
                    hairline
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Speculative decoding").font(.subheadline).foregroundStyle(Theme.textSecondary)
                            Spacer()
                            Menu {
                                Button(SpeculativeMode.off.displayName) { settings.speculativeMode = .off }
                                Button(SpeculativeMode.promptLookup.displayName) { settings.speculativeMode = .promptLookup }
                                Button(SpeculativeMode.mtp.displayName) { settings.speculativeMode = .mtp }
                            } label: {
                                menuLabel(settings.speculativeMode.displayName)
                            }
                            .fixedSize()
                        }
                        Text("Accelerates generation speed via draft token speculation.")
                            .font(.caption).foregroundStyle(Theme.textTertiary)
                    }
                    hairline
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Prefill Batch").font(.subheadline).foregroundStyle(Theme.textSecondary)
                            Spacer()
                            Menu {
                                ForEach([256, 512, 1_024], id: \.self) { value in
                                    Button("\(value)") { settings.prefillBatchSize = value }
                                }
                            } label: {
                                menuLabel("\(settings.prefillBatchSize)")
                            }
                            .fixedSize()
                        }
                        Text("Larger batch speeds up prompt evaluation but increases peak memory.")
                            .font(.caption).foregroundStyle(Theme.textTertiary)
                    }
                    hairline
                    toggleRow(
                        "KV Checkpoints",
                        subtitle: "Cache KV snapshots to disk for instant multi-turn editing reuse.",
                        isOn: $settings.kvCheckpointsEnabled
                    )
                    hairline
                    toggleRow("Record local model logs", isOn: $settings.localModelLoggingEnabled)
                    hairline
                    localModelLogsRow
                }
            }
        }
    }

    // MARK: Context length

    /// Context is only meaningful **relative to a model**: the ladder stops at what the default model was
    /// trained for, and each rung carries the fit dot for this device — because the ceiling that actually
    /// binds is RAM, not the checkpoint. (A 9B trained to 256K still only fits ~16K on an 8 GB phone.)
    @ViewBuilder private var contextRow: some View {
        let online = container.chat.isOnlineActive
        let model = contextModel
        let options = online
            ? OnlineModelIdentity.contextLadder
            : (model.map { ContextPolicy.options(for: $0) } ?? ContextPolicy.ladder)
        let shown = online
            ? min(settings.onlineContextLength, OnlineModelIdentity.maximumContextTokens)
            : (model.map { ContextPolicy.effective(requested: settings.contextLength, model: $0) }
                ?? settings.contextLength)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Context length").font(.subheadline).foregroundStyle(Theme.textSecondary)
                Spacer()
                Menu {
                    ForEach(options, id: \.self) { n in
                        Button {
                            if online { settings.onlineContextLength = n } else { settings.contextLength = n }
                        } label: {
                            // The dot is the point: it says which rungs this device can actually hold.
                            Label(Format.shortCount(n), systemImage: fitSymbol(n))
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(Format.shortCount(shown)).font(.subheadline).foregroundStyle(Theme.accent)
                        Image(systemName: "chevron.up.chevron.down").font(.caption2)
                            .foregroundStyle(Theme.textTertiary)
                    }
                }
                .fixedSize()
            }
            Text(contextFootnote).font(.caption).foregroundStyle(Theme.textTertiary)
        }
    }

    /// The model the ladder is measured against — whatever a new chat will actually load (adopted too).
    private var contextModel: LLMModel? {
        container.models.active?.model ?? container.models.model(id: settings.defaultModelID)
    }

    /// Green / amber / red per rung. `.tight` alone isn't the answer — it's returned both for "runs, but
    /// deep into the budget" and for "that context is way over the ceiling", so ask `ContextPolicy.fits`.
    private func fitSymbol(_ n: Int) -> String {
        // Online inference owns no device KV cache: every rung up to the service window fits.
        if container.chat.isOnlineActive { return "circle.fill" }
        guard let model = contextModel else { return "circle" }
        let device = container.models.device
        let variant = AppSettings.preferredVariant(for: model, device: device,
                                                   preference: settings.enginePreference, context: n)
        if LLMMemoryGovernor.plan(model: model, variant: variant, device: device, context: n) == .comfortable {
            return "circle.fill"
        }
        return ContextPolicy.fits(model: model, variant: variant, device: device, context: n)
            ? "exclamationmark.circle" : "xmark.circle"
    }

    private var contextFootnote: String {
        if container.chat.isOnlineActive {
            return "Longer context uses more tokens on the service."
        }
        return "Longer context uses more memory and increases initial latency."
    }

    // MARK: App & System

    private var systemSection: some View {
        section("App & System", icon: "gearshape") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Appearance").font(.subheadline).foregroundStyle(Theme.textSecondary)
                Segmented(selection: $settings.appearance, options: AppearanceMode.allCases) { $0.label }
            }
            #if os(iOS)
            hairline
            toggleRow(
                "Keep screen awake",
                subtitle: "Prevent the device from sleeping while mobileLLM is in the foreground.",
                isOn: $settings.keepScreenAwake
            )
            hairline
            toggleRow(
                "Continue work in background (iOS 26)",
                subtitle: "Keep active generation runs processing after leaving the app.",
                isOn: Binding(
                    get: { settings.continuedProcessingEnabled },
                    set: { newValue in
                        settings.continuedProcessingEnabled = newValue
                        container.continuedProcessing.setEnabled(
                            newValue,
                            activeConversationID: container.chat.activeID
                        )
                    }
                )
            )
            if let status = continuedProcessingStatus {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(continuedProcessingHasError ? Theme.danger : Theme.textTertiary)
            }
            hairline
            toggleRow(
                "Quick notification assistant",
                subtitle: "Interactive notification for multi-turn chat when in background.",
                isOn: Binding(
                    get: { settings.quickNotificationEnabled },
                    set: { newValue in
                        settings.quickNotificationEnabled = newValue
                        if newValue {
                            Task { await QuickNotificationCoordinator.requestAuthorization() }
                        } else {
                            QuickNotificationCoordinator.dismissNotification()
                        }
                    }
                )
            )
            hairline
            toggleRow(
                "Picture-in-Picture floating window",
                subtitle: "Floating window showing live thinking and response.",
                isOn: Binding(
                    get: { settings.pipWindowEnabled },
                    set: { newValue in
                        settings.pipWindowEnabled = newValue
                        PiPCoordinator.shared.setEnabled(newValue)
                        if !newValue {
                            PiPCoordinator.shared.stopPiP()
                        }
                    }
                )
            )
            #endif
        }
    }

    #if os(iOS)
    private var continuedProcessingStatus: String? {
        let coordinator = container.continuedProcessing
        switch coordinator.phase {
        case .idle, .finished:
            return nil
        case .submitted:
            return "Waiting for the system to grant continued processing…"
        case .running:
            return "A run is continuing in the background; the system shows its progress."
        case .rejected(let diagnostic):
            return "Not started: \(diagnostic)"
        case .expired:
            return "The system ended background processing; the run is paused and can be resumed."
        case .cancelled:
            return "Background continuation was cancelled."
        }
    }

    private var continuedProcessingHasError: Bool {
        switch container.continuedProcessing.phase {
        case .rejected, .expired, .cancelled: true
        case .idle, .submitted, .running, .finished: false
        }
    }
    #endif

    // MARK: Data & Privacy

    private var privacySection: some View {
        section("Data & Privacy", icon: "lock.shield") {
            Text(privacyBlurb)
                .font(.caption).foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            row("Conversations on disk", Format.bytes(storageBytes))
            Divider().background(Theme.hairline)
            Button { Task { await exportAll() } } label: {
                HStack(spacing: Theme.Space.sm) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.subheadline).foregroundStyle(Theme.accent).frame(width: 22)
                    Text("Export all chats").font(.subheadline).foregroundStyle(Theme.textPrimary)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Divider().background(Theme.hairline)
            Button(role: .destructive) { confirmDeleteChats = true } label: {
                HStack(spacing: Theme.Space.sm) {
                    Image(systemName: "trash")
                        .font(.subheadline).foregroundStyle(Theme.danger).frame(width: 22)
                    Text("Delete all chats").font(.subheadline).foregroundStyle(Theme.danger)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Divider().background(Theme.hairline)
            Button { confirmEraseAll = true } label: {
                HStack(spacing: Theme.Space.sm) {
                    Image(systemName: "externaldrive.badge.xmark")
                        .font(.subheadline).foregroundStyle(Theme.accent).frame(width: 22)
                    Text("Erase all data").font(.subheadline).foregroundStyle(Theme.textPrimary)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var privacyBlurb: String {
        let base = "Your chats, prompts, and models stay on this device — no account and no telemetry."
        var additions: [String] = []
        if settings.toolsEnabled {
            additions.append("Tools allow the model to query external sources (web search, Wikipedia, MCP, system calendars) when invoked, including server-side native web search on enabled online services.")
        }
        if !settings.onlineServices.isEmpty {
            additions.append("Online model requests are sent to configured provider endpoints.")
        }
        if settings.sandboxEnabled && settings.sandboxConnection != nil {
            additions.append("OpenSandbox runs project code on your configured server.")
        }
        guard !additions.isEmpty else { return base }
        return base + " " + additions.joined(separator: " ")
    }

    // MARK: About

    private var aboutSection: some View {
        section("About", icon: "info.circle") {
            row("Version", appVersion)
            hairline
            row("Engine", "MLX · LLaMA")
            hairline
            Text("Private open-source LLM & agent for iOS/macOS.")
                .font(.caption).foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
    }

    private var appVersion: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return build.map { "\(short) (\($0))" } ?? short
    }

    // MARK: Actions

    private func deleteAllChats() {
        Task {
            do {
                try await container.deleteAllChats()
                storageBytes = await container.conversationStore.storageBytes()
                container.chat.showToast(Toast("All chats and attachments deleted", kind: .success))
            } catch {
                container.chat.showToast(Toast("Chats couldn't be deleted: \(error.localizedDescription)",
                                               kind: .error, autoDismiss: nil))
            }
        }
    }

    private func eraseAllAppData() {
        Task {
            do {
                try await container.eraseAllAppData()
                cloudTTSAPIKey = ""
                storageBytes = 0
                container.chat.showToast(Toast("All mobileLLM data erased", kind: .success))
            } catch {
                eraseError = error.localizedDescription
                storageBytes = await container.conversationStore.storageBytes()
            }
        }
    }

    private func exportAll() async {
        // MVP export: copy a JSON bundle of every chat to the clipboard. File/share export is TODO(v1.0).
        let convos = await container.conversationStore.loadAllLive()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(convos), let json = String(data: data, encoding: .utf8) {
            Clipboard.copy(json)
            container.chat.showToast(Toast("Copied \(convos.count) chats as JSON", kind: .success))
        }
    }

    // MARK: Builders

    private var hairline: some View {
        Divider().background(Theme.hairline)
    }

    private func navRow(
        _ title: String,
        subtitle: String? = nil,
        icon: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: Theme.Space.sm) {
                Image(systemName: icon)
                    .font(.subheadline).foregroundStyle(Theme.accent).frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline).foregroundStyle(Theme.textPrimary)
                    if let subtitle {
                        Text(subtitle).font(.caption).foregroundStyle(Theme.textTertiary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.textTertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func toggleRow(_ title: String, subtitle: String? = nil, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            if let subtitle {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline).foregroundStyle(Theme.textPrimary)
                    Text(subtitle).font(.caption).foregroundStyle(Theme.textTertiary)
                }
            } else {
                Text(title).font(.subheadline).foregroundStyle(Theme.textPrimary)
            }
        }
        .tint(Theme.accent)
    }

    private func menuLabel(_ text: String) -> some View {
        HStack(spacing: 4) {
            Text(text)
                .font(.subheadline)
                .foregroundStyle(Theme.accent)
                .lineLimit(1)
            Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(Theme.textTertiary)
        }
    }

    private func sectionLabel(_ title: String, icon: String) -> some View {
        Label { Text(title.uppercased()) } icon: { Image(systemName: icon) }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Theme.textTertiary)
            .accessibilityAddTraits(.isHeader)
    }

    private func section(_ title: String, icon: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            sectionLabel(title, icon: icon)
            VStack(alignment: .leading, spacing: Theme.Space.md) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
                .studioCard()
        }
    }

    private func row(_ key: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.md) {
            Text(key).font(.subheadline).foregroundStyle(Theme.textSecondary)
            Spacer(minLength: Theme.Space.md)
            Text(value).font(.subheadline).foregroundStyle(Theme.textPrimary)
                .multilineTextAlignment(.trailing).textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(key).accessibilityValue(value)
    }

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>,
                           step: Double, format: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.subheadline).foregroundStyle(Theme.textSecondary)
                Spacer()
                Text(String(format: format, value.wrappedValue))
                    .font(.caption.monospacedDigit()).foregroundStyle(Theme.textPrimary)
            }
            Slider(value: value, in: range, step: step).tint(Theme.accent)
                .accessibilityLabel(title)
                .accessibilityValue(String(format: format, value.wrappedValue))
        }
    }

    private func stepperRow(_ title: String, value: Binding<Int>, range: ClosedRange<Int>, step: Int) -> some View {
        Stepper(value: value, in: range, step: step) {
            HStack {
                Text(title).font(.subheadline).foregroundStyle(Theme.textSecondary)
                Spacer()
                Text("\(value.wrappedValue)").font(.caption.monospacedDigit()).foregroundStyle(Theme.textPrimary)
            }
        }
        .accessibilityValue("\(value.wrappedValue)")
    }
}

private struct ShortcutsServicesSheet: View {
    @Bindable var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @State private var showAdd = false
    @State private var newShortcutName = ""
    @State private var newShortcutTarget = ""
    @FocusState private var isFieldFocused: Bool

    private var canAdd: Bool {
        !newShortcutName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !newShortcutTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Passes message in 'msg' (and image in 'fileName') to Apple Shortcuts, with automatic tool calling loop support.")
                    .font(.caption).foregroundStyle(Theme.textSecondary)

                if settings.shortcutsServices.isEmpty {
                    emptyState
                } else {
                    ForEach(settings.shortcutsServices) { service in
                        shortcutRow(service)
                    }
                }

                if showAdd {
                    addCard
                } else {
                    Button {
                        showAdd = true
                    } label: {
                        Label("Add a shortcut model", systemImage: "plus.circle.fill")
                            .font(.subheadline.weight(.medium)).foregroundStyle(Theme.accent)
                            .frame(maxWidth: .infinity).padding(.vertical, Theme.Space.md)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).strokeBorder(Theme.hairline))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(Theme.Space.lg)
            .frame(maxWidth: 640).frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.bg)
        .navigationTitle("Shortcuts models")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: Theme.Space.sm) {
            Image(systemName: "command")
                .font(.largeTitle).foregroundStyle(Theme.textTertiary)
            Text("No shortcut models configured").font(.subheadline.weight(.medium)).foregroundStyle(Theme.textSecondary)
            Text("Add a model backed by an Apple Shortcut to run actions or forward prompts.")
                .font(.caption).foregroundStyle(Theme.textTertiary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.vertical, Theme.Space.xl)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).strokeBorder(Theme.hairline))
    }

    private func shortcutRow(_ service: ShortcutsService) -> some View {
        HStack(spacing: Theme.Space.md) {
            Image(systemName: "command")
                .font(.subheadline)
                .foregroundStyle(Theme.accent)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(service.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.textPrimary)
                Text("Shortcut: \(service.shortcutName)")
                    .font(.caption)
                    .foregroundStyle(Theme.textTertiary)
            }
            Spacer()
            Button(role: .destructive) {
                settings.removeShortcutsService(id: service.id)
            } label: {
                Image(systemName: "trash")
                    .font(.subheadline)
                    .foregroundStyle(Theme.danger)
            }
            .buttonStyle(.plain)
        }
        .padding(Theme.Space.md)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).strokeBorder(Theme.hairline))
    }

    private var addCard: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("NEW SHORTCUT MODEL").font(.caption2.weight(.semibold)).foregroundStyle(Theme.textTertiary)
            TextField("Model name (e.g. 豆包)", text: $newShortcutName)
                .font(.subheadline)
                .textFieldStyle(.plain)
                .padding(Theme.Space.sm)
                .background(Theme.surface2, in: RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous).strokeBorder(Theme.hairline))
                .focused($isFieldFocused)

            TextField("Shortcut (e.g. 发消息问豆包)", text: $newShortcutTarget)
                .font(.subheadline)
                .textFieldStyle(.plain)
                .padding(Theme.Space.sm)
                .background(Theme.surface2, in: RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous).strokeBorder(Theme.hairline))
                .focused($isFieldFocused)

            HStack {
                Button("Cancel") {
                    newShortcutName = ""
                    newShortcutTarget = ""
                    showAdd = false
                    isFieldFocused = false
                }
                .buttonStyle(.plain)
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)

                Spacer()

                Button {
                    let name = newShortcutName.trimmingCharacters(in: .whitespacesAndNewlines)
                    let target = newShortcutTarget.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty, !target.isEmpty else { return }
                    settings.upsertShortcutsService(ShortcutsService(name: name, shortcutName: target))
                    newShortcutName = ""
                    newShortcutTarget = ""
                    showAdd = false
                    isFieldFocused = false
                } label: {
                    Text("Add")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(canAdd ? Theme.accent : Theme.textTertiary)
                }
                .buttonStyle(.plain)
                .disabled(!canAdd)
            }
            .padding(.top, 4)
        }
        .padding(Theme.Space.md)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).strokeBorder(Theme.hairline))
    }
}

#if os(macOS)
/// The content of the macOS Settings scene (⌘,). Public so the App's `Settings { }` scene can host the
/// (internal) `SettingsView` with the app's tint + appearance applied. `NavigationStack` gives the sheets
/// it presents (MCP servers) a bar to hang their Done button on.
public struct MacSettingsWindow: View {
    private let container: AppContainer
    public init(container: AppContainer) { self.container = container }
    public var body: some View {
        NavigationStack {
            SettingsView(container: container)
        }
        .frame(minWidth: 480, minHeight: 560)
        .tint(Theme.accent)
        .background(Theme.bg)
        .preferredColorScheme(container.settings.appearance.colorScheme)
    }
}
#endif

#if DEBUG
#Preview("Settings") {
    SettingsView(container: AppContainer.preview())
}
#endif
