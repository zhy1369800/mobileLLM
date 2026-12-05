// SPDX-License-Identifier: MIT

import Foundation
import AgentContracts
import AgentRuntime
import AppRuntime
import LLMCore
import MobileLLMUI

// MARK: - Tool catalog

/// The app's Tool V2 catalog: every built-in the UI can enable has a Tool V2 adapter, so the agent
/// runtime advertises exactly what it can execute. Network tools (web search, Wikipedia, webpage
/// reading) cross approved network boundaries; memory/calendar/reminders/location cross private-data
/// boundaries gated on their app seams; MCP tools come from explicit discovery.
final class AppToolCatalog: ExecutableToolCatalog, @unchecked Sendable {
    static let adaptedToolNames = AppLocalToolIDs.names

    let snapshot: ToolCatalogSnapshot
    let adapters: [AgentToolDescriptorID: any ToolV2]
    private let mcpCache: MCPDiscoveryCache
    private let session: URLSession
    private let deepSeekAPIKey: DeepSeekAPIKeyResolver
    private let sandboxTools: OpenSandboxToolService?

    static func catalog(
        enabledToolNames: [String],
        memoryAvailable: Bool,
        eventSeamAvailable: Bool,
        locationSeamAvailable: Bool,
        shortcutSeamAvailable: Bool = true,
        mcpDescriptors: [AgentToolDescriptor] = [],
        trustRevision: String = "builtin.v1",
        deepSeekWebServiceID: String? = nil,
        sandboxConnection: OpenSandboxConnection? = nil
    ) throws -> ToolCatalogSnapshot {
        let builtIns = ToolRegistry.standard.tools + [ImageGenerationTool(), VisionAnalysisTool(), AvatarExpressionTool()]
        var descriptors: [AgentToolDescriptor] = []
        var unavailable: [UnavailableTool] = []
        for tool in builtIns {
            let logicalID = try AgentToolLogicalID(providerID: "builtin", name: tool.schema.name)
            let enabled = enabledToolNames.contains(tool.schema.name)
            let seamMissing = (tool.schema.name == "remember" || tool.schema.name == "recall")
                && !memoryAvailable
            if Self.adaptedToolNames.contains(tool.schema.name), enabled, !seamMissing
            {
                if let serviceID = deepSeekWebServiceID,
                   let operation = [DeepSeekWebOperation.search, .fetch].first(where: { $0.toolName == tool.schema.name }) {
                    descriptors.append(try AppDeepSeekWebToolAdapter.makeDescriptor(operation: operation, serviceID: serviceID))
                    continue
                }
                let inputSchema = try AppToolV2Support.inputSchema(for: tool.schema)
                descriptors.append(try AgentToolDescriptor(
                    id: AgentToolDescriptorID(
                        logicalID: logicalID,
                        version: SemanticVersion("1.0.0")!,
                        schemaDigest: inputSchema.digest,
                        trustRevision: trustRevision
                    ),
                    title: tool.schema.name,
                    summary: tool.schema.description,
                    inputSchema: inputSchema,
                    outputSchema: nil,
                    effects: Self.effects(for: tool.schema.name),
                    requiredCapabilities: Self.requiredCapabilities(for: tool.schema.name),
                    timeoutPolicy: ToolTimeoutPolicy(
                        maximumMilliseconds: Self.timeoutMilliseconds(for: tool.schema.name)
                    ),
                    retryPolicy: .never,
                    idempotency: Self.idempotency(for: tool.schema.name),
                    supportsProgress: false,
                    supportsCancellation: true
                ))
            } else {
                unavailable.append(
                    UnavailableTool(
                        logicalID: logicalID,
                        reason: .providerUnavailable
                    )
                )
            }
        }
        // Memory tools are opt-in seams and therefore absent from `ToolRegistry.standard`; the frozen
        // catalog must advertise them explicitly or the selector reports `descriptorMissing` for a
        // perfectly valid `remember`/`recall` call (the executor adapters exist, the descriptors did not).
        for (name, schema) in [("remember", RememberTool.schema), ("recall", RecallTool.schema)] {
            let logicalID = try AgentToolLogicalID(providerID: "builtin", name: name)
            if enabledToolNames.contains(name), memoryAvailable {
                let inputSchema = try AppToolV2Support.inputSchema(for: schema)
                descriptors.append(try AgentToolDescriptor(
                    id: AgentToolDescriptorID(
                        logicalID: logicalID,
                        version: SemanticVersion("1.0.0")!,
                        schemaDigest: inputSchema.digest,
                        trustRevision: trustRevision
                    ),
                    title: schema.name,
                    summary: schema.description,
                    inputSchema: inputSchema,
                    outputSchema: nil,
                    effects: Self.effects(for: name),
                    requiredCapabilities: Self.requiredCapabilities(for: name),
                    timeoutPolicy: ToolTimeoutPolicy(
                        maximumMilliseconds: Self.timeoutMilliseconds(for: name)
                    ),
                    retryPolicy: .never,
                    idempotency: Self.idempotency(for: name),
                    supportsProgress: false,
                    supportsCancellation: true
                ))
            } else {
                unavailable.append(
                    UnavailableTool(
                        logicalID: logicalID,
                        reason: .providerUnavailable
                    )
                )
            }
        }
        // Calendar, reminders and location are also opt-in system seams (EventKit / CoreLocation),
        // absent from `ToolRegistry.standard`; advertise them exactly when their seam is available.
        let systemDataTools: [(name: String, schema: ToolSchema, seam: Bool)] = [
            ("calendar_event_tool", CalendarEventTool.schema, eventSeamAvailable),
            ("reminder_task_tool", ReminderTaskTool.schema, eventSeamAvailable),
            ("location_info_tool", LocationInfoTool.schema, locationSeamAvailable),
            ("map_kit_tool", MapKitTool.schema, locationSeamAvailable),
            ("shortcut_automation_tool", ShortcutAutomationTool.schema, shortcutSeamAvailable),
        ]
        for entry in systemDataTools {
            let logicalID = try AgentToolLogicalID(providerID: "builtin", name: entry.name)
            if enabledToolNames.contains(entry.name), entry.seam {
                let inputSchema = try AppToolV2Support.inputSchema(for: entry.schema)
                descriptors.append(try AgentToolDescriptor(
                    id: AgentToolDescriptorID(
                        logicalID: logicalID,
                        version: SemanticVersion("1.0.0")!,
                        schemaDigest: inputSchema.digest,
                        trustRevision: trustRevision
                    ),
                    title: entry.schema.name,
                    summary: entry.schema.description,
                    inputSchema: inputSchema,
                    outputSchema: nil,
                    effects: Self.effects(for: entry.name),
                    requiredCapabilities: Self.requiredCapabilities(for: entry.name),
                    timeoutPolicy: ToolTimeoutPolicy(
                        maximumMilliseconds: Self.timeoutMilliseconds(for: entry.name)
                    ),
                    retryPolicy: .never,
                    idempotency: Self.idempotency(for: entry.name),
                    supportsProgress: false,
                    supportsCancellation: true
                ))
            } else {
                unavailable.append(
                    UnavailableTool(
                        logicalID: logicalID,
                        reason: .providerUnavailable
                    )
                )
            }
        }
        descriptors.append(contentsOf: mcpDescriptors.sorted { $0.id.description < $1.id.description })
        if let sandboxConnection { descriptors += try OpenSandboxTool.descriptors(connection: sandboxConnection) }
        return try ToolCatalogSnapshot(
            revision: 1,
            descriptors: descriptors,
            unavailable: unavailable
        )
    }

    init(
        enabledToolNames: [String],
        memoryStore: (any MemoryStoring)?,
        eventStore: (any EventStoring)?,
        locationProvider: (any LocationProviding)?,
        mapKitProvider: (any MapKitProviding)? = nil,
        shortcutExecutor: (any ShortcutAutomationExecuting)? = nil,
        mcpCache: MCPDiscoveryCache,
        session: URLSession = .shared,
        remoteWebSearchBackend: (@Sendable () async -> RemoteWebSearchBackend?)? = nil,
        imageGenerationBackend: (@Sendable () async -> ImageGenerationBackend?)? = nil,
        visionAnalysisBackend: (@Sendable () async -> VisionAnalysisBackend?)? = nil,
        deepSeekAPIKey: @escaping DeepSeekAPIKeyResolver = { _ in nil },
        avatarExpressionExecutor: (@Sendable (AvatarExpressionCommand) async -> String)? = nil,
        workflowAgents: WorkflowAgentToolService? = nil,
        sandboxTools: OpenSandboxToolService? = nil
    ) throws {
        self.session = session
        self.deepSeekAPIKey = deepSeekAPIKey
        self.sandboxTools = sandboxTools
        let enabled = Set(enabledToolNames)
        var adapters: [AgentToolDescriptorID: any ToolV2] = [:]
        func register(_ adapter: any ToolV2) {
            adapters[adapter.descriptor.id] = adapter
        }
        if enabled.contains("calculator") {
            try register(LegacyLocalToolAdapter(
                tool: CalculatorTool(),
                providerID: "builtin",
                trustRevision: "builtin.v1"
            ))
        }
        if enabled.contains("current_datetime") {
            try register(LegacyLocalToolAdapter(
                tool: DateTimeTool(),
                providerID: "builtin",
                trustRevision: "builtin.v1"
            ))
        }
        if enabled.contains("set_avatar_expression") {
            try register(LegacyLocalToolAdapter(
                tool: AvatarExpressionTool(executor: avatarExpressionExecutor),
                providerID: "builtin",
                trustRevision: "builtin.v1"
            ))
        }
        if enabled.contains("web_search") {
            try register(AppWebSearchToolAdapter(
                tool: WebSearchTool(session: session),
                trustRevision: "builtin.v1",
                remoteBackend: remoteWebSearchBackend
            ))
        }
        if enabled.contains("generate_image") {
            try register(AppImageGenerationToolAdapter(
                tool: ImageGenerationTool(),
                trustRevision: "builtin.v1",
                backendProvider: imageGenerationBackend
            ))
        }
        if enabled.contains("vision_analysis") {
            try register(AppVisionAnalysisToolAdapter(
                tool: VisionAnalysisTool(),
                trustRevision: "builtin.v1",
                backendProvider: visionAnalysisBackend
            ))
        }
        if enabled.contains("wikipedia") {
            try register(AppWikipediaToolAdapter(
                tool: WikipediaTool(session: session),
                trustRevision: "builtin.v1"
            ))
        }
        if enabled.contains("fetch_webpage") {
            try register(AppWebScraperToolAdapter(
                tool: WebScraperTool(session: session),
                trustRevision: "builtin.v1"
            ))
        }
        if enabled.contains("calendar_event_tool"), let eventStore {
            try register(AppSystemDataToolAdapter(
                tool: CalendarEventTool(store: eventStore),
                effects: [.localRead, .localWrite],
                destinationIdentity: "mobilellm.calendar",
                dataCategory: "user.calendar",
                userPreview: "Manage calendar events and schedule",
                trustRevision: "builtin.v1",
                timeoutMilliseconds: 10_000
            ))
        }
        if enabled.contains("reminder_task_tool"), let eventStore {
            try register(AppSystemDataToolAdapter(
                tool: ReminderTaskTool(store: eventStore),
                effects: [.localRead, .localWrite],
                destinationIdentity: "mobilellm.reminders",
                dataCategory: "user.reminders",
                userPreview: "Manage reminders and to-do lists for the user",
                trustRevision: "builtin.v1",
                timeoutMilliseconds: 10_000
            ))
        }
        if enabled.contains("location_info_tool"), let locationProvider {
            try register(AppSystemDataToolAdapter(
                tool: LocationInfoTool(provider: locationProvider),
                effects: [.localRead],
                destinationIdentity: "mobilellm.location",
                dataCategory: "user.location",
                userPreview: "Get device location and geocode addresses",
                trustRevision: "builtin.v1",
                timeoutMilliseconds: 15_000
            ))
        }
        let actualMapKit: (any MapKitProviding)?
        #if canImport(MapKit)
        actualMapKit = mapKitProvider ?? MapKitProvider()
        #else
        actualMapKit = mapKitProvider
        #endif
        if enabled.contains("map_kit_tool"), let actualMapKit {
            try register(AppSystemDataToolAdapter(
                tool: MapKitTool(provider: actualMapKit),
                effects: [.networkRead, .localRead],
                destinationIdentity: "mobilellm.maps",
                dataCategory: "maps.apple",
                userPreview: "Search places and routes with Apple Maps",
                trustRevision: "builtin.v1",
                timeoutMilliseconds: 25_000
            ))
        }
        if enabled.contains("shortcut_automation_tool"), let shortcutExecutor {
            try register(AppSystemDataToolAdapter(
                tool: ShortcutAutomationTool(executor: shortcutExecutor),
                effects: [.localWrite, .unknownExternal],
                destinationIdentity: "mobilellm.shortcuts",
                dataCategory: "user.shortcuts",
                userPreview: "Execute iOS Shortcuts automation",
                trustRevision: "builtin.v1",
                timeoutMilliseconds: 30_000
            ))
        }
        if enabled.contains("remember"), let memoryStore {
            try register(AppMemoryToolAdapter(
                tool: RememberTool(store: memoryStore),
                effects: [.localWrite],
                trustRevision: "builtin.v1"
            ))
        }
        if enabled.contains("recall"), let memoryStore {
            try register(AppMemoryToolAdapter(
                tool: RecallTool(store: memoryStore),
                effects: [.localRead],
                trustRevision: "builtin.v1"
            ))
        }
        var teamDescriptors: [AgentToolDescriptor] = []
        if let workflowAgents {
            for operation in WorkflowAgentToolOperation.allCases {
                let tool = try WorkflowAgentTool(operation: operation, service: workflowAgents)
                register(tool); teamDescriptors.append(tool.descriptor)
            }
            // Exact old frozen descriptors remain executable, but only the current schema is
            // advertised on fresh admission. Both versions use the same execution implementation.
            try register(WorkflowAgentTool(operation: .sendMessage, service: workflowAgents, legacyMessageSchema: true))
        }
        let builtins = try Self.catalog(
            enabledToolNames: enabledToolNames,
            memoryAvailable: memoryStore != nil,
            eventSeamAvailable: eventStore != nil,
            locationSeamAvailable: locationProvider != nil,
            shortcutSeamAvailable: shortcutExecutor != nil
        )
        self.snapshot = try ToolCatalogSnapshot(revision: builtins.revision,
            descriptors: builtins.descriptors + teamDescriptors,
            unavailable: builtins.unavailable)
        self.adapters = adapters
        self.mcpCache = mcpCache
    }

    private static func effects(for name: String) -> [AgentEffect] {
        switch name {
        case "web_search": [.networkRead]
        case "generate_image": [.networkRead]
        case "vision_analysis": [.networkRead]
        case "wikipedia", "fetch_webpage": [.networkRead]
        case "remember": [.localWrite]
        case "recall": [.localRead]
        case "calendar_event_tool", "reminder_task_tool": [.localRead, .localWrite]
        case "location_info_tool": [.localRead]
        case "map_kit_tool": [.networkRead, .localRead]
        case "shortcut_automation_tool": [.localWrite, .unknownExternal]
        default: [.localPure]
        }
    }

    private static func requiredCapabilities(for name: String) -> AgentCapabilitySet {
        AgentCapabilitySet(effects(for: name).compactMap(\.minimumCapability))
    }

    private static func idempotency(for name: String) -> ExternalIdempotency {
        // A write tool cannot declare pure-read idempotency (descriptor semantics validation).
        name == "remember" || name == "calendar_event_tool" || name == "reminder_task_tool" || name == "shortcut_automation_tool" || name == "generate_image"
            ? .nonIdempotent : .pureRead
    }

    private static func timeoutMilliseconds(for name: String) -> UInt64 {
        switch name {
        case "vision_analysis": 180_000
        case "generate_image": 90_000
        case "web_search", "wikipedia", "fetch_webpage", "shortcut_automation_tool": 30_000
        case "map_kit_tool": 25_000
        case "location_info_tool": 15_000
        case "reminder_task_tool", "calendar_event_tool": 10_000
        default: 5_000
        }
    }

    func localSnapshot() async throws -> ToolCatalogSnapshot { snapshot }

    func tool(for descriptorID: AgentToolDescriptorID) async throws -> (any ToolV2)? {
        if let adapter = adapters[descriptorID] { return adapter }
        if descriptorID.logicalID.providerID == "sandbox" { return try await sandboxTools?.adapter(for: descriptorID) }
        if let serviceID = AppDeepSeekWebToolAdapter.serviceID(from: descriptorID),
           let operation = [DeepSeekWebOperation.search, .fetch].first(where: { $0.toolName == descriptorID.logicalID.name }) {
            let adapter = try AppDeepSeekWebToolAdapter(operation: operation, serviceID: serviceID,
                                                      session: session,
                                                      enrichedSearch: AppDeepSeekWebToolAdapter.usesSearchContent(descriptorID),
                                                      resolveKey: deepSeekAPIKey)
            return adapter.descriptor.id == descriptorID ? adapter : nil
        }
        // MCP adapters are built lazily from the explicit discovery cache; a descriptor can only
        // appear in a frozen run if the user's setup/refresh flow discovered that server.
        let providerPrefix = "mcp."
        let providerID = descriptorID.logicalID.providerID
        guard providerID.hasPrefix(providerPrefix),
              let stableID = UUID(uuidString: String(providerID.dropFirst(providerPrefix.count))),
              let server = mcpCache.server(serverStableID: stableID)
        else { return nil }
        guard let spec = mcpCache.specs(serverStableID: stableID).first(where: {
            $0.name == descriptorID.logicalID.name
        }) else { return nil }
        return try MCPToolV2Adapter(
            client: MCPClient(server: server),
            spec: spec,
            serverStableID: stableID,
            trustRevision: "mcp.v1"
        )
    }
}

