// SPDX-License-Identifier: MIT

import SwiftUI
import AppRuntime
import MobileLLMUI
import LLMCore
import LLMEngineMLX
import LLMEngineLlama
import LLMEngineApple
import TTSEngineMLX
import AgentContracts
import AgentRuntime
#if os(iOS)
import UserNotifications
import UIKit
#endif


#if DEBUG && os(macOS)
import AppKit

/// Opt-in, in-process Mac screenshot configuration. Rendering the target window's own view hierarchy
/// avoids depending on the active display, Spaces, screen-capture permission, or which of several remote
/// monitors happens to be focused. Normal launches do not create this request and pay no runtime cost.
private struct MacScreenshotRequest {
    let outputURL: URL
    let errorURL: URL
    let section: AppSection
    let appearance: AppearanceMode?

    static func current(environment: [String: String] = ProcessInfo.processInfo.environment)
        -> MacScreenshotRequest? {
        guard let outputPath = environment["MOBILELLM_MAC_SCREENSHOT_PATH"], !outputPath.isEmpty else {
            return nil
        }
        let outputURL = URL(fileURLWithPath: outputPath).standardizedFileURL
        let errorPath = environment["MOBILELLM_MAC_SCREENSHOT_ERROR_PATH"]
        let errorURL = errorPath.map { URL(fileURLWithPath: $0).standardizedFileURL }
            ?? outputURL.appendingPathExtension("error.txt")
        let section = environment["MOBILELLM_MAC_SCREENSHOT_SECTION"]
            .flatMap(AppSection.init(rawValue:)) ?? .chat
        let appearance: AppearanceMode? = switch environment["MOBILELLM_MAC_SCREENSHOT_APPEARANCE"] {
        case "light": .light
        case "dark": .dark
        case "system": .system
        default: nil
        }
        return MacScreenshotRequest(outputURL: outputURL, errorURL: errorURL,
                                    section: section, appearance: appearance)
    }
}

/// Captures the largest app window from inside the process. `screencapture` and CGWindow snapshots can
/// omit privacy-protected SwiftUI windows, especially over remote desktop; an NSView cache is independent
/// of window-sharing flags, active Spaces, physical monitor geometry, and frontmost-app state.
@MainActor
private enum MacWindowSnapshotter {
    static func capture(_ request: MacScreenshotRequest) async {
        // Bootstrap has completed before this method starts. Let SwiftUI commit that observable state,
        // initial navigation, and sidebar animation before sampling rendered pixels.
        try? await Task.sleep(for: .milliseconds(700))
        var previousBounds: CGRect?
        var previousPNG: Data?
        var stablePasses = 0
        for _ in 0..<100 {
            guard !Task.isCancelled else { return }
            guard let window = captureWindow(), let contentView = window.contentView else {
                try? await Task.sleep(for: .milliseconds(50))
                continue
            }
            let targetView = contentView.superview ?? contentView
            window.layoutIfNeeded()
            targetView.layoutSubtreeIfNeeded()
            targetView.displayIfNeeded()
            let bounds = targetView.bounds.integral
            guard bounds.width >= 640, bounds.height >= 480 else {
                stablePasses = 0
                try? await Task.sleep(for: .milliseconds(50))
                continue
            }
            if bounds != previousBounds {
                previousBounds = bounds
                previousPNG = nil
                stablePasses = 0
            }
            do {
                let png = try renderPNG(targetView)
                if png == previousPNG {
                    stablePasses += 1
                } else {
                    previousPNG = png
                    stablePasses = 0
                }
                // Stable geometry alone is insufficient: async bootstrap can change the content without
                // resizing the window. Publish only after three identical rendered frames.
                if stablePasses >= 2 {
                    try FileManager.default.createDirectory(
                        at: request.outputURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true)
                    try png.write(to: request.outputURL, options: .atomic)
                    return
                }
            } catch {
                report(error, to: request.errorURL)
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        report(MacScreenshotError.windowNeverSettled, to: request.errorURL)
    }

    private static func captureWindow() -> NSWindow? {
        NSApplication.shared.windows
            .filter { window in
                guard window.isVisible, let content = window.contentView else { return false }
                return content.bounds.width >= 640 && content.bounds.height >= 480
            }
            .max { lhs, rhs in lhs.frame.width * lhs.frame.height < rhs.frame.width * rhs.frame.height }
    }

    private static func renderPNG(_ view: NSView) throws -> Data {
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw MacScreenshotError.bitmapAllocationFailed
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw MacScreenshotError.pngEncodingFailed
        }
        return png
    }

    private static func report(_ error: Error, to errorURL: URL) {
        let message = "macOS screenshot failed: \(error.localizedDescription)\n"
        do {
            try FileManager.default.createDirectory(at: errorURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data(message.utf8).write(to: errorURL, options: .atomic)
        } catch {
            print(message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}

private enum MacScreenshotError: LocalizedError {
    case windowNeverSettled
    case bitmapAllocationFailed
    case pngEncodingFailed

    var errorDescription: String? {
        switch self {
        case .windowNeverSettled: "the app window did not reach a stable capture size"
        case .bitmapAllocationFailed: "AppKit could not allocate a window bitmap"
        case .pngEncodingFailed: "AppKit could not encode the window bitmap as PNG"
        }
    }
}
#endif

#if os(iOS)
@MainActor
private final class QuickReplyTaskBox {
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    private var completion: (() -> Void)?
    private var isEnded = false

    init(completion: @escaping () -> Void) {
        self.completion = completion
        self.identifier = UIApplication.shared.beginBackgroundTask(withName: "mobileLLM.quickReply") { [weak self] in
            Task { @MainActor [weak self] in
                self?.end()
            }
        }
    }

    func end() {
        guard !isEnded else { return }
        isEnded = true
        if identifier != .invalid {
            UIApplication.shared.endBackgroundTask(identifier)
            identifier = .invalid
        }
        completion?()
        completion = nil
    }
}

@MainActor
final class AppNotificationDelegate: NSObject, @preconcurrency UNUserNotificationCenterDelegate {
    private weak var container: AppContainer?

    init(container: AppContainer) {
        self.container = container
        super.init()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // 快捷指令内部任务通知（task_...），绝对静默，绝不弹出横幅打扰
        if notification.request.identifier.hasPrefix("task_") {
            completionHandler([])
            return
        }

        // 快捷助手通知（在上滑退出过渡期或后台刷新时到达）：正常弹出横幅并展示在通知列表
        if notification.request.identifier == QuickNotificationCoordinator.notificationIdentifier {
            completionHandler([.banner, .list])
            return
        }

        completionHandler([])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        guard let container else {
            completionHandler()
            return
        }

        let actionID = response.actionIdentifier
        if actionID == UNNotificationDefaultActionIdentifier {
            container.navigationRequest = .chat
            completionHandler()
            return
        }

        let isClipboardAction = (actionID == QuickNotificationCoordinator.explainClipboardActionIdentifier)
        let isCopyAction = (actionID == QuickNotificationCoordinator.copyActionIdentifier)
        let textInput = (response as? UNTextInputNotificationResponse)?.userText.trimmingCharacters(in: .whitespacesAndNewlines)

        if isCopyAction {
            let textToCopy = (response.notification.request.content.userInfo["full_text"] as? String)
                ?? response.notification.request.content.body
            if !textToCopy.isEmpty {
                let bgTask = UIApplication.shared.beginBackgroundTask(withName: "mobilellm.copy_reply") {}
                UIPasteboard.general.setValue(textToCopy, forPasteboardType: "public.utf8-plain-text")
                UIPasteboard.general.string = textToCopy
                QuickNotificationCoordinator.postCopiedNotification(text: textToCopy)
                Task { @MainActor in
                    // 缓冲 150ms 确保跨进程 XPC 写入系统 pasteboardd 完成，避免进程被 iOS 瞬间冻结挂起
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    if bgTask != .invalid {
                        UIApplication.shared.endBackgroundTask(bgTask)
                    }
                    completionHandler()
                }
                return
            }
            completionHandler()
            return
        }

        let promptToSend: String?
        if isClipboardAction {
            container.navigationRequest = .chat
            if let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !clip.isEmpty {
                promptToSend = "请简要解析并总结以下内容：\n\n\(clip)"
            } else {
                QuickNotificationCoordinator.postEmptyClipboardNotification()
                completionHandler()
                return
            }
        } else if let textInput, !textInput.isEmpty {
            promptToSend = textInput
        } else {
            completionHandler()
            return
        }

        guard let prompt = promptToSend, !container.voiceChat.isActive else {
            completionHandler()
            return
        }

        let taskBox = QuickReplyTaskBox(completion: completionHandler)

        if container.settings.quickNotificationEnabled && !container.voiceChat.isActive {
            // 快捷指令模式下先派发 Task 触发通知，再弹出思考中横幅，保持“先Task弹窗再思考中弹窗”的顺畅时序
            if !container.chat.isShortcutsActive {
                QuickNotificationCoordinator.postThinkingNotification()
            }
        }
        if container.settings.pipWindowEnabled && !container.voiceChat.isActive {
            PiPCoordinator.shared.setEnabled(true)
            PiPCoordinator.shared.update(status: .thinking, text: "正在思考生成中，请稍候...")
            PiPCoordinator.shared.startPiP()
        }

        let previousHandler = container.chat.onGenerationFinished
        container.chat.onGenerationFinished = { text in
            previousHandler?(text)
            taskBox.end()
        }

        Task { @MainActor [weak container] in
            guard let container else {
                taskBox.end()
                return
            }
            await container.bootstrap()
            container.chat.send(prompt)
        }
    }
}
#endif

/// App assembly: a `RoutingEngine` fronting the three concrete engines (MLX-fork, llama.cpp, and Apple's
/// system model) and the resumable `ModelDownloader` are injected into the `AppContainer` composition root
/// here; everywhere else runs against the `LLMEngine` protocol. The router loads each variant on the engine
/// its `backend` names and keeps at most one resident, so switching engines never doubles memory.
@main
struct MobileLLMApp: App {
    @State private var container: AppContainer
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @State private var lifecycleMonitor: iOSSceneLifecycleMonitor?
    @State private var notificationDelegate: AppNotificationDelegate?
    #if canImport(ActivityKit)
    @State private var voiceLiveActivityBridge: VoiceLiveActivityBridge?
    #endif
    #endif
    #if DEBUG && os(macOS)
    private let macScreenshotRequest = MacScreenshotRequest.current()
    #endif
    #if DEBUG && os(iOS)
    private let deviceE2E = DeviceE2EConfiguration.current()
    #endif

    init() {
        // Clean up any stale KV checkpoint files left behind by unexpected termination (e.g. Jetsam).
        LlamaEngine.cleanupResidualCheckpoints()

        // Device-test harness opt-out for cooperative thermal pacing (production never sets this).
        if ProcessInfo.processInfo.environment["MOBILELLM_DISABLE_THERMAL"] == "1" {
            ThermalGovernor.isPacingEnabled = false
        }
        // Multi-GB weights live under Documents/models (visible in iOS Files app & USB sharing,
        // excluded from iCloud backup, and migrated from legacy Application Support if present).
        // UI test sessions use an isolated storage root when opted-in.
        let defaultBase = URL.applicationSupportDirectory.appending(path: "mobileLLM", directoryHint: .isDirectory)
        let testStorage = UITestStorageScope.current(relativeTo: defaultBase)
        let base = testStorage?.root ?? Self.setupModelStorageBase()
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let downloader = ModelDownloader(downloadBase: base)
        // App.init runs on the main thread; adopt that isolation to build the @MainActor container.
        // The Apple engine is registered unconditionally, even on an OS with no FoundationModels: it owns
        // no weights and costs nothing to hold, and being present is what lets the Models card say WHY the
        // system model can't run instead of the UI having to guess.
        let engine = RoutingEngine(engines: [
            .mlx: MLXLLMEngine(),
            .llamaCpp: LlamaEngine(),
            .apple: AppleLLMEngine(),
        ])
        // The privacy-gated tool adapters are wired here (the composition root for platform frameworks,
        // like the engines above): construction is cheap and prompts for nothing — EventKit/CoreLocation
        // only ask for access lazily, on the first tool call, and only if the user enabled that tool.
        #if canImport(EventKit)
        let eventStore: (any EventStoring)? = EventKitStore()
        #else
        let eventStore: (any EventStoring)? = nil
        #endif
        #if canImport(CoreLocation)
        let locationProvider: (any LocationProviding)? = CoreLocationProvider()
        #else
        let locationProvider: (any LocationProviding)? = nil
        #endif
        #if canImport(UserNotifications)
        let shortcutExecutor: (any ShortcutAutomationExecuting)? = ShortcutAutomationService()
        #else
        let shortcutExecutor: (any ShortcutAutomationExecuting)? = nil
        #endif
        let container = MainActor.assumeIsolated {
            #if os(iOS)
            // Production finite drain lease over UIApplication.beginBackgroundTask (spec §19.1).
            let lifecycle = LifecycleCoordinator(drainProvider: UIKitBackgroundDrainProvider())
            #else
            let lifecycle = LifecycleCoordinator()
            #endif
            let continuedProcessing = ContinuedProcessingCoordinator()
            let container = AppContainer(
                engine: engine,
                downloadBase: base,
                downloader: { repoId, revision, globs, progress in
                    _ = try await downloader.download(repoId: repoId, revision: revision,
                                                      matching: globs, progress: progress)
                },
                settings: testStorage.map { AppSettings(defaults: $0.defaults,
                    keychain: KeychainBox(service: $0.defaultsDomain + ".settings")) },
                conversationStore: testStorage.map { ConversationStore(directory: $0.root.appending(path: "conversations")) },
                // The model layer is engine-free, so only this layer can ask the OS about its own model.
                // This IS the system model's install state: available ⇒ ready to use, nothing downloaded.
                systemModelProbe: { AppleSystemModel.status() },
                eventStore: eventStore,
                locationProvider: locationProvider,
                shortcutExecutor: shortcutExecutor,
                openAICredentials: testStorage.map { KeychainOpenAICredentialStore(service: $0.credentialService) },
                lifecycle: lifecycle,
                continuedProcessing: continuedProcessing,
                mcpDiscovery: testStorage.map { MCPDiscoveryCache(defaults: $0.defaults) } ?? .shared
            )
            #if os(iOS)
            let beforeLocalTTSSynthesis: (@MainActor @Sendable () async -> Void)? = { [weak container] in
                guard let container,
                      !container.chat.isStreaming,
                      container.models.engineResident else { return }
                await container.models.suspend()
                container.syncActive()
            }
            #else
            let beforeLocalTTSSynthesis: (@MainActor @Sendable () async -> Void)? = nil
            #endif
            container.speech.localMLXEngine = MLXTTSEngine(
                voiceModels: container.voiceModels,
                settings: container.settings,
                voiceClones: container.voiceClones,
                onBeforeSynthesis: beforeLocalTTSSynthesis
            )
            return container
        }
        container.mcpDiscovery.setCredentialResolver { server in
            try? KeychainBox(service: AppSettings.defaultKeychainService)
                .readString(account: server.url)
        }
        // Weight unloading is independent of agent assembly. If assembly later fails, sending is
        // fail-closed, but the app can still release any selected model cleanly.
        container.lifecycle.suspendModel = { [weak container] in
            container?.suspendModel()
        }
        // Online Responses config box: the provider reads it on worker threads; the app refreshes the
        // non-secret values from Settings on the main actor at every submission.
        let onlineConfigBox = OpenAIOnlineConfigurationBox(
            baseURL: container.settings.openAIBaseURL,
            modelID: container.settings.openAIModelID,
            maximumOutputTokens: container.settings.onlineActiveService?.maximumOutputTokens,
            disableAutoRetry: container.settings.onlineActiveService?.disableAutoRetry ?? false,
            credentials: container.openAICredentials
        )
        let sandboxConfigBox = OpenSandboxConfigurationBox()
        container.settings.onSandboxConfigurationChanged = { [weak container] in
            guard let container else { return }
            sandboxConfigBox.update(connection: container.settings.sandboxConnection,
                key: try? container.settings.sandboxAPIKey())
        }
        container.settings.onSandboxConfigurationChanged?()
        #if DEBUG
        if ProcessInfo.processInfo.environment["MOBILELLM_DEVICE_E2E"] == "1",
           let path = ProcessInfo.processInfo.environment["MOBILELLM_SANDBOX_CONFIG_PATH"] {
            // Explicit real-service integration only. It performs the same authenticated capability
            // check as Settings; normal launches never probe or configure an execution environment.
            Task { @MainActor [weak container] in
                do {
                    struct Configuration: Decodable { let endpoint: String; let apiKey: String }
                    let config = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
                    let connection = try await OpenSandboxHTTPClient.connect(endpoint: config.endpoint, apiKey: config.apiKey)
                    try container?.settings.configureSandbox(connection, apiKey: config.apiKey)
                } catch {
                    container?.recordAgentRuntimeFailure(error)
                }
            }
        }
        #endif
        #if DEBUG
        // Local OpenAI-compatible service config: the developer stores it once at
        // ~/.mobilellm/openai.json (outside the repo); the macOS DEBUG app reads it directly, and the
        // simulator/device test runners inject the same values through launch environment variables,
        // which this block applies with env winning over the file. The key then goes into the device
        // Keychain store; base URL and model are non-secret settings.
        do {
            var config = OpenAILocalConfigLoader.loadDefault()
                ?? OpenAILocalConfig(
                    apiKey: "",
                    baseURL: OpenAIServiceConfiguration.defaultBaseURL
                )
            OpenAILocalConfigLoader.applyEnvironment(
                ProcessInfo.processInfo.environment,
                to: &config
            )
            if !config.apiKey.isEmpty {
                try? container.openAICredentials.saveAPIKey(config.apiKey)
            }
            if let baseURL = OpenAIServiceConfiguration.normalizedBaseURL(config.baseURL) {
                container.settings.openAIBaseURL = baseURL
            }
            if let model = config.model, !model.isEmpty {
                container.settings.openAIModelID = model
            }
            // DEBUG convenience for simulator/device E2E: an embedded config with a model is a
            // complete online service, so arm it instead of leaving the toggle off and forcing every
            // test run through Settings. Production builds never contain this block.
            if !config.apiKey.isEmpty, let model = config.model, !model.isEmpty {
                container.settings.openAIOnlineEnabled = true
            }
        }
        #endif
        // Rehydrate every configuration identity a durable run can legitimately reference after a
        // relaunch. If the service was deleted or its endpoint changed, the old identity is absent and
        // recovery fails closed instead of redirecting data. Reasoning effort has three finite values.
        for service in container.settings.onlineServices {
            for effort in ReasoningEffort.allCases {
                for injectNativeWebSearch in (service.supportsNativeWebSearch ? [false, true] : [false]) {
                    onlineConfigBox.update(
                        serviceID: service.id,
                        baseURL: service.baseURL,
                        modelID: service.modelID,
                        reasoningEffort: effort,
                        maximumOutputTokens: service.maximumOutputTokens,
                        disableAutoRetry: service.disableAutoRetry,
                        supportsVision: service.supportsVision,
                        injectNativeWebSearch: injectNativeWebSearch
                    )
                }
            }
        }
        // Attach the durable agent runtime (spec §6 / §20): SQLite journal, artifact store, local
        // model providers over the same routing engine, and the run store the UI projects. A failure
        // is visible and fail-closed; production never silently changes to the legacy tool loop.
        MainActor.assumeIsolated {
            container.runtimeBootstrap = {
            #if os(iOS)
            // Register the iOS 26 continued-processing launch handler (spec §19.2). The wildcard
            // identifier must match BGTaskSchedulerPermittedIdentifiers in Info.plist.
            if #available(iOS 26.0, *) {
                let prefix = "\(Bundle.main.bundleIdentifier ?? "wang.wangdongdong.mobileLLM").continuedProcessing"
                let scheduler = BGContinuedProcessingSchedulerAdapter(identifierPrefix: prefix)
                container.continuedProcessing.scheduler = scheduler
                container.continuedProcessing.journal = { message in
                    AgentRuntimeAssembly.logger(message)
                }
                scheduler.register(identifier: "\(prefix).*") { [weak container] task in
                    guard let container else {
                        task.setTaskCompleted(success: false)
                        return
                    }
                    if let box = task as? BGContinuedProcessingTaskHandleBox {
                        box.onExpirationForwarded = { [weak container] in
                            container?.continuedProcessing.handleExpiration()
                        }
                    }
                    guard let conversationID = ContinuedProcessingCoordinator.conversationID(
                        fromIdentifier: task.identifier,
                        prefix: prefix
                    ) else {
                        task.setTaskCompleted(success: false)
                        return
                    }
                    container.continuedProcessing.handleTask(task, conversationID: conversationID)
                }
            }
            #endif
            let webSearchSession = agentRuntimeURLSession()
            let sharedOnlineDialects = OnlineDialectCache()
            let webSearchClient = OnlineCompletionClient(
                session: webSearchSession,
                dialects: sharedOnlineDialects
            )
            let visionClient = OnlineCompletionClient(
                session: webSearchSession === URLSession.shared
                    ? OnlineCompletionClient.longTimeoutSession
                    : webSearchSession,
                dialects: sharedOnlineDialects
            )
            do {
                let assembly = try AgentRuntimeAssembly(
                    engine: container.engine,
                    downloadBase: base,
                    conversationDirectory: container.conversationStore.directory,
                    models: container.models.allModels,
                    snapshot: { [weak container] conversationID, userTurnID, text, imageRefs in
                        if let template = AppWorkflowSnapshotRegistry.shared.template(
                            conversationID: conversationID,
                            userTurnID: userTurnID
                        ) {
                            return template.withText(text)
                        }
                        guard let container else { return nil }
                        return makeAgentSnapshot(
                            container: container,
                            conversationID: conversationID,
                            userTurnID: userTurnID,
                            text: text,
                            imageRefs: imageRefs,
                            downloadBase: base,
                            onlineConfigBox: onlineConfigBox
                        )
                    },
                    memoryStore: container.chat.memoryBook?.store,
                    eventStore: container.toolEventStore,
                    locationProvider: container.toolLocationProvider,
                    shortcutExecutor: container.toolShortcutExecutor,
                    mcpDiscovery: container.mcpDiscovery,
                    session: agentRuntimeURLSession(),
                    onlineConfiguration: { onlineConfigBox.configuration(for: $0) },
                    remoteWebSearchBackend: { [weak container] in
                        await MainActor.run {
                            guard let container,
                                  let service = container.settings.webSearchOnlineService,
                                  let url = URL(string: service.baseURL),
                                  let destination = try? AppToolV2Support.hostOnlyDestination(url) else {
                                return nil
                            }
                            let credentials = container.openAICredentials
                            return RemoteWebSearchBackend(destination: destination) { query in
                                guard let apiKey = try credentials.loadAPIKey(serviceID: service.id),
                                      !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                                    throw NSError(
                                        domain: "mobileLLM.webSearch",
                                        code: 1,
                                        userInfo: [
                                            NSLocalizedDescriptionKey:
                                                "Missing API key for cloud web search service '\(service.name)'."
                                        ]
                                    )
                                }
                                return try await webSearchClient.webSearch(
                                    service: service,
                                    apiKey: apiKey,
                                    query: query
                                )
                            }
                        }
                    },
                    imageGenerationBackend: { [weak container] in
                        await MainActor.run { () -> ImageGenerationBackend? in
                            guard let container else { return nil }
                            let settings = container.settings
                            let formatOutput: @Sendable (OnlineCompletionClient.GeneratedImagePayload) -> String = { payload in
                                switch payload {
                                case .base64(let data):
                                    if let saved = MarkdownImageDiskStore.persistBase64(data: data) {
                                        return "Image generated successfully.\n\n![Generated image](mobilellm-image://\(saved.lastPathComponent))"
                                    }
                                    return "Image generated successfully."
                                case .remoteURL(let url):
                                    return "Image generated successfully.\n\n![Generated image](\(url.absoluteString))"
                                }
                            }
                            switch settings.imageGenBackendKind {
                            case .mcp:
                                guard let parsed = ImageGenerationBackend.parseMCPToolSpec(settings.imageGenMCPTool),
                                      let server = settings.mcpServers.first(where: {
                                          $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
                                              .caseInsensitiveCompare(parsed.serverName) == .orderedSame
                                      }),
                                      let destination = try? ExternalDestination(
                                          kind: .mcpServer,
                                          normalizedIdentity: server.stableID.uuidString
                                      )
                                else { return nil }
                                let spec = container.mcpDiscovery.specs(serverStableID: server.stableID).first(where: {
                                    $0.name == parsed.toolName
                                })
                                let resolvedServer = container.mcpDiscovery.server(serverStableID: server.stableID) ?? server
                                return ImageGenerationBackend(destination: destination) { args in
                                    let resolvedArgs = ImageGenerationArguments(
                                        prompt: args.prompt,
                                        width: args.width,
                                        height: args.height,
                                        numInferenceSteps: args.numInferenceSteps,
                                        seed: args.seed,
                                        randomizeSeed: args.randomizeSeed,
                                        imageURL: OnlineCompletionClient.resolveWireImageURL(args.imageURL)
                                    )
                                    let payloadDict = ImageGenerationBackend.adaptMCPImageArguments(
                                        resolvedArgs,
                                        schemaJSON: spec?.inputSchemaJSON
                                    )
                                    let data = try JSONSerialization.data(withJSONObject: payloadDict)
                                    let argsJSON = String(data: data, encoding: .utf8) ?? "{}"
                                    let raw = try await MCPClient(server: resolvedServer).call(
                                        name: parsed.toolName,
                                        argumentsJSON: argsJSON
                                    )
                                    if let extracted = OnlineCompletionClient.extractImagePayload(fromText: raw) {
                                        return formatOutput(extracted)
                                    }
                                    return raw
                                }
                            case .cloudModel:
                                guard let service = settings.imageGenOnlineService,
                                      let url = URL(string: service.baseURL),
                                      let destination = try? AppToolV2Support.hostOnlyDestination(url)
                                else { return nil }
                                let credentials = container.openAICredentials
                                let cloudProtocol = settings.imageGenCloudProtocol
                                let imageClient = webSearchClient
                                return ImageGenerationBackend(destination: destination) { args in
                                    guard let apiKey = try credentials.loadAPIKey(serviceID: service.id),
                                          !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                                        throw NSError(
                                            domain: "mobileLLM.imageGeneration",
                                            code: 1,
                                            userInfo: [
                                                NSLocalizedDescriptionKey:
                                                    "Missing API key for image generation service '\(service.name)'."
                                            ]
                                        )
                                    }
                                    let payload = try await imageClient.generateImage(
                                        service: service,
                                        apiKey: apiKey,
                                        arguments: args,
                                        cloudProtocol: cloudProtocol
                                    )
                                    return formatOutput(payload)
                                }
                            }
                        }
                    },
                    visionAnalysisBackend: { [weak container] in
                        await MainActor.run { () -> VisionAnalysisBackend? in
                            guard let container,
                                  let service = container.settings.visionOnlineService,
                                  let url = URL(string: service.baseURL),
                                  let destination = try? AppToolV2Support.hostOnlyDestination(url)
                            else { return nil }
                            let credentials = container.openAICredentials
                            let store = container.conversationStore
                            return VisionAnalysisBackend(destination: destination) { [weak container] conversationID, args in
                                guard let apiKey = try credentials.loadAPIKey(serviceID: service.id),
                                      !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                                    throw NSError(
                                        domain: "mobileLLM.visionAnalysis",
                                        code: 1,
                                        userInfo: [
                                            NSLocalizedDescriptionKey:
                                                "Missing API key for vision service '\(service.name)'."
                                        ]
                                    )
                                }
                                let inMemoryMessages: [Message] = await MainActor.run {
                                    container?.chat.conversations.first(where: { $0.id == conversationID })?.messagesAfterContextClear ?? []
                                }
                                let messages: [Message]
                                if inMemoryMessages.isEmpty, let persisted = await store.load(conversationID) {
                                    messages = persisted.messagesAfterContextClear
                                } else {
                                    messages = inMemoryMessages
                                }
                                let attachments = try await VisionAttachmentResolver.resolve(
                                    messages: messages,
                                    store: store,
                                    requestedAttachment: args.attachment
                                )
                                return try await visionClient.analyzeAttachments(
                                    service: service,
                                    apiKey: apiKey,
                                    prompt: args.prompt,
                                    attachments: attachments
                                )
                            }
                        }
                    },
                    deepSeekAPIKey: { [weak container] serviceID in
                        try await MainActor.run {
                            guard let container,
                                  container.settings.onlineServices.contains(where: {
                                      $0.id == serviceID && $0.supportsDeepSeekWebAPI
                                  }) else { return nil }
                            return try container.openAICredentials.loadAPIKey(serviceID: serviceID)
                        }
                    },
                    avatarExpressionExecutor: { [weak container] command in
                        await MainActor.run {
                            guard let container else { return "Avatar controller unavailable." }
                            return container.avatarController.handleToolCommand(command)
                        }
                    },
                    sandboxCredentials: { sandboxConfigBox.credentials(for: $0) }
                )
                container.attachAgentRuns(assembly.runStore)
                // Production outbox projector (spec §9.1/§33 gap 2): claims journal outbox rows and
                // applies them to the conversation JSON idempotently. Workflow root/child final
                // answers are owned by the workflow summary path and are acknowledged without
                // projecting raw JSON into the chat.
                let projector = ConversationOutboxProjector(
                    outbox: SQLiteOutboxProvider(repository: assembly.repository),
                    payloads: PayloadOutboxProvider(payloadStore: assembly.payloadStore),
                    store: container.conversationStore,
                    shouldProject: { item in
                        guard let runID = item.runID else { return true }
                        guard let facts = try? await assembly.repository.loadRunFacts(for: runID) else {
                            return true
                        }
                        let source = facts.submission?.request.payload.provenance.source
                        // Workflow roots and children project through their message-anchored summary;
                        // their synthetic user messages and raw answers never belong in chat.
                        return source != .workflow && source != .parentAgent
                    }
                )
                container.outboxProjector = projector
                // Bootstrap drain: project any rows committed by a previous run before a crash/quit.
                Task { await projector.drain() }
                container.chat.agentMCPToolLogicalIDs = { [weak container] in
                    guard let container else { return [] }
                    return container.mcpDiscovery
                        .descriptors(for: container.settings.mcpServers)
                        .map(\.id.logicalID)
                }
                // The context meter asks for this on every redraw, so remember the last answer per tool setup.
                let toolSchemaCache = ToolSchemaTokenCache()
                container.chat.agentToolSchemaTokens = { [weak container] in
                    guard let container else { return 0 }
                    let enabledNames = container.settings.builtInToolConfig.enabled.map(\.rawValue).sorted()
                    let mcpDescriptors = container.mcpDiscovery.descriptors(for: container.settings.mcpServers)
                    let online = container.chat.isOnlineActive
                    let seams = [
                        container.chat.memoryBook != nil,
                        container.toolEventStore != nil,
                        container.toolLocationProvider != nil,
                        container.toolShortcutExecutor != nil,
                    ]
                    let key = [
                        enabledNames.joined(separator: ","),
                        mcpDescriptors.map { $0.id.description }.joined(separator: ","),
                        seams.map { $0 ? "1" : "0" }.joined(),
                        online ? "online" : "local",
                    ].joined(separator: "|")
                    if let cached = toolSchemaCache.value(for: key) { return cached }
                    guard let catalog = try? AppToolCatalog.catalog(
                        enabledToolNames: enabledNames,
                        memoryAvailable: seams[0],
                        eventSeamAvailable: seams[1],
                        locationSeamAvailable: seams[2],
                        shortcutSeamAvailable: seams[3],
                        mcpDescriptors: mcpDescriptors
                    ) else { return 0 }
                    // Upper bound: the run advertises at most N tools, so charge the N largest schemas.
                    let estimator = DeterministicUTF8TokenEstimator()
                    let tokens = catalog.descriptors
                        .map { Int(estimator.estimateToolSchema($0)) }
                        .sorted(by: >)
                        .prefix(ContextPolicy.maximumAdvertisedTools(online: online))
                        .reduce(0, +)
                    toolSchemaCache.store(tokens, for: key)
                    return tokens
                }
                container.agentDiagnosticSnapshot = { @MainActor in
                    await assembly.diagnosticLogger.snapshot()
                        .map { entry in
                            let fields = entry.metadata
                                .map { "\($0.key)=\($0.value)" }
                                .sorted()
                                .joined(separator: ",")
                            return "\(entry.code):\(fields)"
                        }
                        .joined(separator: "|")
                }
                AgentRuntimeAssembly.logger(
                    "Agent runtime attached (journal: \(assembly.repository.location.path))"
                )
                container.workflowStore.load()
                let launcher = WorkflowLauncher(
                    container: container,
                    assembly: assembly,
                    downloadBase: base,
                    onlineConfigBox: onlineConfigBox
                )
                container.prepareRuntimeDataErase = { try await launcher.suspendForDataErase() }
                container.eraseRuntimeData = { try await assembly.eraseAllRuntimeData() }
                container.finishRuntimeDataErase = {
                    await assembly.executor.controller.resumeAfterDataErase()
                    await assembly.dynamicWorkflows.resumeAfterDataErase()
                }
                container.quiesceWorkflows = { excluded in try await launcher.quiesceForBackground(excluding: excluded) }
                container.chat.workflowLaunch = { [launcher] goal, conversationID,
                    userMessageID, workflowID in
                    try await launcher.launch(
                        goal: goal,
                        conversationID: conversationID,
                        userMessageID: userMessageID,
                        workflowID: workflowID
                    )
                }
                // Neutral launch: interrupted workflows remain visible but never execute until the
                // user presses Resume. The handler reconstructs the journaled root and stable child
                // identities only after that explicit action.
                container.workflowStore.resumeHandler = { [launcher] workflowID in
                    try await launcher.resume(workflowID: workflowID)
                }
                container.workflowStore.dynamicRunHandler = { [launcher] workflowID in
                    try await launcher.runDynamic(workflowID: workflowID)
                }
                container.workflowStore.dynamicDenyHandler = { [launcher] workflowID in
                    try await launcher.denyDynamic(workflowID: workflowID)
                }
                container.workflowStore.dynamicStartHandler = { [launcher] workflowID in
                    try await launcher.startDynamic(workflowID: workflowID)
                }
                container.workflowStore.dynamicPauseHandler = { [launcher] workflowID in
                    try await launcher.pauseDynamic(workflowID: workflowID)
                }
                container.workflowStore.dynamicResumeHandler = { [launcher] workflowID in
                    try await launcher.resumeDynamic(workflowID: workflowID)
                }
                container.workflowStore.dynamicReconcileHandler = { [launcher] workflowID, decision in
                    try await launcher.reconcileDynamic(
                        workflowID: workflowID,
                        decision: decision
                    )
                }
                container.workflowStore.dynamicStopHandler = { [launcher] workflowID in
                    try await launcher.stopDynamic(workflowID: workflowID)
                }
                container.workflowStore.dynamicRestartHandler = { [launcher] workflowID, callID in
                    try await launcher.restartDynamicAgent(
                        workflowID: workflowID,
                        callID: callID
                    )
                }
                container.workflowStore.dynamicResultHandler = { [launcher] workflowID, callID in
                    try await launcher.result(workflowID: workflowID, callID: callID)
                }
                container.workflowStore.savedFilesHandler = { [launcher] workflowID, callID in
                    try await launcher.savedFiles(workflowID: workflowID, callID: callID)
                }
                container.workflowStore.dynamicObserverHandler = { [launcher] workflowID, callID in
                    try await launcher.observeTask(workflowID: workflowID, callID: callID)
                }
                container.workflowStore.taskSessionHandler = { [launcher] workflowID, callID in
                    try await launcher.taskSession(workflowID: workflowID, callID: callID)
                }
                container.workflowStore.taskMessageHandler = { [launcher] workflowID, callID, id, text in
                    try await launcher.sendTaskMessage(workflowID: workflowID, callID: callID, id: id, text: text)
                }
                container.workflowStore.taskSessionResumeHandler = { [launcher] workflowID, callID in
                    try await launcher.resumeTaskSession(workflowID: workflowID, callID: callID)
                }
                container.workflowStore.goalUpdateHandler = { [launcher] workflowID, id, text in
                    try await launcher.updateGoal(workflowID: workflowID, id: id, text: text)
                }
                container.workflowStore.planningObserverHandler = { [launcher] workflowID in
                    try await launcher.observePlanning(workflowID: workflowID)
                }
                // Journal reconciliation is projection-only. Opening the app never starts or
                // resumes a workflow and never loads a model.
                Task { await launcher.reconcileDynamicWorkflows() }
            } catch {
                container.recordAgentRuntimeFailure(error)
                AgentRuntimeAssembly.logger(
                    "Agent runtime unavailable; sending disabled: \(String(describing: error))"
                )
            }
        }
        }
        #if DEBUG && os(macOS)
        if let appearance = macScreenshotRequest?.appearance {
            container.settings.appearance = appearance
        }
        #endif
        _container = State(initialValue: container)
        #if os(iOS)
        _lifecycleMonitor = State(initialValue: iOSSceneLifecycleMonitor(coordinator: container.lifecycle))
        let notifDelegate = AppNotificationDelegate(container: container)
        UNUserNotificationCenter.current().delegate = notifDelegate
        QuickNotificationCoordinator.registerCategory()
        _notificationDelegate = State(initialValue: notifDelegate)

        #if canImport(ActivityKit)
        let liveActivityBridge = VoiceLiveActivityBridge()
        liveActivityBridge.cleanupOrphanedActivities()
        container.voiceChat.liveActivity = liveActivityBridge
        _voiceLiveActivityBridge = State(initialValue: liveActivityBridge)

        VoiceLiveActivityCommandCenter.shared.onStopRequested = { [weak container] in
            container?.voiceChat.stop()
        }
        VoiceLiveActivityCommandCenter.shared.onInterruptRequested = { [weak container] in
            container?.voiceChat.interruptAndListen()
        }
        #endif

        container.voiceChat.onSessionActivated = {
            QuickNotificationCoordinator.dismissNotification()
            if PiPCoordinator.shared.isPiPActive {
                PiPCoordinator.shared.stopPiP()
            }
            PiPCoordinator.shared.setEnabled(false)
        }

        let previousOnSessionStopped = container.voiceChat.onSessionStopped
        container.voiceChat.onSessionStopped = { [weak container] in
            previousOnSessionStopped?()
            guard let container, !container.lifecycle.isInBackground else { return }
            if container.settings.pipWindowEnabled && !container.voiceChat.isScreenVisible {
                PiPCoordinator.shared.setEnabled(true)
            }
        }

        container.voiceChat.onScreenVisibilityChanged = { [weak container] isVisible in
            guard let container else { return }
            if isVisible {
                if container.settings.pipWindowEnabled || PiPCoordinator.shared.isPiPActive {
                    PiPCoordinator.shared.setEnabled(false)
                }
            } else if !container.lifecycle.isInBackground,
                      !container.voiceChat.isActive,
                      container.settings.pipWindowEnabled {
                PiPCoordinator.shared.setEnabled(true)
            }
        }

        container.chat.onGenerationStarted = { [weak container] in
            guard let container else { return }
            if container.settings.pipWindowEnabled && !container.voiceChat.isActive {
                PiPCoordinator.shared.update(status: .thinking, text: "正在思考生成中，请稍候...")
            }
        }

        container.chat.onGenerationFinished = { [weak container] fullText in
            guard let container else { return }
            // 仅在退到后台且非语音通话模式下，才向系统通知栏刷新回复卡片；语音模式交由灵动岛展示
            if container.lifecycle.isInBackground,
               container.settings.quickNotificationEnabled,
               !container.voiceChat.isActive
            {
                QuickNotificationCoordinator.postResponseNotification(text: fullText)
            }
            if container.settings.pipWindowEnabled && !container.voiceChat.isActive {
                PiPCoordinator.shared.update(status: .responding, text: fullText)
            }
        }

        container.chat.onShortcutsTaskDispatched = { [weak container] in
            guard let container else { return }
            // 处于后台、启用了快捷通知且非语音通话模式时，在 Task 弹窗派发入队后稍作延时发出思考中通知
            if container.lifecycle.isInBackground,
               container.settings.quickNotificationEnabled,
               !container.voiceChat.isActive
            {
                Task {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    guard !container.voiceChat.isActive else { return }
                    QuickNotificationCoordinator.postThinkingNotification()
                }
            }
        }

        if container.settings.pipWindowEnabled {
            PiPCoordinator.shared.setEnabled(true)
        }
        #endif
        #if DEBUG && os(macOS)
        // Keep screenshot automation independent of SwiftUI view identity. A view-scoped `.task` can be
        // cancelled while bootstrap publishes its first observable changes, leaving a remote QA runner
        // waiting forever even though the app window is healthy. This unstructured MainActor task lives
        // for the short capture attempt and finds the app-owned window after launch has settled.
        if let request = macScreenshotRequest {
            let screenshotContainer = container
            Task { @MainActor in
                // Capture a fully hydrated page, not merely a stable-sized window. `bootstrap()` is
                // idempotent, so RootView can safely await the same operation at the same time.
                await screenshotContainer.bootstrap()
                await Task.yield()
                await MacWindowSnapshotter.capture(request)
            }
        }
        #endif
    }

    /// Sets up the user-accessible model storage directory under Documents so weights appear in the
    /// iOS Files app ("On My iPhone") and iTunes/Finder file sharing, while explicitly excluding them
    /// from iCloud backup. Automatically migrates existing downloads from Application Support if present.
    private static func setupModelStorageBase() -> URL {
        let fm = FileManager.default
        let documentsDir = URL.documentsDirectory
        let modelsDir = documentsDir.appending(path: "models", directoryHint: .isDirectory)
        try? fm.createDirectory(at: modelsDir, withIntermediateDirectories: true)

        // Exclude the models directory from iCloud backup so multi-GB files do not exhaust iCloud storage.
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableModelsDir = modelsDir
        try? mutableModelsDir.setResourceValues(resourceValues)

        // Seamless migration: move any existing weights from legacy Application Support/mobileLLM/models.
        let legacyBase = URL.applicationSupportDirectory.appending(path: "mobileLLM", directoryHint: .isDirectory)
        let legacyModels = legacyBase.appending(path: "models", directoryHint: .isDirectory)
        if fm.fileExists(atPath: legacyModels.path) {
            if let items = try? fm.contentsOfDirectory(atPath: legacyModels.path) {
                for item in items {
                    let source = legacyModels.appending(path: item)
                    let destination = modelsDir.appending(path: item)
                    if !fm.fileExists(atPath: destination.path) {
                        try? fm.moveItem(at: source, to: destination)
                    }
                }
            }
        }
        return documentsDir
    }

    private var initialSection: AppSection {
        #if DEBUG && os(macOS)
        macScreenshotRequest?.section ?? .chat
        #else
        .chat
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView(container: container, initialSection: initialSection)
                #if DEBUG && os(iOS)
                .overlay(alignment: .topLeading) {
                    if deviceE2E != nil { DeviceE2EDiagnosticsOverlay(container: container) }
                }
                #endif
                // `bootstrap()` is awaited by RootView's own `.task` and is idempotent — a second `.task`
                // here would race it (sessions decoded and selection restored twice), so it's
                // deliberately NOT started from the App scene.
                .onChange(of: scenePhase) { _, phase in
                    #if os(iOS)
                    // The scene monitor aggregates every connected scene (spec §19.1); scenePhase is
                    // only a launch-ordering safety net. The coordinator's enter guards make the
                    // double call harmless.
                    if phase == .background {
                        container.lifecycle.enterBackground()
                        if container.voiceChat.isActive || container.voiceChat.isScreenVisible {
                            // 语音通话切后台走灵动岛承载状态，停留在语音页未开对话时保持静默；均不发 Chat 通知横幅或启用 PiP
                            QuickNotificationCoordinator.dismissNotification()
                        } else {
                            if container.settings.quickNotificationEnabled {
                                QuickNotificationCoordinator.postStandbyNotification()
                            }
                            if container.settings.pipWindowEnabled {
                                PiPCoordinator.shared.setEnabled(true)
                                PiPCoordinator.shared.startPiP()
                            }
                        }
                    } else if phase == .active || phase == .inactive {
                        container.lifecycle.enterForeground()
                    }
                    // Re-assert the idle timer after system UI (Control Center, notification
                    // banner, lock screen) may have reset it — keeps "Keep screen awake" reliable.
                    if phase == .active {
                        container.settings.applyIdleTimer()
                        if container.settings.quickNotificationEnabled {
                            QuickNotificationCoordinator.dismissNotification()
                        }
                        if !container.voiceChat.isActive && !container.voiceChat.isScreenVisible {
                            if container.settings.pipWindowEnabled {
                                PiPCoordinator.shared.setEnabled(true)
                            } else {
                                PiPCoordinator.shared.stopPiP()
                                PiPCoordinator.shared.setEnabled(false)
                            }
                        }
                    }
                    #else
                    // Free the resident model when the app leaves the foreground: it stops a 5 GB model
                    // hogging memory while unused and stops macOS jetsam-killing the app in the background.
                    if phase == .background {
                        guard container.lifecycle.shouldKeepAliveInBackground?() != true else { return }
                        container.suspendModel()
                        // Durable agent quiescence (spec §19.1): every active run pauses at its next
                        // safe boundary; recovery is explicit user Resume, never automatic.
                        Task { await container.chat.agentRuns?.quiesceForBackground() }
                    }
                    #endif
                }
        }
        // A postfix `#if` may contain ONLY member-expression continuations (SE-0308), so the Settings
        // scene sits in its own block below rather than sharing this one.
        #if os(macOS)
        .defaultSize(width: 1100, height: 760)
        .commands { AppCommands(container: container) }
        #endif

        // macOS Settings scene (⌘,) — the same Settings surface, hosted in its own window.
        #if os(macOS)
        Settings {
            MacSettingsWindow(container: container)
        }
        #endif
    }
}

@MainActor
func makeAgentSnapshot(
    container: AppContainer,
    conversationID: UUID,
    userTurnID: UUID,
    text: String,
    imageRefs: [ImageRef],
    downloadBase: URL,
    onlineConfigBox: OpenAIOnlineConfigurationBox,
    now: Date = Date(),
    timeZone: TimeZone = .current
) -> AgentRunRequestSnapshot? {
    guard let conversation = container.chat.conversation(id: conversationID) else { return nil }

    // Derive every conversation-scoped field from the requested conversation, never `activeID` or
    // the currently visible model. Workflow/recovery callers may legitimately snapshot a background
    // conversation, and normal sends can suspend immediately after this boundary.
    let onlineParts = OnlineModelIdentity.serviceParts(fromConversationModelID: conversation.modelID)
    let onlineService = onlineParts.flatMap { parts in
        container.settings.onlineServices.first { $0.id == parts.serviceID }
    }

    let onlineModelID = onlineParts?.model
    // Online runs need no local weights, so a device with zero installed models can still send. The
    // fallback identity only feeds context-policy bookkeeping; the run selection is the online provider
    // and the runtime never touches its weights directory.
    let identity: (model: LLMModel, variant: LLMVariant, weightsDirectory: URL)
    if onlineParts == nil,
       let model = container.models.model(id: conversation.modelID),
       let variant = model.variants.first(where: { $0.id == conversation.variantID })
            ?? model.variants.sorted(by: { $0.id < $1.id }).first(where: {
                $0.matchesPersistedID(conversation.variantID)
            })
            ?? model.variants.sorted(by: { $0.id < $1.id }).first
    {
        identity = (
            model,
            variant,
            ModelDownloader(downloadBase: downloadBase)
                .localURL(repoId: variant.source.huggingFaceRepo)
        )
    } else if onlineModelID != nil,
              let fallback = container.models.model(id: container.settings.defaultModelID)
                ?? LLMCatalog.all.first
    {
        let variant = fallback.defaultVariantValue
        identity = (
            fallback,
            variant,
            ModelDownloader(downloadBase: downloadBase)
                .localURL(repoId: variant.source.huggingFaceRepo)
        )
    } else {
        return nil
    }
    let contextLength = conversation.contextLength
    let localContextLength = contextLength ?? container.settings.contextLength
    let onlineContextLength = contextLength ?? container.settings.onlineContextLength
    let sampling = conversation.sampling
    let onlineOutputBudgetAuto = onlineParts != nil
        && (sampling?.maxTokens.map { $0 == 0 } ?? (container.settings.onlineMaxTokens == 0))
    let maxTokens: Int
    if let override = sampling?.maxTokens {
        maxTokens = onlineParts != nil && override == 0 ? onlineContextLength : override
    } else if onlineParts != nil {
        maxTokens = container.settings.onlineMaxTokens == 0
            ? onlineContextLength
            : container.settings.onlineMaxTokens
    } else {
        maxTokens = container.settings.maxTokens
    }
    let toolsEnabled = conversation.toolPolicy?.masterEnabled ?? container.settings.toolsEnabled
    let suppressClientWebSearch = (onlineParts != nil) && (onlineService?.supportsNativeWebSearch == true)
    let onlineDirectVision = (onlineParts != nil) && (onlineService?.supportsVision == true)
    let visionService = container.settings.visionOnlineService
    var localToolNames: [String]
    if let policy = conversation.toolPolicy {
        localToolNames = policy.allowedToolIDs
            .filter { $0.providerID == "builtin" }
            .map(\.name)
            .sorted()
    } else {
        localToolNames = container.settings.builtInToolConfig.enabled.map(\.rawValue).sorted()
    }
    let injectNativeWebSearch = suppressClientWebSearch
        && toolsEnabled
        && localToolNames.contains("web_search")
    let onlineConfigurationID: String?
    if let onlineParts, let onlineService {
        onlineConfigurationID = onlineConfigBox.update(
            serviceID: onlineParts.serviceID,
            baseURL: onlineService.baseURL,
            modelID: onlineParts.model,
            reasoningEffort: conversation.reasoningEffort ?? .medium,
            maximumOutputTokens: onlineService.maximumOutputTokens,
            disableAutoRetry: onlineService.disableAutoRetry,
            supportsVision: onlineService.supportsVision,
            injectNativeWebSearch: injectNativeWebSearch
        )
    } else {
        onlineConfigurationID = nil
    }
    let visionToolUsesCloudModel = !onlineDirectVision
        && container.settings.isVisionToolEnabled
        && visionService != nil
    let suppressAvatarExpressionTool = !(container.settings.avatarPresentationMode == .avatar && container.voiceChat.isActive)
    let effectiveToolsEnabled = toolsEnabled || visionToolUsesCloudModel
    if suppressClientWebSearch {
        localToolNames.removeAll { $0 == "web_search" }
    }
    if suppressAvatarExpressionTool {
        localToolNames.removeAll { $0 == ToolID.setAvatarExpression.rawValue }
    }
    if visionToolUsesCloudModel {
        if !localToolNames.contains(ToolID.visionAnalysis.rawValue) {
            localToolNames.append(ToolID.visionAnalysis.rawValue)
            localToolNames.sort()
        }
    } else {
        localToolNames.removeAll { $0 == ToolID.visionAnalysis.rawValue }
    }
    let effectiveToolPolicy: ConversationToolPolicy?
    if let policy = conversation.toolPolicy {
        let visionLogicalID = try? AgentToolLogicalID(
            providerID: "builtin",
            name: ToolID.visionAnalysis.rawValue
        )
        let keep: (AgentToolLogicalID) -> Bool = {
            if $0.providerID == "builtin", suppressClientWebSearch, $0.name == "web_search" {
                return false
            }
            if $0.providerID == "builtin", !visionToolUsesCloudModel, $0.name == ToolID.visionAnalysis.rawValue {
                return false
            }
            if $0.providerID == "builtin", suppressAvatarExpressionTool, $0.name == ToolID.setAvatarExpression.rawValue {
                return false
            }
            return true
        }
        var allowed = policy.allowedToolIDs.filter(keep)
        if visionToolUsesCloudModel, let visionLogicalID, !allowed.contains(visionLogicalID) {
            allowed.append(visionLogicalID)
        }
        let hasFilteredAvatarTool = suppressAvatarExpressionTool
            && policy.allowedToolIDs.contains { $0.providerID == "builtin" && $0.name == ToolID.setAvatarExpression.rawValue }
        let needsPolicyRewrite = suppressClientWebSearch
            || !visionToolUsesCloudModel
            || hasFilteredAvatarTool
            || (visionToolUsesCloudModel && (!policy.masterEnabled || (visionLogicalID.map { !policy.allowedToolIDs.contains($0) } ?? false)))
        if needsPolicyRewrite {
            effectiveToolPolicy = (try? ConversationToolPolicy(
                masterEnabled: effectiveToolsEnabled,
                allowedToolIDs: allowed,
                pinnedToolIDs: policy.pinnedToolIDs.filter(keep),
                selectionPolicyVersion: policy.selectionPolicyVersion,
                materializedFromGlobalTemplate: policy.materializedFromGlobalTemplate
            )) ?? policy
        } else {
            effectiveToolPolicy = policy
        }
    } else {
        effectiveToolPolicy = nil
    }
    // Auto-compaction (local runs only): messages up to the persisted cutoff are replaced by their summary
    // in the system prompt. Disabled, online, or a stale cutoff leaves history exactly as it was.
    var historyMessages = conversation.messagesAfterContextClear
    var systemPrompt = container.settings.effectiveSystemPrompt(id: conversation.systemPromptID)
    let dateLine = "Current date: \(formattedCurrentDate(now, timeZone: timeZone))"
    if systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        systemPrompt = dateLine
    } else {
        systemPrompt += "\n\n" + dateLine
    }
    if container.settings.autoCompactionEnabled, onlineParts == nil,
       let summary = conversation.compactionSummary, !summary.isEmpty,
       let cutoff = conversation.compactionCutoffMessageID,
       let active = ContextCompactor.activeMessages(historyMessages, cutoffID: cutoff)
    {
        historyMessages = active
        systemPrompt += "\n\n" + ContextCompactor.summaryBlock(summary)
    }
    let turnText = conversation.messages.first(where: { $0.id == userTurnID })?
        .modelInputText(delegateAttachmentsToVisionTool: visionToolUsesCloudModel) ?? text
    let deepSeekWebServiceID = container.settings.deepSeekWebServiceID
    return AgentRunRequestSnapshot(
        conversationID: conversationID,
        userTurnID: userTurnID,
        text: turnText,
        imageRefs: imageRefs,
        messages: historyMessages,
        systemPrompt: systemPrompt,
        memoryFacts: container.settings.memoryEnabled
            ? ChatStore.selectedMemoryFacts(
                container.chat.memoryBook?.snapshotFacts ?? [],
                query: ChatStore.memoryQuery(draft: text, history: historyMessages.filter { $0.id != userTurnID })
            ) : [],
        activeSkill: conversation.activeSkillIDs.first.flatMap { container.chat.skillStore?.skill(id: $0) },
        activeSkills: conversation.activeSkillIDs.compactMap { container.chat.skillStore?.skill(id: $0) },
        model: identity.model,
        variant: identity.variant,
        weightsDirectory: identity.weightsDirectory,
        thinkingEnabled: container.chat.thinkingEnabled,
        contextLength: localContextLength,
        maxTokens: maxTokens,
        temperature: sampling?.temperature ?? container.settings.temperature,
        topP: sampling?.topP ?? container.settings.topP,
        topK: container.settings.topK,
        repetitionPenalty: container.settings.repetitionPenalty,
        toolsEnabled: effectiveToolsEnabled,
        localToolNames: localToolNames,
        memorySeamAvailable: container.settings.memoryEnabled && container.chat.memoryBook != nil,
        eventSeamAvailable: container.toolEventStore != nil,
        locationSeamAvailable: container.toolLocationProvider != nil,
        shortcutSeamAvailable: container.toolShortcutExecutor != nil,
        mcpToolDescriptors: toolsEnabled
            ? container.mcpDiscovery.descriptors(for: container.settings.mcpServers)
            : [],
        webSearchDestinations: {
            guard toolsEnabled, localToolNames.contains("web_search") else { return [] }
            if deepSeekWebServiceID != nil {
                return (try? [AppDeepSeekWebToolAdapter.destination()]) ?? []
            }
            if let remoteID = container.settings.webSearchOnlineServiceID {
                guard let remoteService = container.settings.onlineServices.first(where: { $0.id == remoteID }),
                      let url = URL(string: remoteService.baseURL),
                      let destination = try? AppToolV2Support.hostOnlyDestination(url) else {
                    return []
                }
                return [destination]
            }
            return (try? container.settings.builtInToolConfig.searchEngines.map {
                try AppWebSearchToolAdapter.destination(engine: $0)
            }) ?? []
        }(),
        webSearchOnlineServiceID: localToolNames.contains("web_search")
            ? container.settings.webSearchOnlineServiceID
            : nil,
        imageGenDestinations: {
            guard toolsEnabled, localToolNames.contains("generate_image") else { return [] }
            switch container.settings.imageGenBackendKind {
            case .mcp:
                guard let parsed = ImageGenerationBackend.parseMCPToolSpec(container.settings.imageGenMCPTool),
                      let server = container.settings.mcpServers.first(where: {
                          $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
                              .caseInsensitiveCompare(parsed.serverName) == .orderedSame
                      }),
                      let destination = try? ExternalDestination(
                          kind: .mcpServer,
                          normalizedIdentity: server.stableID.uuidString
                      )
                else { return [] }
                return [destination]
            case .cloudModel:
                guard let service = container.settings.imageGenOnlineService,
                      let url = URL(string: service.baseURL),
                      let destination = try? AppToolV2Support.hostOnlyDestination(url)
                else { return [] }
                return [destination]
            }
        }(),
        visionToolUsesCloudModel: visionToolUsesCloudModel,
        visionAnalysisDestinations: {
            guard visionToolUsesCloudModel,
                  let service = visionService,
                  let url = URL(string: service.baseURL),
                  let destination = try? AppToolV2Support.hostOnlyDestination(url)
            else { return [] }
            return [destination]
        }(),
        toolPolicy: effectiveToolPolicy,
        onlineModelEnabled: onlineParts != nil,
        onlineModelID: onlineModelID,
        onlineServiceID: onlineParts?.serviceID,
        onlineConfigurationID: onlineConfigurationID,
        onlineReasoningEnabled: conversation.onlineReasoningEnabled
            ?? container.settings.thinkingDefault,
        onlineContextLength: onlineContextLength,
        onlineOutputBudgetAuto: onlineOutputBudgetAuto,
        onlineMaximumOutputTokens: onlineService?.maximumOutputTokens,
        approvalMode: conversation.approvalMode ?? .safePreset,
        onlineReasoningEffort: conversation.reasoningEffort ?? .medium,
        alwaysExposeTools: container.settings.alwaysExposeTools,
        onlineDisableAutoRetry: onlineService?.disableAutoRetry ?? false,
        onlineSupportsVision: onlineService?.supportsVision ?? false,
        deepSeekWebServiceID: deepSeekWebServiceID,
        availableSkills: container.skills.skills.filter { $0.isBuiltIn || conversation.activeSkillIDs.contains($0.id) },
        executionEnvironment: container.settings.sandboxEnabled ? container.settings.sandboxConnection : nil
    )
}

/// Formats `date` as an invariant `yyyy-MM-dd` string so models know the current day without
/// busting same-day prompt/KV caches.
private func formattedCurrentDate(_ date: Date, timeZone: TimeZone) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone = timeZone
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter.string(from: date)
}

#if os(macOS)
/// The macOS menu-bar commands (DESIGN §4): the keyboard-first affordances a Mac app is expected to have,
/// acting on the container the App owns. New Chat (⌘N, replacing the default File ▸ New), and a Model menu
/// with Switch Model (⌘L → the quick switcher), Toggle Thinking (⇧⌘T), and Stop Generating (⌘.).
struct AppCommands: Commands {
    let container: AppContainer

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Chat") { container.chat.newConversation() }
                .keyboardShortcut("n", modifiers: .command)
        }
        CommandMenu("Model") {
            Button("Switch Model…") { container.switcherRequested = true }
                .keyboardShortcut("l", modifiers: .command)
            Button("Toggle Thinking") { container.chat.thinkingEnabled.toggle() }
                .keyboardShortcut("t", modifiers: [.command, .shift])
            Divider()
            Button("Stop Generating") { container.chat.stop() }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(!container.chat.isStreaming)
        }
    }
}
#endif

/// Last tool-schema token estimate, keyed by the tool setup that produced it (see `agentToolSchemaTokens`).
@MainActor
private final class ToolSchemaTokenCache {
    private var key: String?
    private var cached = 0

    func value(for key: String) -> Int? { self.key == key ? cached : nil }

    func store(_ value: Int, for key: String) {
        self.key = key
        cached = value
    }
}
