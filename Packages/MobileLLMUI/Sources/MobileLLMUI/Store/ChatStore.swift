// SPDX-License-Identifier: MIT

import Foundation
import Observation
import AppRuntime
import LLMCore
import AgentContracts
import AgentRuntime

/// Everything `send()` mutates before an attachment reaches disk. Keeping this snapshot small and
/// explicit lets the asynchronous write path restore the composer + conversation without rolling back
/// unrelated edits such as pinning or other conversation metadata.
private struct AttachmentSendRollback: Sendable {
    let conversationID: UUID
    let userID: UUID
    var assistantID: UUID?
    let text: String
    let stagedImages: [PendingImage]
    let originalTitle: String
    let originalModelID: String
    let originalVariantID: String
    let originalUpdatedAt: Date
    var provisionalTitle: String? = nil
    var provisionalModelID: String? = nil
    var provisionalVariantID: String? = nil
    var provisionalUpdatedAt: Date? = nil

    func accepting(assistantID: UUID, conversation: Conversation) -> Self {
        var copy = self
        copy.assistantID = assistantID
        copy.provisionalTitle = conversation.title
        copy.provisionalModelID = conversation.modelID
        copy.provisionalVariantID = conversation.variantID
        copy.provisionalUpdatedAt = conversation.updatedAt
        return copy
    }
}

/// The @MainActor UI state owner (DESIGN §2.3). Holds the conversation mirror + the live streaming
/// state, talks to the `LLMEngine` actor over an `AsyncThrowingStream`, and autosaves through
/// `ConversationStore`. Only the small streaming strings mutate per token, so the message list never
/// churns mid-stream.
@MainActor
@Observable
public final class ChatStore {

    /// A reasoning-only EOS or token limit earns one answer completion attempt, not another full generation
    /// budget. Some weak reasoning models ignore `thinking=false`; this cap keeps the fallback genuinely
    /// bounded even when those discarded reasoning tokens continue until the engine's token limit.
    private static let answerRecoveryMaxTokens = 384

    // MARK: - Published state

    /// The in-memory mirror of live conversations, newest first (pinned on top).
    public internal(set) var conversations: [Conversation] = []
    public var activeID: UUID? {
        didSet {
            // Every navigation path — row selection, back, delete fallback, Undo, erase — invalidates the
            // previous conversation's asynchronous model restore. Keeping this at the state boundary avoids
            // one forgotten assignment letting a slow native load switch models after the user moved on.
            if activeID != oldValue {
                contextHistoryCache = nil
                cancelModelRestore?()
                speech?.stop(suppressCurrentTurn: false)
            }
        }
    }
    public var draft: String = "" {
        didSet {
            let nonEmpty = !draft.isEmpty
            if hasDraft != nonEmpty { hasDraft = nonEmpty }
            let sendable = nonEmpty && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if hasSendableDraft != sendable { hasSendableDraft = sendable }
        }
    }
    /// Published separately from `draft` so `Composer` only re-evaluates on empty↔non-empty transitions
    /// instead of on every keystroke / IME composition character.
    public private(set) var hasDraft: Bool = false
    public private(set) var hasSendableDraft: Bool = false
    /// Live in-flight turn; `nil` when idle.
    public private(set) var streaming: StreamingState?
    /// The id of the assistant message currently streaming, published separately from `streaming` so the
    /// thread list can decide *which* row is live WITHOUT re-reading the per-token `streaming` struct —
    /// only this leaf changes at start/stop, so the whole `ForEach` no longer re-diffs on every token.
    public private(set) var streamingMessageID: UUID?
    /// The model the engine is loaded with (kept in sync with `ModelManager.active` at the app shell).
    /// An EMPTY active conversation reseeds its remembered model to follow the switch — its record was
    /// only ever a placeholder, and leaving the stale seed made a relaunch "forget" the model you had
    /// switched to before saying anything.
    public var activeModel: LoadedModel? {
        didSet {
            // A (re)loaded local model makes followCurrent compaction viable again; drop only those
            // failures — a broken online/shortcut target does not heal from a model load.
            compactionFailedConversations = compactionFailedConversations.filter { $0.value != .followCurrent }
            guard !suppressEmptyConversationReseed else { return }
            guard let m = activeModel, let i = conversations.firstIndex(where: { $0.id == activeID }),
                  conversations[i].messages.isEmpty,
                  conversations[i].modelID != m.model.id || conversations[i].variantID != m.variant.id
            else { return }
            conversations[i].modelID = m.model.id
            conversations[i].variantID = m.variant.id
            persist(conversations[i])
        }
    }
    /// The composer's per-thread thinking toggle (seeded from Settings' default).
    public var thinkingEnabled: Bool
    /// Dictation language passthrough (the composer owns the mic UI but not AppSettings).
    public var dictationLocale: String? {
        get { settings.dictationLocale }
        set { settings.dictationLocale = newValue }
    }
    /// Tools passthrough — the composer shows and flips the same switch Settings owns, because a tool
    /// state you can't SEE from the chat reads as "tools don't work" (applies from the next send).
    public var toolsEnabled: Bool {
        get { settings.toolsEnabled }
        set { settings.toolsEnabled = newValue }
    }
    public private(set) var banner: Toast?
    /// Images staged in the composer for the next send — already downscaled + JPEG-re-encoded (never the
    /// raw 48 MP original). Capped at `maxAttachments`; cleared when the turn is sent. Held in memory
    /// only until send stamps them onto the user turn + writes them to disk.
    public private(set) var pendingImages: [PendingImage] = []
    private enum StagedFilePayload: Sendable {
        case data(Data)
        case fileURL(URL)

        func deleteTempFileIfNeeded() {
            if case let .fileURL(url) = self {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Text/document/media files staged in the composer for the next send.
    public private(set) var pendingFiles: [FileAttachment] = []
    /// Raw payloads for staged PDF, audio, and video attachments keyed by `FileAttachment.id`.
    private var pendingFileData: [UUID: StagedFilePayload] = [:]
    /// Derived video keyframe JPEGs keyed by `FileAttachment.id`, persisted alongside image attachments on send.
    private var pendingDerivedImages: [UUID: [(id: UUID, data: Data)]] = [:]
    /// True while an asynchronous media attachment extraction (audio transcription / video keyframing) is in flight.
    public private(set) var isProcessingAttachments: Bool = false
    /// In-flight asynchronous media extraction task, cancellable on clear or conversation switch.
    private var mediaExtractionTask: Task<Void, Never>?
    /// The durable agent runtime projection (spec §20). Nil only in tests/previews that deliberately
    /// exercise legacy chat behavior; production attaches it or fail-closes sending.
    public private(set) var agentRuns: AgentRunStore?
    /// Last agent-runtime send failure (diagnostics; toasts already surface it transiently).
    public private(set) var agentLastSendError: String?
    /// A production assembly failure disables sending instead of silently entering the legacy tool
    /// loop. Tests/previews may still intentionally construct a ChatStore without an AgentRunStore.
    public private(set) var agentRuntimeUnavailableReason: String?
    /// Durable workflow summaries (spec §23); nil keeps legacy behavior in tests/previews.
    public let workflowStore: WorkflowStore?
    /// App-assembled workflow launcher: (goal, conversationID, userMessageID, workflowID). The app
    /// creates the reserved parent run, persists the running message record, and drives the
    /// orchestrator to completion.
    public var workflowLaunch: (@MainActor (String, UUID, UUID, UUID) async throws -> Void)?
    /// Optional executor for triggering 3D avatar micro-expressions when the legacy in-process tool loop runs.
    public var avatarExpressionExecutor: (@Sendable (AvatarExpressionCommand) async -> String)?
    /// Lifecycle admission gate (spec §19.1): while backgrounded, no new user turn enters the run
    /// pipeline. Owned by `LifecycleCoordinator`.
    public private(set) var acceptingNewActions = true
    /// Fired when a durable agent run starts, so continued-processing can submit the eligible run.
    public var onAgentRunStarted: (@MainActor (UUID) -> Void)?
    /// Fired when a durable agent run reaches a terminal state, so continued-processing can complete
    /// or settle its system task.
    public var onAgentRunTerminal: (@MainActor (UUID, AgentTerminalReason) -> Void)?
    /// Whether this store is wired to the durable agent runtime. Production requires this for sends;
    /// an unwired test/preview can still exercise the isolated legacy implementation.
    public var agentRuntimeEnabled: Bool { agentRuns != nil }

    /// Whether any workflow is currently running in this conversation's app (spec §20: the top-right
    /// Workflow entry enables itself only while a workflow is active).
    public var hasRunningWorkflow: Bool {
        workflowStore?.hasRunningWorkflow ?? false
    }

    /// The most images a single turn may carry (keeps the mtmd prefill — and memory — bounded).
    public static let maxAttachments = 3

    // MARK: - Dependencies

    private let engine: any LLMEngine
    private let store: ConversationStore
    private let settings: AppSettings
    /// The tool seams injected at app assembly (nil in tests/previews). `eventStore` / `locationProvider`
    /// back the privacy-gated calendar / reminders / location tools. A tool is assembled only when BOTH its
    /// toggle is on AND its seam is present (see `ToolRegistry.assemble`).
    private let eventStore: (any EventStoring)?
    private let locationProvider: (any LocationProviding)?
    private let shortcutExecutor: (any ShortcutAutomationExecuting)?
    private let openAICredentials: (any OpenAICredentialStoring)?
    /// What the assistant remembers about the user. Read on every send to compose the memory block into the
    /// system prompt — the automatic recall that makes memory work with a 2B model that never thinks to
    /// call `recall` — and unwrapped to its durable store when the memory tools are assembled. Public so
    /// the memory screen edits the very list the prompt is composed from.
    public let memoryBook: MemoryBook?
    /// The per-conversation skill packs (Skills v1). Optional so tests/previews that don't exercise skills
    /// construct a `ChatStore` without one; then `activeSkill` is always nil and composition falls back to
    /// the base system prompt. Public so the composer's Skill menu + management sheet reach the same store.
    public let skillStore: SkillStore?
    /// Streaming & on-demand TTS coordinator (optional so isolated tests keep constructing ChatStore without audio).
    public let speech: StreamingSpeechCoordinator?
    /// Invoked right before composer dictation starts so an active voice call can yield the audio session.
    public var onBeforeDictation: (@MainActor () -> Void)?
    /// Observer notified when generation completes with final response text.
    public var onGenerationFinished: (@MainActor (String) -> Void)?
    /// Observer notified when generation starts.
    public var onGenerationStarted: (@MainActor () -> Void)?
    /// Observer notified when a shortcut automation task notification has been dispatched.
    public var onShortcutsTaskDispatched: (@MainActor () -> Void)?
    /// True while a manual `/compact` summarization pass is in flight.
    public private(set) var isCompacting = false
    private var genTask: Task<Void, Never>?
    @ObservationIgnored private var pendingStreamReasoning: String = ""
    @ObservationIgnored private var pendingStreamAnswer: String = ""
    @ObservationIgnored private var streamReasoningDirty: Bool = false
    @ObservationIgnored private var streamAnswerDirty: Bool = false
    @ObservationIgnored private var streamFlushTask: Task<Void, Never>?
    /// AppContainer uses this narrow synchronization hook when a model operation completes. Restoring a
    /// historical thread must update the engine identity without rewriting an empty, newly selected
    /// thread with a stale model from an earlier restore request.
    private var suppressEmptyConversationReseed = false
    /// The forward action attached to the current banner (Undo / Switch model), kept out of `Toast`
    /// so the value type stays `Equatable`.
    private var bannerAction: (@MainActor () -> Void)?
    private var bannerDismissTask: Task<Void, Never>?
    /// Conversations whose last autosave threw (disk full / unwritable), keyed by id so a Retry can
    /// re-persist exactly what failed. A save success clears its entry.
    private var pendingSaveFailures: [UUID: Conversation] = [:]
    /// The id of the save-failure banner currently on screen, so a burst of failures shows ONE banner
    /// (not one per turn) yet a later failure — after the banner is gone — surfaces a fresh one.
    private var persistFailureBannerID: UUID?
    /// Autosaves are ordered explicitly. Main-actor isolation does not order their work after each Task
    /// suspends in `ConversationStore`, so an untracked fire-and-forget save could otherwise land after a
    /// successful Delete All and recreate the conversation.
    private var persistenceTail: Task<Void, Never>?
    private var persistenceSequence: UInt64 = 0
    private var persistenceEpoch: UInt64 = 0
    /// Raised before an erase drains generation + autosaves. New mutations may still update transient UI,
    /// but no new conversation snapshot is allowed to enter the durable store until the erase finishes.
    private var conversationEraseInProgress = false
    /// Optimistically removed conversations stay excluded from any older launch-time disk snapshot. A
    /// `loadAllLive()` begun before the tombstone write can otherwise reinsert a chat after the user deleted
    /// it. IDs leave this set only when delete fails, Undo succeeds, or a full erase resets the session.
    private var locallyRemovedConversationIDs: Set<UUID> = []
    /// workflowID → assistant message id that already projected the workflow's final answer.
    /// Settings can be open in more than one macOS window. Each erase request owns a reservation so an
    /// earlier failing request cannot reopen persistence while another window is still deleting files.
    private var conversationEraseReservations = 0
    /// 最近一次传给快捷指令模型的配置哈希指纹（系统词 + 工具说明），用于检测中途是否切换了 Skill/开启了工具。
    private var lastShortcutsConfigFingerprint: [UUID: Int] = [:]
    /// How long a soft-deleted conversation stays undoable in-session before its file is purged from disk
    /// (the privacy promise — a deleted chat mustn't linger). Matches the Undo banner's auto-dismiss.
    static let undoWindow: TimeInterval = 5
    /// Tombstones older than this are swept (hard-deleted) on the next `load()`.
    static let tombstoneRetention: TimeInterval = 24 * 60 * 60
    /// Set by the app shell: reloads the active model if it was suspended to free memory while idle.
    /// Awaited right before generation, so a suspended big model comes back on the next send.
    /// Returns false when a lazy/suspended model could not become resident. Generation must stop at that
    /// boundary instead of calling an engine that has no loaded weights.
    public var ensureModelReady: (@Sendable () async -> Bool)?

    public init(engine: any LLMEngine, store: ConversationStore, settings: AppSettings,
                activeModel: LoadedModel? = nil,
                memoryBook: MemoryBook? = nil,
                eventStore: (any EventStoring)? = nil,
                locationProvider: (any LocationProviding)? = nil,
                shortcutExecutor: (any ShortcutAutomationExecuting)? = nil,
                skillStore: SkillStore? = nil,
                agentRuns: AgentRunStore? = nil,
                workflowStore: WorkflowStore? = nil,
                openAICredentials: (any OpenAICredentialStoring)? = nil,
                speech: StreamingSpeechCoordinator? = nil) {
        self.engine = engine
        self.store = store
        self.settings = settings
        self.activeModel = activeModel
        self.memoryBook = memoryBook
        self.eventStore = eventStore
        self.locationProvider = locationProvider
        self.shortcutExecutor = shortcutExecutor
        self.skillStore = skillStore
        self.agentRuns = agentRuns
        self.workflowStore = workflowStore
        self.openAICredentials = openAICredentials
        self.speech = speech
        self.thinkingEnabled = settings.thinkingDefault
        if let agentRuns {
            attachAgentRuntime(agentRuns)
        }
        if let workflowStore {
            workflowStore.onWorkflowChanged = { [weak self] workflowID in
                self?.refreshWorkflowRecord(workflowID: workflowID)
            }
        }
    }

    /// Wires the durable agent runtime projection into chat. Called at app assembly after the
    /// container exists (the runtime needs a snapshot closure that reads this store).
    public func attachAgentRuntime(_ agentRuns: AgentRunStore) {
        agentRuntimeUnavailableReason = nil
        agentLastSendError = nil
        self.agentRuns = agentRuns
        agentRuns.onAnswer = { [weak self] conversationID, assistantMessageID, text, reasoning, steps in
            self?.commitAgentAnswer(
                conversationID: conversationID,
                assistantMessageID: assistantMessageID,
                text: text,
                reasoning: reasoning,
                steps: steps
            )
        }
        agentRuns.onRunFailed = { [weak self] conversationID, assistantMessageID, message in
            self?.commitAgentFailure(
                conversationID: conversationID,
                assistantMessageID: assistantMessageID,
                message: message
            )
        }
        agentRuns.onRunTerminated = { [weak self] conversationID, assistantMessageID, reason, message in
            self?.settleAgentRunTerminal(
                conversationID: conversationID,
                assistantMessageID: assistantMessageID,
                reason: reason,
                message: message
            )
        }
        agentRuns.onRunStarted = { [weak self] conversationID, assistantMessageID in
            self?.agentRunDidStart(
                conversationID: conversationID,
                assistantMessageID: assistantMessageID
            )
        }
        agentRuns.onEphemeral = { [weak self] conversationID, kind, delta in
            guard let self, self.activeID == conversationID, self.streaming != nil else { return }
            switch kind {
            case .reasoning:
                self.appendStreamReasoning(delta)
            case .answer:
                self.appendStreamAnswer(delta)
            case .discardProvisionalAnswer:
                self.flushStreamingBuffer()
                self.streaming?.answer = ""
                self.speech?.discardBufferedStream()
                if self.streaming?.phase != .stopping {
                    self.streaming?.phase = .warming
                }
            case .toolCall(let name):
                self.flushStreamingBuffer()
                self.pauseReasoningClock()
                if self.streaming?.phase != .stopping {
                    self.streaming?.phase = .answering
                }
                if let idx = self.streaming?.toolActivity.lastIndex(where: { $0.result == nil && $0.name == name }) {
                    self.streaming?.toolActivity[idx].arguments += delta
                } else {
                    self.streaming?.toolActivity.append(ToolRun(name: name, arguments: delta, result: nil))
                }
            case .toolResult(let name):
                let matchingIndex = self.streaming?.toolActivity.firstIndex(where: { activity in
                    guard activity.result == nil else { return false }
                    if activity.name == name { return true }
                    if name.hasSuffix("." + activity.name) || name.hasSuffix(":" + activity.name) { return true }
                    if activity.name.hasSuffix("." + name) || activity.name.hasSuffix(":" + name) { return true }
                    return false
                }) ?? self.streaming?.toolActivity.firstIndex(where: { $0.result == nil })
                if let idx = matchingIndex {
                    self.streaming?.toolActivity[idx].result = delta
                }
            }
        }
    }

    /// Synchronize the engine selection into chat state. Explicit Models → Use operations may reseed an
    /// empty placeholder thread; historical-conversation restoration never may, because a superseded
    /// restore completing late must not overwrite the newly selected thread's remembered variant.
    // MARK: - Streaming Coalescing Buffer (50ms / 20fps gate aligned with kelivo)

    private func appendStreamReasoning(_ delta: String) {
        guard !delta.isEmpty, streaming != nil else { return }
        let isFirstToken = (streaming?.reasoning.isEmpty == true) && pendingStreamReasoning.isEmpty
        if streaming?.warmingNote != nil { streaming?.warmingNote = nil }
        if streaming?.thinkingStartedAt == nil { streaming?.thinkingStartedAt = Date() }
        if streaming?.phase != .stopping && streaming?.phase != .thinking {
            streaming?.phase = .thinking
        }
        pendingStreamReasoning.append(contentsOf: delta)
        streamReasoningDirty = true
        if isFirstToken {
            flushStreamingBuffer()
        } else {
            scheduleStreamingFlush()
        }
    }

    private func appendStreamAnswer(_ delta: String) {
        guard !delta.isEmpty, streaming != nil else { return }
        let isFirstToken = (streaming?.answer.isEmpty == true) && pendingStreamAnswer.isEmpty
        pauseReasoningClock()
        if streaming?.warmingNote != nil { streaming?.warmingNote = nil }
        if streaming?.phase != .stopping && streaming?.phase != .answering {
            flushStreamingBuffer()
            streaming?.phase = .answering
        }
        pendingStreamAnswer.append(contentsOf: delta)
        streamAnswerDirty = true
        speech?.feed(delta: delta, messageID: streaming?.messageID)
        if isFirstToken {
            flushStreamingBuffer()
        } else {
            scheduleStreamingFlush()
        }
    }

    private func scheduleStreamingFlush() {
        guard streamFlushTask == nil else { return }
        let intervalNs: UInt64 = isOnlineActive ? 16_000_000 : 33_000_000
        streamFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: intervalNs)
            guard let self else { return }
            self.streamFlushTask = nil
            self.flushStreamingBuffer()
        }
    }

    private func flushStreamingBuffer() {
        streamFlushTask?.cancel()
        streamFlushTask = nil
        guard streaming != nil else {
            resetStreamingBuffer()
            return
        }
        if streamReasoningDirty {
            streamReasoningDirty = false
            if !pendingStreamReasoning.isEmpty {
                streaming?.reasoning += pendingStreamReasoning
                pendingStreamReasoning.removeAll(keepingCapacity: true)
            }
        }
        if streamAnswerDirty {
            streamAnswerDirty = false
            if !pendingStreamAnswer.isEmpty {
                streaming?.answer += pendingStreamAnswer
                pendingStreamAnswer.removeAll(keepingCapacity: true)
            }
        }
    }

    private func resetStreamingBuffer() {
        streamFlushTask?.cancel()
        streamFlushTask = nil
        streamReasoningDirty = false
        streamAnswerDirty = false
        pendingStreamReasoning.removeAll(keepingCapacity: false)
        pendingStreamAnswer.removeAll(keepingCapacity: false)
    }

    public func synchronizeActiveModel(_ model: LoadedModel?, reseedEmptyConversation: Bool) {
        suppressEmptyConversationReseed = !reseedEmptyConversation
        activeModel = model
        suppressEmptyConversationReseed = false
    }

    // MARK: - Loading

    /// Hydrate the conversation LIST from disk (call once at launch). Launch deliberately has no active
    /// thread unless the user has already entered or created one while bootstrap was awaiting another
    /// store. In that case the live mirror wins per id and its selection is preserved: launch hydration
    /// must never navigate the user back out of work they already started. Sweeps stale tombstones first
    /// so a deleted chat doesn't survive on disk past its retention window (DESIGN §2.4 — the privacy
    /// promise).
    public func load() async {
        guard !conversationEraseInProgress else { return }
        let epoch = persistenceEpoch
        await store.sweepExpiredTombstones(olderThan: Self.tombstoneRetention)
        let loaded = await store.loadAllLive().sorted(by: Self.recency)
        guard persistenceEpoch == epoch, !conversationEraseInProgress else { return }

        // The main actor is re-entrant across the store awaits above. A user can therefore create/select
        // a thread while bootstrap is still reading memory or conversations. Merge at the commit point,
        // preferring the live value for duplicate ids, instead of replacing the mirror with an older disk
        // snapshot. On an ordinary cold launch `conversations` and `activeID` are empty, so this reduces to
        // the original "load history, select nothing" behavior.
        commitLoadedConversations(loaded)
    }

    /// Commit a launch snapshot against the current live mirror. Internal so the stale-snapshot contract can
    /// be tested deterministically without adding timing hooks to the durable ConversationStore actor.
    func commitLoadedConversations(_ loaded: [Conversation]) {
        let live = conversations
        let liveIDs = Set(live.map(\.id))
        var neutralLoaded = loaded
        for conversationIndex in neutralLoaded.indices {
            for messageIndex in neutralLoaded[conversationIndex].messages.indices
                where neutralLoaded[conversationIndex].messages[messageIndex]
                    .workflowRecord?.dynamic != nil
            {
                neutralLoaded[conversationIndex].messages[messageIndex]
                    .workflowRecord?.isAttachedInCurrentProcess = false
            }
        }
        conversations = (live + neutralLoaded.filter {
            !liveIDs.contains($0.id) && !locallyRemovedConversationIDs.contains($0.id)
        }).sorted(by: Self.recency)
        if let selected = activeID, !conversations.contains(where: { $0.id == selected }) {
            activeID = nil
        }
    }

    private static func recency(_ a: Conversation, _ b: Conversation) -> Bool {
        if a.pinned != b.pinned { return a.pinned }
        return a.updatedAt > b.updatedAt
    }

    public var activeConversation: Conversation? {
        guard let activeID else { return nil }
        return conversations.first { $0.id == activeID }
    }

    public var activeIndex: Int? {
        guard let activeID else { return nil }
        return conversations.firstIndex { $0.id == activeID }
    }

    /// Exact persisted conversation lookup for app-assembly snapshots and recovery. Runtime work is
    /// bound to its recorded conversation id, never whichever thread happens to be visible.
    public func conversation(id: UUID) -> Conversation? {
        conversations.first { $0.id == id }
    }

    /// The online service model when the user selected it AND a model id is configured. The API key is
    /// not checked here (Settings only enables the toggle once a key exists, and removing the key turns
    /// it off); a run that somehow reaches generation without a key fails closed in the provider.
    public var onlineModelID: String? { settings.onlineModelID }

    /// Stable id of the active online service (Keychain account + approval destination scope).
    public var onlineServiceID: String? { settings.onlineServiceID }

    /// Whether the ACTIVE thread remembers an online service identity.
    public var isOnlineThread: Bool {
        guard let convo = activeConversation else { return false }
        return OnlineModelIdentity.serviceParts(fromConversationModelID: convo.modelID) != nil
    }

    /// Effective online reasoning for the next send: the thread's explicit per-conversation override,
    /// else the global Thinking default (same default local conversations start from).
    public var onlineReasoningEnabled: Bool {
        guard isOnlineActive else { return false }
        if let convo = activeConversation, let override = convo.onlineReasoningEnabled {
            return override
        }
        return settings.thinkingDefault
    }

    /// The single composer thinking control: online threads persist their own override on the
    /// conversation record; local threads keep the session toggle.
    public var composerThinkingEnabled: Bool {
        get { isOnlineActive ? onlineReasoningEnabled : thinkingEnabled }
        set {
            if isOnlineActive, let convo = activeConversation,
               let idx = conversations.firstIndex(where: { $0.id == convo.id })
            {
                conversations[idx].onlineReasoningEnabled = newValue
                persist(conversations[idx])
            } else {
                thinkingEnabled = newValue
            }
        }
    }

    /// The active thread's per-conversation context override (nil = follow the global setting).
    public var conversationContextOverride: Int? { activeConversation?.contextLength }

    /// Context request for the next LOCAL run: thread override, else the global local setting.
    public var localContextRequest: Int { conversationContextOverride ?? settings.contextLength }

    /// Context request for the next ONLINE run: thread override, else the global online setting.
    public var onlineContextRequest: Int {
        conversationContextOverride ?? settings.onlineContextLength
    }

    /// Persist a per-conversation context override (nil = follow the global setting again).
    public func setConversationContextLength(_ value: Int?) {
        guard let convo = activeConversation,
              let idx = conversations.firstIndex(where: { $0.id == convo.id }) else { return }
        conversations[idx].contextLength = value
        persist(conversations[idx])
    }

    /// The active thread's stored approval-mode override (nil = follow the product default).
    /// Changing it applies from the next send; the mode is frozen into each run.
    public var conversationApprovalMode: AgentApprovalMode? {
        get { activeConversation?.approvalMode }
        set {
            guard let convo = activeConversation,
                  let idx = conversations.firstIndex(where: { $0.id == convo.id }) else { return }
            conversations[idx].approvalMode = newValue
            persist(conversations[idx])
        }
    }

    /// The effective approval mode for the next send: thread override, else the product default
    /// Safe preset (spec §15.2) — safe in-app/read/online operations run without prompts, while
    /// writes, unknown-external, destructive, financial, and code-execution still ask.
    public var effectiveApprovalMode: AgentApprovalMode {
        conversationApprovalMode ?? .safePreset
    }

    /// The active thread's reasoning effort (nil = medium). Applies whenever reasoning is enabled.
    public var conversationReasoningEffort: ReasoningEffort? {
        get { activeConversation?.reasoningEffort }
        set {
            guard let convo = activeConversation,
                  let idx = conversations.firstIndex(where: { $0.id == convo.id }) else { return }
            conversations[idx].reasoningEffort = newValue
            persist(conversations[idx])
        }
    }

    /// Effective effort for the next send: thread override, else medium (spec §15.3).
    public var effectiveReasoningEffort: ReasoningEffort {
        conversationReasoningEffort ?? .medium
    }

    /// The active thread's per-conversation system prompt preset override (nil = follow global default).
    public var conversationSystemPromptID: String? {
        get { activeConversation?.systemPromptID }
        set {
            guard let convo = activeConversation,
                  let idx = conversations.firstIndex(where: { $0.id == convo.id }) else { return }
            conversations[idx].systemPromptID = newValue
            persist(conversations[idx])
        }
    }

    /// The effective base system prompt for the active thread.
    public var effectiveBaseSystemPrompt: String {
        settings.effectiveSystemPrompt(id: conversationSystemPromptID)
    }

    /// The active thread's sampling overrides (nil field = follow the global setting).
    public var conversationSamplingOverride: ConversationSampling? { activeConversation?.sampling }

    public var conversationTemperature: Double {
        conversationSamplingOverride?.temperature ?? settings.temperature
    }

    public var conversationTopP: Double {
        conversationSamplingOverride?.topP ?? settings.topP
    }

    /// True when the active ONLINE thread uses the service's own model output maximum (0 = auto).
    /// Local threads always have a finite engine budget, so this is always false for them.
    public var isOnlineOutputBudgetAuto: Bool {
        guard isOnlineActive else { return false }
        if let override = conversationSamplingOverride?.maxTokens { return override == 0 }
        return settings.onlineMaxTokens == 0
    }

    /// Effective finite output ceiling used for runtime accounting. Online auto mode maps 0 to the
    /// conversation's context window (the service metadata, when configured, may clamp it further).
    public var conversationMaxTokens: Int {
        if let override = conversationSamplingOverride?.maxTokens {
            if isOnlineActive && override == 0 { return onlineContextRequest }
            return override
        }
        if isOnlineActive {
            return settings.onlineMaxTokens == 0 ? onlineContextRequest : settings.onlineMaxTokens
        }
        return settings.maxTokens
    }

    /// Human-facing label for the sampling row: "Auto" when the online service picks its own max,
    /// otherwise the concrete token count.
    public var conversationOutputBudgetLabel: String {
        isOnlineActive && isOnlineOutputBudgetAuto ? "Auto" : "\(conversationMaxTokens)"
    }

    /// Effective sampling configuration for this thread, combining global settings with per-thread overrides.
    public func effectiveSampling(for model: LLMModel?) -> Sampling {
        var params = settings.sampling(
            thinking: thinkingEnabled && settings.thinkingDisplay != .hidden,
            model: model
        )
        params.maxTokens = conversationMaxTokens
        params.temperature = conversationTemperature
        params.topP = conversationTopP
        let requestedCap = isOnlineActive ? onlineContextRequest : localContextRequest
        if let model {
            params.contextTokenCap = ContextPolicy.effective(
                requested: requestedCap,
                model: model
            )
        } else {
            params.contextTokenCap = requestedCap
        }
        return params
    }

    /// The effective context cap (in tokens) at which the engine actually runs for the active conversation,
    /// taking into account online ceilings, local model native limits, and per-conversation overrides.
    public var effectiveContextTokenCap: Int {
        if isOnlineActive {
            return min(onlineContextRequest, OnlineModelIdentity.maximumContextTokens)
        }
        return effectiveSampling(for: activeModel?.model).contextTokenCap
    }

    /// Set one per-conversation sampling field; nil restores "follow the global setting".
    public func setConversationTemperature(_ value: Double?) {
        mutateConversationSampling { $0.temperature = value }
    }

    public func setConversationTopP(_ value: Double?) {
        mutateConversationSampling { $0.topP = value }
    }

    public func setConversationMaxTokens(_ value: Int?) {
        // 0 means "auto" and only exists for online services; local engines need a finite budget.
        guard isOnlineActive || value != 0 else { return }
        mutateConversationSampling { $0.maxTokens = value }
    }

    private func mutateConversationSampling(_ mutate: (inout ConversationSampling) -> Void) {
        guard let convo = activeConversation,
              let idx = conversations.firstIndex(where: { $0.id == convo.id }) else { return }
        var sampling = conversations[idx].sampling ?? ConversationSampling()
        mutate(&sampling)
        conversations[idx].sampling = (sampling == ConversationSampling()) ? nil : sampling
        persist(conversations[idx])
    }

    /// Whether the next turn routes to the online provider. First-class model choice: it needs no local
    /// weights and no `activeModel`, so a device with zero installed models can still chat online.
    public var isOnlineActive: Bool { onlineModelID != nil }
    /// True when the active online service has its `supportsVision` toggle enabled.
    public var onlineSupportsVision: Bool {
        guard isOnlineActive else { return false }
        return settings.onlineActiveService?.supportsVision ?? false
    }
    /// True when the active online main model reads attachments natively (bypasses `vision_analysis`).
    public var isOnlineDirectVisionActive: Bool {
        isOnlineActive && onlineSupportsVision
    }
    /// True when both the Tools master switch and the `vision_analysis` sub-switch are enabled.
    public var isVisionToolEnabled: Bool {
        settings.isVisionToolEnabled
    }
    /// True when attachments should be delegated to the configured online `vision_analysis` tool
    /// (i.e. not using an online main model with `supportsVision`, vision tool enabled, and service configured).
    public var usesCloudVisionToolForAttachments: Bool {
        !isOnlineDirectVisionActive && isVisionToolEnabled && settings.visionOnlineService != nil
    }
    /// Controls visibility of the Upload File menu item in the chat composer.
    public var canShowUploadFile: Bool {
        isOnlineDirectVisionActive || isVisionToolEnabled
    }
    public var isShortcutsActive: Bool { settings.shortcutsModelActive }

    /// Reads `streamingMessageID` (changes only at start/stop) rather than the per-token `streaming`
    /// struct, so views gating on busy-state (the composer) aren't invalidated on every token. Both are
    /// always assigned together on the main actor.
    public var isStreaming: Bool { streamingMessageID != nil }
    public var hasModel: Bool { activeModel != nil || isOnlineActive || isShortcutsActive }
    public var canSend: Bool {
        acceptingNewActions && !conversationEraseInProgress && agentRuntimeUnavailableReason == nil
            && hasModel && streamingMessageID == nil && !isCompacting && !isProcessingAttachments
            && (hasSendableDraft || !pendingImages.isEmpty || !pendingFiles.isEmpty)
    }

    /// Marks the production agent path unavailable. This is intentionally sticky for the process:
    /// recovering safely requires rebuilding the composition root, so the user should relaunch.
    public func markAgentRuntimeUnavailable(_ reason: String) {
        agentRuntimeUnavailableReason = reason
        agentLastSendError = reason
    }

    /// The lifecycle coordinator calls this at the foreground→background boundary and back.
    public func setAcceptingNewActions(_ value: Bool) {
        acceptingNewActions = value
    }

    /// Header/switcher label for whatever will answer the next turn.
    public var activeModelLabel: String {
        if settings.shortcutsModelActive {
            return "\(settings.shortcutsModelName) (快捷指令)"
        }
        if let service = settings.onlineActiveService {
            return OnlineModelIdentity.displayLabel(service.name)
        }
        return activeModel?.subtitle ?? "No model"
    }

    public var activeModelTitle: String {
        if settings.shortcutsModelActive { return activeModelLabel }
        if let model = settings.onlineActiveService?.modelID, !model.isEmpty { return model }
        return activeModelLabel
    }

    public var isWorkflowDraft: Bool { Self.workflowGoal(in: draft) != nil }

    public func prepareWorkflowDraft() {
        if !isWorkflowDraft { draft = "/workflow " + draft }
    }

    public func useRegularChatDraft() {
        if let goal = Self.workflowGoal(in: draft) { draft = goal }
    }

    /// The durable generation identity for the current selection: online when active, else the local
    /// model. Also used to stamp conversations so a thread remembers its model across relaunch.
    private func currentGenerationModel() -> GenerationModel? {
        if settings.shortcutsModelActive {
            return GenerationModel(
                modelID: "shortcuts:\(settings.shortcutsShortcutName)",
                variantID: "shortcuts.default",
                displayName: "\(settings.shortcutsModelName) (快捷指令)",
                engine: .shortcuts
            )
        }
        if let service = settings.onlineActiveService {
            return GenerationModel(
                modelID: OnlineModelIdentity.conversationModelID(service.id, model: service.modelID ?? ""),
                variantID: OnlineModelIdentity.variantID,
                displayName: OnlineModelIdentity.displayLabel(service.modelID ?? service.name),
                engine: .online
            )
        }
        return activeModel.map(GenerationModel.init)
    }

    private func currentToolDialect() -> ToolDialect {
        guard let model = activeModel else { return .qwen }
        return ToolDialect(model.model.architecture.promptTemplate)
    }

    // MARK: - Composer attachments

    /// Room for another staged image (the photo affordance disables at the cap).
    public var canAttachMoreImages: Bool {
        !conversationEraseInProgress && streamingMessageID == nil && pendingImages.count < Self.maxAttachments
    }

    /// Stage a picked/pasted image for the next send. Downscales + re-encodes to JPEG BEFORE storing so a
    /// 48 MP photo never rides the prompt or sits in memory at full size. No-op past the cap or when the
    /// bytes aren't a decodable image. Returns whether the image was added (so the UI can toast on reject).
    @discardableResult
    public func attach(imageData: Data) -> Bool {
        guard canAttachMoreImages, let jpeg = ImageAttachment.downscaledJPEG(from: imageData) else { return false }
        pendingImages.append(PendingImage(data: jpeg))
        return true
    }

    public func removePendingImage(_ id: UUID) {
        pendingImages.removeAll { $0.id == id }
    }

    public func clearPendingImages() {
        pendingImages.removeAll()
    }

    /// Release transient KV/vision buffers on the active engine before launching the system camera
    /// so camera capture doesn't collide with Jetsam highwater limits.
    public func prepareMemoryForCamera() async {
        await engine.releaseTransientMemory()
    }

    public var canAttachMoreFiles: Bool {
        !conversationEraseInProgress && streamingMessageID == nil && !isProcessingAttachments && pendingFiles.count < Self.maxAttachments
    }

    /// Extracts text or media metadata/transcripts from user-selected files (TXT, MD, source code, PDF,
    /// audio, video) and stages them for the next turn. When cloud `vision_analysis` is active, stages
    /// raw files directly up to 50 MB without local truncation or OCR.
    public func attach(fileURLs urls: [URL]) {
        guard !conversationEraseInProgress, streamingMessageID == nil else { return }
        if usesCloudVisionToolForAttachments {
            var firstError: String?
            var hitLimit = false
            for url in urls {
                guard pendingFiles.count < Self.maxAttachments else {
                    hitLimit = true
                    break
                }
                do {
                    let staged = try DocumentTextExtractor.stageRawFileForCloudVision(from: url)
                    pendingFiles.append(staged.attachment)
                    pendingFileData[staged.attachment.id] = .fileURL(staged.stagedFileURL)
                } catch {
                    if firstError == nil {
                        firstError = error.localizedDescription
                    }
                }
            }
            if let firstError {
                showToast(Toast(firstError, kind: .warning, autoDismiss: 5))
            } else if hitLimit {
                showToast(Toast("You can attach up to \(Self.maxAttachments) files per message.", kind: .warning, autoDismiss: 4))
            }
            return
        }
        let maxChars = DocumentTextExtractor.recommendedMaxCharacters(
            contextTokenCap: effectiveContextTokenCap,
            isOnline: isOnlineActive
        )
        var addedTruncatedNames: [String] = []
        var firstError: String?
        var hitLimit = false
        var mediaURLs: [URL] = []
        var scannedPDFs: [(attachment: FileAttachment, data: Data)] = []

        for url in urls {
            if MediaAttachmentExtractor.isMediaExtension(url.pathExtension) {
                mediaURLs.append(url)
                continue
            }
            guard pendingFiles.count + scannedPDFs.count < Self.maxAttachments else {
                hitLimit = true
                break
            }
            do {
                let result = try DocumentTextExtractor.extractWithRawData(from: url, maxCharacters: maxChars)
                if result.attachment.fileExtension == "pdf",
                   result.attachment.extractedText.isEmpty,
                   let rawPDFData = result.rawPDFData {
                    scannedPDFs.append((attachment: result.attachment, data: rawPDFData))
                    continue
                }
                pendingFiles.append(result.attachment)
                if let rawPDFData = result.rawPDFData {
                    pendingFileData[result.attachment.id] = .data(rawPDFData)
                }
                if result.attachment.isTruncated {
                    addedTruncatedNames.append("\(result.attachment.fileName) (\(result.attachment.retainedPercent)%)")
                }
            } catch {
                if firstError == nil {
                    firstError = error.localizedDescription
                }
            }
        }

        if let firstError {
            showToast(Toast(firstError, kind: .warning, autoDismiss: 5))
        } else if !addedTruncatedNames.isEmpty {
            let list = addedTruncatedNames.joined(separator: ", ")
            showToast(Toast("File too long — truncated to fit context: \(list)", kind: .warning, autoDismiss: 5))
        } else if hitLimit && mediaURLs.isEmpty && scannedPDFs.isEmpty {
            showToast(Toast("You can attach up to \(Self.maxAttachments) files per message.", kind: .warning, autoDismiss: 4))
        }

        guard !mediaURLs.isEmpty || !scannedPDFs.isEmpty else { return }
        if pendingFiles.count >= Self.maxAttachments {
            showToast(Toast("You can attach up to \(Self.maxAttachments) files per message.", kind: .warning, autoDismiss: 4))
            return
        }

        let speechLocale = self.dictationLocale
        mediaExtractionTask?.cancel()
        isProcessingAttachments = true
        mediaExtractionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isProcessingAttachments = false
                self.mediaExtractionTask = nil
            }
            var mediaTruncatedNames: [String] = []
            var mediaFirstError: String?
            var mediaHitLimit = false

            for item in scannedPDFs {
                if Task.isCancelled { break }
                guard self.pendingFiles.count < Self.maxAttachments else {
                    mediaHitLimit = true
                    break
                }
                let ocrAttachment = await DocumentTextExtractor.applyPDFOCRFallback(
                    to: item.attachment,
                    rawPDFData: item.data,
                    maxCharacters: maxChars
                )
                if Task.isCancelled { break }
                self.pendingFiles.append(ocrAttachment)
                self.pendingFileData[ocrAttachment.id] = .data(item.data)
                if ocrAttachment.isTruncated {
                    mediaTruncatedNames.append("\(ocrAttachment.fileName) (\(ocrAttachment.retainedPercent)%)")
                }
            }

            for url in mediaURLs {
                if Task.isCancelled { break }
                guard self.pendingFiles.count < Self.maxAttachments else {
                    mediaHitLimit = true
                    break
                }
                do {
                    let result = try await MediaAttachmentExtractor.extract(
                        from: url,
                        maxCharacters: maxChars,
                        extractVideoKeyframes: true,
                        localeIdentifier: speechLocale
                    )
                    if Task.isCancelled {
                        try? FileManager.default.removeItem(at: result.stagedFileURL)
                        break
                    }
                    self.pendingFiles.append(result.attachment)
                    self.pendingFileData[result.attachment.id] = .fileURL(result.stagedFileURL)
                    if !result.derivedImages.isEmpty {
                        self.pendingDerivedImages[result.attachment.id] = result.derivedImages
                    }
                    if result.attachment.isTruncated {
                        mediaTruncatedNames.append("\(result.attachment.fileName) (\(result.attachment.retainedPercent)%)")
                    }
                } catch is CancellationError {
                    break
                } catch {
                    if mediaFirstError == nil {
                        mediaFirstError = error.localizedDescription
                    }
                }
            }

            guard !Task.isCancelled else { return }
            if let mediaFirstError {
                self.showToast(Toast(mediaFirstError, kind: .warning, autoDismiss: 5))
            } else if !mediaTruncatedNames.isEmpty {
                let list = mediaTruncatedNames.joined(separator: ", ")
                self.showToast(Toast("Transcript too long — truncated to fit context: \(list)", kind: .warning, autoDismiss: 5))
            } else if mediaHitLimit {
                self.showToast(Toast("You can attach up to \(Self.maxAttachments) files per message.", kind: .warning, autoDismiss: 4))
            }
        }
    }

    public func removePendingFile(_ id: UUID) {
        pendingFiles.removeAll { $0.id == id }
        if let payload = pendingFileData.removeValue(forKey: id) {
            payload.deleteTempFileIfNeeded()
        }
        pendingDerivedImages.removeValue(forKey: id)
    }

    public func clearPendingFiles() {
        cancelMediaExtraction()
        pendingFiles.removeAll()
        for payload in pendingFileData.values {
            payload.deleteTempFileIfNeeded()
        }
        pendingFileData.removeAll()
        pendingDerivedImages.removeAll()
    }

    private func detachPendingFilesForSend() {
        cancelMediaExtraction()
        pendingFiles.removeAll()
        pendingFileData.removeAll()
        pendingDerivedImages.removeAll()
    }

    private func cancelMediaExtraction() {
        mediaExtractionTask?.cancel()
        mediaExtractionTask = nil
        isProcessingAttachments = false
    }

    /// Load a persisted attachment's bytes (for thumbnail rendering in a committed user turn).
    public func attachmentData(_ ref: ImageRef) async -> Data? {
        await store.attachmentData(ref.id)
    }

    // MARK: - Conversation lifecycle

    /// Create + activate a fresh conversation (no-op if the newest thread is already an empty, unused
    /// one). Deliberately does NOT require a resident model — a flagship lets you create and browse
    /// threads model-less and gates only SENDING (`send`/`canSend`), so the pencil + empty-state CTA are
    /// never dead. The record seeds its model id from the active model, else the default (its real model
    /// is stamped on the first send).
    @discardableResult
    public func newConversation() -> Conversation? {
        guard !conversationEraseInProgress else { return nil }
        // New Chat is an explicit intent even when it reuses the one empty placeholder and activeID does
        // not change; any historical restore attached to that placeholder is no longer authoritative.
        cancelModelRestore?()
        if let existing = conversations.first(where: { $0.messages.isEmpty }),
           let i = conversations.firstIndex(where: { $0.id == existing.id }) {
            // Reusing a leftover empty thread must also refresh its model seed — it may have been
            // created under a different model, and a stale seed survives relaunch as a surprise switch.
            if let generation = currentGenerationModel() {
                conversations[i].modelID = generation.modelID
                conversations[i].variantID = generation.variantID
                persist(conversations[i])
            }
            materializeToolPolicyIfNeeded(at: i)
            activeID = existing.id
            return conversations[i]
        }
        let seed = currentGenerationModel()
        let convo = Conversation(modelID: seed?.modelID ?? settings.defaultModelID,
                                 variantID: seed?.variantID ?? "",
                                 toolPolicy: globalToolTemplate())
        conversations.insert(convo, at: 0)
        activeID = convo.id
        // Persisted immediately (not on first send) so an empty draft remains available in the list after
        // a relaunch. Launch still leaves every conversation unselected. At most one empty thread ever
        // exists (the reuse branch above), so this never litters the list.
        persist(convo)
        return convo
    }

    /// Marks a context-clear divider after the latest message in the active conversation so visible
    /// history stays on screen while subsequent turns only see messages after the divider.
    @discardableResult
    public func clearActiveConversation() -> Bool {
        guard !isStreaming, !isCompacting else {
            showToast(Toast("Stop generating before clearing context.", kind: .warning, autoDismiss: 3))
            return false
        }
        guard let i = activeIndex else { return false }
        guard let lastMessageID = conversations[i].messages.last?.id else {
            showToast(Toast("No context to clear.", autoDismiss: 2))
            return false
        }
        if conversations[i].contextCutoffMessageID == lastMessageID {
            showToast(Toast("Context already cleared.", autoDismiss: 2))
            return false
        }
        let id = conversations[i].id
        conversations[i].contextCutoffMessageID = lastMessageID
        conversations[i].compactionSummary = nil
        conversations[i].compactionCutoffMessageID = nil
        conversations[i].updatedAt = Date()
        compactionFailedConversations[id] = nil
        lastShortcutsConfigFingerprint.removeValue(forKey: id)
        contextHistoryCache = nil
        contextOverheadCache = nil
        persist(conversations[i])
        showToast(Toast("Context cleared.", autoDismiss: 2))
        return true
    }

    /// Removes the active context-clear divider so prior messages rejoin the model context.
    public func restoreClearedContext() {
        guard !isStreaming, !isCompacting else {
            showToast(Toast("Wait for the current operation to finish.", kind: .warning, autoDismiss: 3))
            return
        }
        guard let i = activeIndex, conversations[i].contextCutoffMessageID != nil else { return }
        conversations[i].contextCutoffMessageID = nil
        conversations[i].updatedAt = Date()
        contextHistoryCache = nil
        contextOverheadCache = nil
        persist(conversations[i])
        showToast(Toast("Context restored.", autoDismiss: 2))
    }

    /// Manually compacts the active conversation regardless of the auto-compaction threshold.
    public func manualCompactActiveConversation() async {
        guard !isStreaming, !isCompacting else {
            showToast(Toast("Wait for the current operation to finish.", kind: .warning, autoDismiss: 3))
            return
        }
        guard let ci = activeIndex else { return }
        let conversationID = conversations[ci].id
        let activeHistory = conversations[ci].messagesAfterContextClear
        if let cutoff = conversations[ci].compactionCutoffMessageID,
           !activeHistory.contains(where: { $0.id == cutoff }) {
            conversations[ci].compactionSummary = nil
            conversations[ci].compactionCutoffMessageID = nil
        }
        guard let plan = ContextCompactor.manualPlan(
            history: activeHistory,
            cutoffID: conversations[ci].compactionCutoffMessageID
        ) else {
            showToast(Toast("Nothing to compact in this conversation.", kind: .warning, autoDismiss: 3))
            return
        }
        isCompacting = true
        defer { isCompacting = false }
        compactionFailedConversations[conversationID] = nil
        let previousCutoff = conversations[ci].compactionCutoffMessageID
        showToast(Toast("Compacting conversation…", autoDismiss: 2))
        await runCompaction(plan, conversationID: conversationID)
        if let idx = conversations.firstIndex(where: { $0.id == conversationID }),
           conversations[idx].compactionCutoffMessageID != previousCutoff {
            showToast(Toast("Conversation compacted.", autoDismiss: 3))
        }
    }

    /// The current global tool template copied into a NEW conversation (spec §14: new conversations
    /// copy the template once at creation; later global changes affect new conversations only).
    private func globalToolTemplate() -> ConversationToolPolicy? {
        guard agentRuns != nil else { return nil }
        return currentToolPolicy(materializedFromGlobalTemplate: true)
    }

    /// Builds the current user selection into a conversation tool policy. Shared by the one-time
    /// global template copy and the Chat options menu's explicit per-conversation edits.
    private func currentToolPolicy(materializedFromGlobalTemplate: Bool, preservingPins: [AgentToolLogicalID] = []) -> ConversationToolPolicy? {
        // The policy is the USER's selection (Tools screen), mapped to logical ids; the runtime's
        // selector and catalog decide which of those are adapted and advertised for a pass.
        var allowed = settings.builtInToolConfig.enabled.compactMap { id in
            try? AgentToolLogicalID(providerID: "builtin", name: id.rawValue)
        }
        allowed.append(contentsOf: agentMCPToolLogicalIDs?() ?? [])
        if settings.sandboxEnabled, let connection = settings.sandboxConnection,
           let tools = try? OpenSandboxTool.descriptors(connection: connection) {
            allowed.append(contentsOf: tools.map(\.id.logicalID))
        }
        let deduped = Array(Set(allowed)).sorted()
        return try? ConversationToolPolicy(
            masterEnabled: settings.toolsEnabled,
            allowedToolIDs: deduped,
            // When alwaysExposeTools is on, pin all allowed tools so they are always
            // exposed to the model across all turns, avoiding keyword-based filtering friction.
            pinnedToolIDs: settings.alwaysExposeTools ? deduped : preservingPins.filter { deduped.contains($0) },
            selectionPolicyVersion: 1,
            materializedFromGlobalTemplate: materializedFromGlobalTemplate
        )
    }

    /// Explicit per-conversation edit from the Chat options menu: the toggles there are the
    /// conversation-local surface, so they must apply to the NEXT send in THIS thread. Global
    /// Settings changes alone never expand an existing policy (spec §14); a menu toggle is the
    /// explicit edit that does.
    public func applyCurrentToolSelectionToActiveConversation() {
        guard let idx = conversations.firstIndex(where: { $0.id == activeID }),
              let policy = currentToolPolicy(materializedFromGlobalTemplate: false, preservingPins: conversations[idx].toolPolicy?.pinnedToolIDs ?? [])
        else { return }
        conversations[idx].toolPolicy = policy
        persist(conversations[idx])
    }

    public func setToolPinned(_ tool: AgentToolLogicalID, pinned: Bool) {
        guard let index = conversations.firstIndex(where: { $0.id == activeID }),
              let policy = conversations[index].toolPolicy, policy.allowedToolIDs.contains(tool) else { return }
        var pins = Set(policy.pinnedToolIDs)
        if pinned {
            guard pins.contains(tool) || pins.count < 8 else {
                showToast(Toast("You can pin up to eight tools.", kind: .warning))
                return
            }
            pins.insert(tool)
        } else { pins.remove(tool) }
        guard let updated = try? ConversationToolPolicy(
            masterEnabled: policy.masterEnabled, allowedToolIDs: policy.allowedToolIDs, pinnedToolIDs: pins,
            selectionPolicyVersion: policy.selectionPolicyVersion, materializedFromGlobalTemplate: false
        ) else { return }
        conversations[index].toolPolicy = updated
        persist(conversations[index])
    }

    /// One-time materialization for a legacy conversation on its first agent-runtime edit/run
    /// (spec §14). When alwaysExposeTools is enabled, also refreshes existing policies to keep them in sync.
    private func materializeToolPolicyIfNeeded(at index: Int) {
        guard agentRuns != nil else { return }
        if conversations[index].toolPolicy == nil, let template = globalToolTemplate() {
            conversations[index].toolPolicy = template
            persist(conversations[index])
        } else if settings.alwaysExposeTools, let policy = currentToolPolicy(materializedFromGlobalTemplate: false) {
            conversations[index].toolPolicy = policy
            persist(conversations[index])
        }
    }

    /// Set by the app shell: activate the given (modelID, variantID) if installed. Called when the user
    /// opens a conversation whose remembered model differs from the resident one — a thread keeps ITS
    /// model across relaunches instead of silently falling back to the Settings default.
    public var restoreModel: (@MainActor (_ modelID: String, _ variantID: String) -> Void)?
    /// Set by the app shell: logical ids of MCP tools explicitly discovered through the server
    /// setup/refresh flow. They join the built-in selection in every newly materialized policy.
    public var agentMCPToolLogicalIDs: (@MainActor () -> [AgentToolLogicalID])?
    /// Set by the app shell: schema tokens the currently enabled tools cost, measured on the real tool
    /// descriptors with the runtime's own estimator, so compaction budgets what the run will really send.
    public var agentToolSchemaTokens: (@MainActor () -> Int)?
    /// Canonicalizes an exact or legacy persisted variant id using the same installed-model resolver that
    /// will perform restoration. Without this, one legacy Explore id appears to match every quant sibling.
    public var resolvePersistedVariantID: (@MainActor (_ modelID: String, _ variantID: String) -> String?)?
    /// Selecting another thread (including one that already matches the current model) invalidates any
    /// older asynchronous restore. AppContainer wires this to its latest-selection-wins restore task.
    public var cancelModelRestore: (@MainActor () -> Void)?

    public func select(_ id: UUID) {
        guard !conversationEraseInProgress else { return }
        guard conversations.contains(where: { $0.id == id }) else { return }
        if activeID != id {
            cancelMediaExtraction()
        }
        // A list-row tap is immediately followed by ChatDetailView.onAppear on compact navigation. The
        // activeID observer cancels only when the row truly changes; the shell-level restore request then
        // makes the pair share one engine load.
        activeID = id
        restoreConversationModelIfNeeded()
    }

    /// Ask the shell to bring back the active conversation's own model and variant when they differ from
    /// the resident selection. Never mid-stream; empty model ids (a modelless placeholder thread) are left
    /// alone, and an empty legacy variant id means "any installed variant of this model".
    public func restoreConversationModelIfNeeded() {
        guard streaming == nil, let convo = activeConversation, !convo.modelID.isEmpty else { return }
        if convo.modelID.hasPrefix("shortcuts:") {
            let shortcutName = String(convo.modelID.dropFirst("shortcuts:".count))
            if let service = settings.shortcutsServices.first(where: { $0.shortcutName == shortcutName }) {
                if settings.openAIOnlineEnabled {
                    settings.openAIOnlineEnabled = false
                }
                if settings.shortcutsActiveService?.id != service.id {
                    settings.setShortcutsServiceEnabled(id: service.id, enabled: true)
                }
            }
            return
        }
        // An online thread remembers the service model id; reopen it by arming the same selection.
        // No local weights are involved, so there is nothing to load or restore.
        if let parts = OnlineModelIdentity.serviceParts(fromConversationModelID: convo.modelID) {
            if settings.shortcutsModelActive {
                settings.disableAllShortcutsServices()
            }
            // Re-arm the exact service the thread used. If the service was deleted, recreate a minimal
            // entry so the thread's model identity stays truthful and sends fail closed on the missing key.
            if var existing = settings.onlineServices.first(where: { $0.id == parts.serviceID }) {
                if !existing.isEnabled || existing.modelID != parts.model {
                    existing.modelID = parts.model
                    existing.isEnabled = true
                    settings.upsertOnlineService(existing)
                }
            } else {
                settings.upsertOnlineService(OnlineService(
                    id: parts.serviceID,
                    name: parts.serviceID,
                    baseURL: settings.openAIBaseURL,
                    modelID: parts.model,
                    isEnabled: true
                ))
            }
            return
        }
        if settings.shortcutsModelActive {
            settings.disableAllShortcutsServices()
        }
        if settings.openAIOnlineEnabled {
            settings.openAIOnlineEnabled = false
        }
        let modelDiffers = convo.modelID != activeModel?.model.id
        let variantDiffers: Bool
        if !convo.variantID.isEmpty,
           let canonicalID = resolvePersistedVariantID?(convo.modelID, convo.variantID) {
            variantDiffers = activeModel?.variant.id != canonicalID
        } else {
            variantDiffers = !convo.variantID.isEmpty
                && !(activeModel?.variant.matchesPersistedID(convo.variantID) ?? false)
        }
        guard modelDiffers || variantDiffers else { return }
        restoreModel?(convo.modelID, convo.variantID)
    }

    /// Stop generation, invalidate queued saves, and wait for every save that already reached the store.
    /// Call this before deleting conversation files; while it is active, `persist` rejects new snapshots.
    public func quiesceForConversationErase() async {
        conversationEraseReservations += 1
        if conversationEraseReservations == 1 {
            conversationEraseInProgress = true
            persistenceEpoch &+= 1
            cancelModelRestore?()
        }

        let launches = Array(workflowLaunchTasks.values)
        for task in launches { task.cancel() }
        for task in launches { await task.value }
        workflowLaunchTasks.removeAll()
        let generation = genTask
        if streaming != nil { stop() }
        generation?.cancel()
        await generation?.value

        // `commitStream` may have queued its final snapshot while the generation task was unwinding. The
        // erase epoch makes that persist a no-op, but waiting for the current tail also drains any save
        // that had already crossed the epoch check and entered ConversationStore.
        let tail = persistenceTail
        await tail?.value
        persistenceTail = nil
    }

    /// Finish the coordinated erase. A failed disk erase keeps the visible conversation mirror so the UI
    /// does not claim those chats vanished; a successful one returns every conversation-scoped value to a
    /// fresh state. Full-app erase additionally clears registry/token-derived caches and session toggles.
    public func finishConversationErase(succeeded: Bool, resetSessionState: Bool) {
        genTask?.cancel()
        genTask = nil
        resetStreamingBuffer()
        streaming = nil
        streamingMessageID = nil
        if succeeded {
            conversations = []
            activeID = nil
            locallyRemovedConversationIDs.removeAll()
        }
        if succeeded || resetSessionState {
            draft = ""
            pendingImages.removeAll()
            pendingFiles.removeAll()
            pendingSaveFailures.removeAll()
            persistFailureBannerID = nil
            cachedRegistry = nil
            cachedRegistrySignature = nil
            bannerDismissTask?.cancel()
            bannerDismissTask = nil
            banner = nil
            bannerAction = nil
        }
        if resetSessionState {
            thinkingEnabled = settings.thinkingDefault
        }
        persistenceTail = nil
        conversationEraseReservations = max(0, conversationEraseReservations - 1)
        conversationEraseInProgress = conversationEraseReservations > 0
    }

    /// Compatibility entry point for tests/embedders that have already erased the store. Production
    /// deletion paths first await `quiesceForConversationErase()` and then call the explicit finisher.
    public func reloadAfterWipe() {
        conversationEraseReservations = max(1, conversationEraseReservations)
        finishConversationErase(succeeded: true, resetSessionState: true)
    }

    public func rename(_ id: UUID, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[i].title = trimmed
        persist(conversations[i])
    }

    /// The project tags assigned to one conversation (spec §20: pure tag grouping, many-to-many).
    public func projectTags(for id: UUID) -> [String] {
        conversations.first(where: { $0.id == id })?.projectTagList ?? []
    }

    /// Replace a conversation's full tag set (normalized: trimmed, deduplicated, sorted).
    public func setProjectTags(_ tags: [String], for id: UUID) {
        guard let i = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[i].projectTags = Self.normalizedProjectTags(tags.map(canonicalProjectTag))
        persist(conversations[i])
    }

    /// Toggle one tag on/off for a conversation.
    public func toggleProjectTag(_ tag: String, on id: UUID) {
        let canonical = canonicalProjectTag(tag)
        guard !canonical.isEmpty, let i = conversations.firstIndex(where: { $0.id == id }) else { return }
        var tags = conversations[i].projectTagList
        if let index = tags.firstIndex(where: { $0.caseInsensitiveCompare(canonical) == .orderedSame }) {
            tags.remove(at: index)
        } else {
            tags.append(canonical)
        }
        conversations[i].projectTags = Self.normalizedProjectTags(tags)
        persist(conversations[i])
    }

    /// Every project tag in use, sorted — the tag picker and the list filter share this source.
    public var allProjectTags: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for convo in conversations {
            for tag in convo.projectTagList where seen.insert(tag.lowercased()).inserted {
                result.append(tag)
            }
        }
        return result.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// How many conversations carry a tag (case-insensitive) — shown in the tag picker.
    public func projectTagCount(_ tag: String) -> Int {
        conversations.reduce(into: 0) { count, convo in
            if convo.projectTagList.contains(where: {
                $0.caseInsensitiveCompare(tag) == .orderedSame
            }) {
                count += 1
            }
        }
    }

    /// Rename a project tag across every conversation (case-insensitive match). The new spelling
    /// becomes canonical; if it already exists elsewhere its spelling is reused.
    public func renameProjectTag(_ oldTag: String, to newTag: String) {
        let trimmed = newTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let canonical = allProjectTags.first(where: {
            $0.caseInsensitiveCompare(trimmed) == .orderedSame
        }) ?? trimmed
        for i in conversations.indices {
            let tags = conversations[i].projectTagList
            var changed = false
            let renamed = tags.map { tag -> String in
                if tag.caseInsensitiveCompare(oldTag) == .orderedSame {
                    changed = true
                    return canonical
                }
                return tag
            }
            if changed {
                conversations[i].projectTags = Self.normalizedProjectTags(renamed)
                persist(conversations[i])
            }
        }
    }

    /// Delete a project tag from every conversation (case-insensitive match).
    public func deleteProjectTag(_ tag: String) {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        for i in conversations.indices {
            let tags = conversations[i].projectTagList
            let remaining = tags.filter {
                $0.caseInsensitiveCompare(trimmed) != .orderedSame
            }
            if remaining.count != tags.count {
                conversations[i].projectTags = Self.normalizedProjectTags(remaining)
                persist(conversations[i])
            }
        }
    }

    /// Reuses the spelling of an existing tag (case-insensitive), so "work" and "Work" never appear
    /// as two picker entries — the first-seen spelling wins everywhere.
    private func canonicalProjectTag(_ tag: String) -> String {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        return allProjectTags.first(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame })
            ?? trimmed
    }

    private static func normalizedProjectTags(_ tags: [String]) -> [String] {
        var seen = Set<String>()
        let trimmed = tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return trimmed.filter { seen.insert($0.lowercased()).inserted }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    public func togglePin(_ id: UUID) {
        guard let i = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[i].pinned.toggle()
        let convo = conversations[i]
        conversations.sort(by: Self.recency)
        persist(convo)
    }

    /// Soft-delete with an Undo affordance (DESIGN §4 — irreversible loss gets undo, not just confirm).
    /// Rolls the mirror back if the on-disk tombstone write fails (so mirror and disk never diverge), and
    /// schedules a hard-delete once the Undo window lapses so a "deleted" chat doesn't linger on disk.
    public func delete(_ id: UUID) {
        guard let removed = conversations.first(where: { $0.id == id }) else { return }
        let previousActive = activeID
        locallyRemovedConversationIDs.insert(id)
        conversations.removeAll { $0.id == id }
        lastShortcutsConfigFingerprint.removeValue(forKey: id)
        if activeID == id {
            activeID = conversations.first?.id
            restoreConversationModelIfNeeded()
        }
        // Optimistic: offer Undo instantly. The disk write + failure-rollback happen behind it.
        showToast(Toast("Conversation deleted", actionTitle: "Undo", autoDismiss: Self.undoWindow),
                  action: { [weak self] in self?.restore(removed) })
        let epoch = persistenceEpoch
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.store.softDelete(id)
                guard self.persistenceEpoch == epoch, !self.conversationEraseInProgress else { return }
                self.scheduleTombstoneSweep(id)
            } catch {
                guard self.persistenceEpoch == epoch, !self.conversationEraseInProgress else { return }
                // Roll the mirror back — disk still has it live, so the list must too (guarded so a race
                // with a just-tapped Undo can't double-insert it).
                if !self.conversations.contains(where: { $0.id == id }) {
                    self.locallyRemovedConversationIDs.remove(id)
                    self.conversations.append(removed)
                    self.conversations.sort(by: Self.recency)
                    self.activeID = previousActive
                    self.restoreConversationModelIfNeeded()
                }
                self.showToast(Toast("Couldn't delete the conversation.", kind: .error, autoDismiss: 4))
            }
        }
    }

    private func restore(_ convo: Conversation) {
        let epoch = persistenceEpoch
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.store.restore(convo.id)   // only re-add on success, else mirror/disk diverge
                guard self.persistenceEpoch == epoch, !self.conversationEraseInProgress else { return }
                self.locallyRemovedConversationIDs.remove(convo.id)
                self.conversations.append(convo)
                self.conversations.sort(by: Self.recency)
                self.activeID = convo.id
                self.restoreConversationModelIfNeeded()
            } catch {
                guard self.persistenceEpoch == epoch, !self.conversationEraseInProgress else { return }
                self.showToast(Toast("Couldn't restore the conversation.", kind: .error, autoDismiss: 4))
            }
        }
    }

    /// Purge a soft-deleted conversation's file once its in-session Undo window has passed — unless it was
    /// undone (restored back into the mirror). Keeps the tombstone honest without stranding data on disk.
    private func scheduleTombstoneSweep(_ id: UUID) {
        let epoch = persistenceEpoch
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((Self.undoWindow + 0.5) * 1_000_000_000))
            guard let self, self.persistenceEpoch == epoch, !self.conversationEraseInProgress,
                  !self.conversations.contains(where: { $0.id == id }) else { return }
            try? await self.store.hardDelete(id)
        }
    }

    // MARK: - Sending

    /// Sends a prompt directly without manually updating the composer draft.
    /// Temporarily allows action admission so background notifications can dispatch turns.
    public func send(_ text: String) {
        let previousAdmission = acceptingNewActions
        acceptingNewActions = true
        defer { acceptingNewActions = previousAdmission }
        draft = text
        send()
    }

    /// Sends a voice transcript without touching the composer draft or staged attachments,
    /// and strictly respects `acceptingNewActions` / erase guards.
    @discardableResult
    public func sendVoiceMessage(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard acceptingNewActions,
              agentRuntimeUnavailableReason == nil,
              !trimmed.isEmpty,
              hasModel,
              streaming == nil,
              !isCompacting
        else { return false }

        let savedDraft = draft
        let savedImages = pendingImages
        let savedFiles = pendingFiles
        let savedFileData = pendingFileData
        let savedDerivedImages = pendingDerivedImages
        defer {
            draft = savedDraft
            pendingImages = savedImages
            pendingFiles = savedFiles
            pendingFileData = savedFileData
            pendingDerivedImages = savedDerivedImages
        }

        pendingImages = []
        pendingFiles = []
        pendingFileData = [:]
        pendingDerivedImages = [:]
        draft = trimmed
        send()
        return streaming != nil
    }

    /// Send the composer draft (text and/or staged images): append the user turn + an empty assistant
    /// turn, then stream a reply. An image-only turn (no text) is allowed for vision models.
    public func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let stagedImages = pendingImages
        let images = stagedImages.map(\.data)
        let stagedFiles = pendingFiles
        let stagedFileData = pendingFileData
        let stagedDerivedImages = pendingDerivedImages
        if isCompacting {
            showToast(Toast("Wait for conversation compaction to finish.", kind: .warning, autoDismiss: 3))
            return
        }
        guard acceptingNewActions,
              agentRuntimeUnavailableReason == nil,
              !text.isEmpty || !images.isEmpty || !stagedFiles.isEmpty,
              hasModel,
              streaming == nil,
              !isCompacting,
              !isProcessingAttachments
        else { return }
        // Deterministic workflow trigger (spec §22): a standalone `/workflow` marker may appear
        // before, inside, or after the goal. URL path components and longer slash commands do not
        // match, so ordinary prose is never silently re-routed to the workflow runtime.
        if let goal = Self.workflowGoal(in: text) {
            guard !goal.isEmpty else {
                showToast(Toast("Add a goal with /workflow, e.g. /workflow research the topic",
                                kind: .warning, autoDismiss: 5))
                return
            }
            // The workflow command is a real send: clear the composer exactly like a chat turn.
            draft = ""
            clearPendingImages()
            clearPendingFiles()
            startWorkflow(goal: goal)
            return
        }

        // Image capability belongs to the exact variant, not merely to the engine family: a text-only GGUF
        // (for example Bonsai 8B) runs on llama.cpp but has no vision projector. Reject before clearing the
        // composer or creating provisional messages, otherwise that path silently sends an all-text prompt
        // and loses the user's staged image. Draft + images remain intact for a retry after switching.
        if !images.isEmpty,
           !isShortcutsActive,
           !usesCloudVisionToolForAttachments,
           isOnlineActive ? !onlineSupportsVision : (activeModel?.variant.engine != .llamaCpp || activeModel?.variant.supportsVisionInput != true) {
            showToast(Toast("This model can't read images — switch to an image-capable model and try again.",
                            kind: .warning, autoDismiss: 5))
            return
        }

        draft = ""
        clearPendingImages()
        detachPendingFilesForSend()
        onGenerationStarted?()
        guard let convo = activeConversation ?? newConversation(),
              let idx = conversations.firstIndex(where: { $0.id == convo.id }) else { return }

        // Reference the attached images by id; the bytes are written to disk (never inlined in the record).
        // Reuse the staged image ids for the durable refs. Besides making the relationship explicit, this
        // lets a failed disk write restore the exact composer payload without manufacturing a second set
        // of identities.
        let refs = stagedImages.map { ImageRef(id: $0.id) }
        let rollback = AttachmentSendRollback(
            conversationID: conversations[idx].id,
            userID: UUID(),
            text: text,
            stagedImages: stagedImages,
            originalTitle: conversations[idx].title,
            originalModelID: conversations[idx].modelID,
            originalVariantID: conversations[idx].variantID,
            originalUpdatedAt: conversations[idx].updatedAt
        )
        let user = Message(id: rollback.userID, role: .user, answer: text,
                           attachments: refs.isEmpty ? nil : refs,
                           fileAttachments: stagedFiles.isEmpty ? nil : stagedFiles)
        conversations[idx].messages.append(user)
        // Auto-title from the first user line (model-summarized titling is TODO(v1.0)).
        if conversations[idx].messages.filter({ $0.role == .user }).count == 1 {
            let titleSource = text.isEmpty ? (stagedFiles.first?.fileName ?? text) : text
            conversations[idx].title = Self.autoTitle(from: titleSource)
        }
        // Stamp the model that's actually answering on EVERY send — the record tracks the thread's
        // CURRENT model, so reopening the app restores what you were really using, not the first pick.
        if let generation = currentGenerationModel() {
            conversations[idx].modelID = generation.modelID
            conversations[idx].variantID = generation.variantID
        }
        let assistant = Message(role: .assistant, answer: "", parentID: user.id)
        conversations[idx].messages.append(assistant)
        conversations[idx].updatedAt = Date()

        let derivedAttachments = stagedFiles.flatMap { stagedDerivedImages[$0.id] ?? [] }
        let attachments = zip(refs, images).map { (id: $0.0.id, data: $0.1) } + derivedAttachments
        let writeFileAttachments: [(fileName: String, payload: StagedFilePayload)] = stagedFiles.compactMap { file in
            guard let fileName = file.storedFileName, let payload = stagedFileData[file.id] else {
                return nil
            }
            return (fileName: fileName, payload: payload)
        }
        let finalRollback = rollback.accepting(
            assistantID: assistant.id,
            conversation: conversations[idx]
        )
        if isShortcutsActive {
            startShortcutsGeneration(
                assistantID: assistant.id,
                in: conversations[idx].id,
                currentPrompt: user.modelInputText,
                writeAttachments: attachments,
                attachmentRollback: finalRollback
            )
            return
        }
        if let agentRuns {
            // Legacy conversations materialize the global tool template exactly once on their first
            // agent-runtime run (spec §14).
            materializeToolPolicyIfNeeded(at: idx)
            startAgentRun(
                conversationID: conversations[idx].id,
                user: user,
                assistant: assistant,
                text: text,
                attachments: attachments,
                fileAttachments: writeFileAttachments,
                attachmentRollback: finalRollback,
                agentRuns: agentRuns
            )
        } else {
            startGeneration(assistantID: assistant.id, in: conversations[idx].id,
                            writeAttachments: attachments,
                            writeFileAttachments: writeFileAttachments,
                            attachmentRollback: finalRollback)
        }
    }

    /// Extracts a position-independent workflow marker without treating URL paths or longer command
    /// names as commands. Internal visibility keeps the command grammar directly unit-testable.
    static func workflowGoal(in text: String) -> String? {
        let fullRange = NSRange(text.startIndex ..< text.endIndex, in: text)
        let matches = workflowCommandExpression.matches(in: text, range: fullRange)
        guard !matches.isEmpty else { return nil }

        let result = NSMutableString(string: text)
        for match in matches.reversed() {
            var removal = match.range
            if removal.location > 0 {
                let previous = result.substring(with: NSRange(location: removal.location - 1, length: 1))
                if previous.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
                    removal.location -= 1
                    removal.length += 1
                }
            } else if NSMaxRange(removal) < result.length {
                let next = result.substring(with: NSRange(location: NSMaxRange(removal), length: 1))
                if next.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
                    removal.length += 1
                }
            }
            result.deleteCharacters(in: removal)
        }
        return String(result).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let workflowCommandExpression = try! NSRegularExpression(
        pattern: #"(?i)(?<![\p{L}\p{N}_/])/workflow(?![\p{L}\p{N}_/-])"#
    )

    private static func persistFilePayloads(
        _ fileAttachments: [(fileName: String, payload: StagedFilePayload)],
        in store: ConversationStore
    ) async throws {
        for file in fileAttachments {
            switch file.payload {
            case let .data(data):
                try await store.writeAttachmentFile(data, fileName: file.fileName)
            case let .fileURL(url):
                try await store.writeAttachmentFile(from: url, fileName: file.fileName)
            }
        }
    }

    /// Routes one turn through the durable agent runtime (spec §9.1 send order): attachment bytes
    /// reach disk first, then the run is submitted; the committed answer is projected back into the
    /// conversation record only after the journal terminal event arrives.
    private func startAgentRun(
        conversationID: UUID,
        user: Message,
        assistant: Message,
        text: String,
        attachments: [(id: UUID, data: Data)],
        fileAttachments: [(fileName: String, payload: StagedFilePayload)] = [],
        attachmentRollback: AttachmentSendRollback?,
        agentRuns: AgentRunStore
    ) {
        if let previousRunID = agentRuns.presentation(for: conversationID)?.runID {
            StopReasonBoard.shared.clear(for: previousRunID.description)
        }
        let store = self.store
        let imageRefs = user.attachments ?? []
        // A due auto-compaction needs an LLM call first, and the run snapshot freezes the conversation's
        // summary + cutoff — so in that case the capture moves after the summary. With no compaction due
        // (always the case when the feature is off) the capture stays synchronous exactly as before.
        let compaction = compactionPlanIfNeeded(
            conversationID: conversationID,
            excluding: [user.id, assistant.id],
            currentText: text
        )
        let prepareRun: @MainActor () -> PreparedAgentRunStart? = { [weak self] in
            do {
                return try agentRuns.prepareStart(
                    conversationID: conversationID,
                    userMessageID: user.id,
                    assistantMessageID: assistant.id,
                    text: text,
                    imageRefs: imageRefs
                )
            } catch {
                self?.agentLastSendError = "\(error)"
                self?.finalizeAgentRun(
                    conversationID: conversationID,
                    assistantMessageID: assistant.id,
                    failed: true,
                    errorMessage: error.localizedDescription
                )
                return nil
            }
        }
        let early: PreparedAgentRunStart?
        if compaction == nil {
            guard let captured = prepareRun() else { return }
            early = captured
        } else {
            early = nil
        }
        streamingMessageID = assistant.id
        streaming = StreamingState(messageID: assistant.id)
        speech?.resetForNewTurn(messageID: assistant.id, preferSystemVoice: !isOnlineActive)
        genTask = Task { @MainActor [weak self] in
            do {
                do {
                    for attachment in attachments {
                        try await store.writeAttachment(attachment.data, id: attachment.id)
                    }
                    try await Self.persistFilePayloads(fileAttachments, in: store)
                    fileAttachments.forEach { $0.payload.deleteTempFileIfNeeded() }
                } catch {
                    await store.removeAttachments(attachments.map { ImageRef(id: $0.id) })
                    await store.removeAttachmentFiles(fileAttachments.map(\.fileName))
                    if let attachmentRollback {
                        self?.recoverFailedAttachmentSend(attachmentRollback, error: error)
                    }
                    return
                }
                // Online runs need no local weights: the provider is remote and the run ceiling already
                // carries the exact modelProvider destination. Local runs load lazily as before.
                let online = self?.isOnlineActive ?? false
                let ready: Bool
                if online {
                    ready = true
                } else {
                    ready = await self?.ensureModelReady?() ?? true
                }
                guard ready, online || self?.activeModel != nil else {
                    self?.agentLastSendError = "model readiness failed before agent send"
                    self?.finalizeAgentRun(
                        conversationID: conversationID,
                        assistantMessageID: assistant.id,
                        failed: true,
                        errorMessage: "The model could not be loaded."
                    )
                    return
                }
                if let compaction {
                    await self?.runCompaction(compaction, conversationID: conversationID)
                    try Task.checkCancellation()
                }
                let prepared: PreparedAgentRunStart
                if let early {
                    prepared = early
                } else {
                    guard let captured = prepareRun() else { return }
                    prepared = captured
                }
                _ = try await agentRuns.start(prepared)
            } catch is CancellationError {
                self?.agentLastSendError = "agent send cancelled before start"
                self?.finalizeAgentRun(
                    conversationID: conversationID,
                    assistantMessageID: assistant.id,
                    failed: true,
                    errorMessage: "The run was cancelled before it started."
                )
            } catch {
                self?.agentLastSendError = "\(error)"
                self?.finalizeAgentRun(
                    conversationID: conversationID,
                    assistantMessageID: assistant.id,
                    failed: true,
                    errorMessage: error.localizedDescription
                )
            }
        }
    }

    /// Conversations whose last compaction attempt failed this session, keyed by the compaction
    /// target in effect at failure time; skipped (so a broken summarizer does not add a failing model
    /// call to every send) only while that target is unchanged. Changing the target or (re)loading a
    /// local model under followCurrent lets the next near-limit send retry.
    private var compactionFailedConversations: [UUID: CompactionModelTarget] = [:]

    /// Compaction failure that is NOT a user cancellation (service error, unusable response, bad
    /// config, or no local model for resident compaction). Distinct from CancellationError so a dead
    /// online/shortcut target or a model-less resident run drives the resident fallback and one-shot
    /// failure memoization instead of being silently swallowed as "cancelled".
    private enum CompactionError: Error {
        case serviceUnavailable
        case noLocalModel
        case targetUnavailable
    }

    /// Negotiated online wire dialect per normalized service base URL — mirrors the app's
    /// ResponsesAPIModelProvider DialectCache so a gateway that only implements /chat/completions
    /// is not probed on every near-limit send.
    private let compactionDialects = OnlineDialectCache()

    /// The compaction this send needs, if any: feature on, prompt past the trigger.
    private func compactionPlanIfNeeded(
        conversationID: UUID,
        excluding turnIDs: Set<UUID>,
        currentText: String
    ) -> ContextCompactor.Plan? {
        guard settings.autoCompactionEnabled,
              let ci = conversations.firstIndex(where: { $0.id == conversationID }) else { return nil }
        // Skip only when the SAME target failed before; changing the target makes retry worthwhile.
        if let failedTarget = compactionFailedConversations[conversationID],
           failedTarget == settings.compactionModelTarget {
            return nil
        }

        let cap = effectiveContextTokenCap

        let activeHistory = conversations[ci].messagesAfterContextClear
        // Edit / regenerate replace message ids. A cutoff that no longer exists means the summary describes
        // history that is gone, so drop it before planning.
        if let cutoff = conversations[ci].compactionCutoffMessageID,
           !activeHistory.contains(where: { $0.id == cutoff }) {
            conversations[ci].compactionSummary = nil
            conversations[ci].compactionCutoffMessageID = nil
            persist(conversations[ci])
        }
        let history = activeHistory.filter { !turnIDs.contains($0.id) }
        // Composed prompt (base + active skill + memory), exactly what the run will carry.
        let fixedTokens = fixedPromptOverhead(
            systemPrompt: composedSystemPrompt(query: currentText),
            currentText: currentText,
            cap: cap
        )
        return ContextCompactor.plan(
            history: history,
            cutoffID: conversations[ci].compactionCutoffMessageID,
            summary: conversations[ci].compactionSummary,
            fixedTokens: fixedTokens,
            contextLength: cap
        )
    }

    /// Everything a prompt carries besides conversation history — system prompt, outgoing text, output
    /// reserve, tool schemas. Shared by the compaction trigger and the context meter so they can't drift.
    private func fixedPromptOverhead(systemPrompt: String, currentText: String, cap: Int) -> Int {
        ContextPolicy.fixedOverheadTokens(
            systemPromptTokens: ContextCompactor.tokens(in: systemPrompt, role: .system),
            currentUserTokens: ContextCompactor.tokens(in: currentText),
            toolSchemaTokens: settings.toolsEnabled ? (agentToolSchemaTokens?() ?? 0) : 0,
            contextLength: cap,
            online: isOnlineActive
        )
    }

    /// Asks the chosen compaction model (shortcuts, online, or resident) to summarize the aged-out messages,
    /// then moves the cutoff. Runs before the run starts, so it never overlaps the run's own use of the engine.
    /// Any failure leaves the conversation untouched: the turn proceeds with normal truncation.
    private func runCompaction(_ plan: ContextCompactor.Plan, conversationID: UUID) async {
        guard let ci = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        let note = "Compacting conversation…"
        streaming?.warmingNote = note
        defer { if streaming?.warmingNote == note { streaming?.warmingNote = nil } }

        var raw = ""
        let target = settings.compactionModelTarget

        do {
            switch target {
            case .shortcut(let id):
                guard let svc = settings.shortcutsServices.first(where: { $0.id == id }),
                      let executor = shortcutExecutor else {
                    throw CompactionError.targetUnavailable
                }
                raw = try await runShortcutCompaction(plan: plan, service: svc, executor: executor, previousSummary: conversations[ci].compactionSummary)
            case .online(let serviceID):
                guard let svc = settings.onlineServices.first(where: { $0.id == serviceID }) else {
                    throw CompactionError.targetUnavailable
                }
                raw = try await runOnlineCompaction(plan: plan, service: svc, previousSummary: conversations[ci].compactionSummary)
            case .followCurrent:
                raw = try await runResidentCompaction(plan: plan, conversationIndex: ci)
            }
        } catch is CancellationError {
            return
        } catch {
            // If custom target failed, try resident fallback as last resort before giving up
            if target != .followCurrent, let fallbackRaw = try? await runResidentCompaction(plan: plan, conversationIndex: ci) {
                raw = fallbackRaw
            } else {
                compactionFailedConversations[conversationID] = target
                let compactionError = error as? CompactionError
                let message: String
                switch compactionError {
                case .targetUnavailable:
                    message = "Selected compaction model is no longer available — please reselect in Settings."
                case .noLocalModel:
                    message = "No local model loaded to compact — pick an online or shortcut compaction model in Settings."
                default:
                    message = "Compaction failed; skipping it for this conversation."
                }
                showToast(Toast(message, kind: .error, autoDismiss: 4))
                return
            }
        }

        guard let summary = ContextCompactor.cleanedSummary(raw),
              let idx = conversations.firstIndex(where: { $0.id == conversationID }),
              conversations[idx].messages.contains(where: { $0.id == plan.newCutoffID })
        else {
            compactionFailedConversations[conversationID] = target
            return
        }
        conversations[idx].compactionSummary = summary
        conversations[idx].compactionCutoffMessageID = plan.newCutoffID
        persist(conversations[idx])
        // A successful run proves the current target works — never let an older failure memo block it.
        compactionFailedConversations[conversationID] = nil
    }

    private func runResidentCompaction(plan: ContextCompactor.Plan, conversationIndex ci: Int) async throws -> String {
        guard let model = activeModel?.model else {
            // No resident model to run the summarizer: a real failure (not a cancellation) so
            // runCompaction memoizes it and surfaces a toast instead of silently skipping.
            throw CompactionError.noLocalModel
        }
        var params = effectiveSampling(for: model)
        // Internal summarizer pass: the turns are synthetic summary prompts, not user conversation
        // turns, so their turnCount would collide with (and clobber) real per-turn KV checkpoints on
        // edit-resend. Skip checkpointing entirely for compaction.
        params.kvCheckpointsEnabled = false
        let contextLength = params.contextTokenCap
        params.thinking = false
        params.temperature = 0.2
        params.maxTokens = ContextCompactor.summaryTokenBudget(contextLength: contextLength)
        let turns = ContextCompactor.summarizerTurns(
            previousSummary: conversations[ci].compactionSummary,
            messages: plan.toSummarize,
            inputTokenBudget: ContextCompactor.inputTokenBudget(contextLength: contextLength)
        )
        var raw = ""
        for try await delta in engine.generate(messages: turns, params: params) {
            try Task.checkCancellation()
            if case .answer(let piece) = delta { raw += piece }
            if case .done = delta { break }
        }
        return raw
    }

    private func runShortcutCompaction(
        plan: ContextCompactor.Plan,
        service: ShortcutsService,
        executor: any ShortcutAutomationExecuting,
        previousSummary: String?
    ) async throws -> String {
        let promptText = ContextCompactor.summarizerTurns(
            previousSummary: previousSummary,
            messages: plan.toSummarize,
            inputTokenBudget: 8192
        ).map { "\($0.role == .user ? "User" : "Assistant"): \($0.content)" }.joined(separator: "\n\n")

        let fullPrompt = "\(ContextCompactor.summarizerSystemPrompt)\n\n\(promptText)"
        let paramsDict = ShortcutsModelPromptBuilder.buildParams(msg: fullPrompt)
        let paramsData = (try? JSONSerialization.data(withJSONObject: paramsDict, options: [])) ?? Data()
        let paramsString = String(data: paramsData, encoding: .utf8) ?? "{}"
        let taskId = UUID().uuidString

        let rawResult = try await executor.executeTask(
            action: "exec",
            shortcut: service.shortcutName,
            params: paramsString,
            taskId: taskId,
            timeoutSeconds: 30
        )
        return ShortcutsModelPromptBuilder.extractResultContent(from: rawResult)
    }

    private func runOnlineCompaction(
        plan: ContextCompactor.Plan,
        service: OnlineService,
        previousSummary: String?
    ) async throws -> String {
        // Shared light client (/responses first, one fallback to /chat/completions on 404/405). Its
        // negotiated dialect is cached per base URL so a one-dialect gateway is not probed on every
        // near-limit send. Missing/invalid config is a service failure here (never guess a model name),
        // so runCompaction falls back to resident and memoizes it; transport errors and cancellation
        // propagate unchanged.
        let apiKey = (try? openAICredentials?.loadAPIKey(serviceID: service.id)) ?? ""
        let turns = ContextCompactor.summarizerTurns(
            previousSummary: previousSummary,
            messages: plan.toSummarize,
            inputTokenBudget: 8192
        )
        do {
            return try await OnlineCompletionClient(dialects: compactionDialects).complete(
                service: service,
                apiKey: apiKey,
                messages: turns.map { .init(role: $0.role.rawValue, content: $0.content) }
            )
        } catch is OnlineCompletionError {
            throw CompactionError.serviceUnavailable
        }
    }

    /// Starts a message-anchored workflow. The app-assembled launcher creates the reserved parent
    /// run, persists the initial running record, and drives the orchestrator; the store's change
    /// callback keeps the message row live until completion. The workflow inherits the exact
    /// per-conversation tool selection; it can complete without web tools when the goal does not
    /// need them and can never widen the user's selection.
    private var workflowLaunchTasks: [UUID: Task<Void, Never>] = [:]

    private func startWorkflow(goal: String) {
        guard workflowLaunch != nil,
              let convo = activeConversation ?? newConversation(),
              let idx = conversations.firstIndex(where: { $0.id == convo.id })
        else { return }
        // Legacy conversations materialize their tool policy once before the launcher's preflight,
        // so the workflow inherits exactly what this conversation allows (spec §14/§33).
        materializeToolPolicyIfNeeded(at: idx)
        let workflowID = UUID()
        let user = Message(role: .user, answer: goal)
        if conversations[idx].title == "New Chat" {
            conversations[idx].title = ConversationText.title(goal)
        }
        conversations[idx].messages.append(user)
        if let generation = currentGenerationModel() {
            conversations[idx].modelID = generation.modelID
            conversations[idx].variantID = generation.variantID
        }
        conversations[idx].updatedAt = Date()
        persist(conversations[idx])
        workflowLaunchTasks[workflowID] = Task { @MainActor in
            defer { workflowLaunchTasks[workflowID] = nil }
            await performWorkflowLaunch(
                goal: goal,
                conversationID: convo.id,
                userMessageID: user.id,
                workflowID: workflowID
            )
        }
    }

    private func performWorkflowLaunch(
        goal: String,
        conversationID: UUID,
        userMessageID: UUID,
        workflowID: UUID
    ) async {
        guard let workflowLaunch else { return }
        do {
            try await workflowLaunch(goal, conversationID, userMessageID, workflowID)
        } catch {
            showToast(Toast(
                "Workflow couldn't start: \(error.localizedDescription)",
                kind: .error,
                autoDismiss: 5
            ))
        }
    }

    /// Attaches the workflow's running record to its initiating message (called by the app launcher).
    public func attachWorkflowRecord(_ record: WorkflowMessageRecord, to messageID: UUID) {
        guard let ci = conversations.firstIndex(where: {
            $0.messages.contains { $0.id == messageID }
        }),
        let mi = conversations[ci].messages.firstIndex(where: { $0.id == messageID })
        else { return }
        guard conversations[ci].messages[mi].workflowRecord != record else { return }
        conversations[ci].messages[mi].workflowRecord = record
        persist(conversations[ci])
    }

    /// The initiating user message of one workflow (spec §23 recovery / §33 gap 3): the launcher
    /// rebuilds the child tool-policy template and the journal tree from this anchor on relaunch.
    public func workflowInitiatingMessageID(
        conversationID: UUID,
        workflowID: UUID
    ) -> UUID? {
        guard let ci = conversations.firstIndex(where: { $0.id == conversationID }) else { return nil }
        return conversations[ci].messages.first {
            $0.workflowRecord?.workflowID == workflowID
        }?.id
    }

    /// Live-updates the message-anchored record from the durable workflow summary.
    private func refreshWorkflowRecord(workflowID: UUID) {
        guard let record = workflowStore?.messageRecord(workflowID: workflowID) else { return }
        for ci in conversations.indices {
            guard let mi = conversations[ci].messages.firstIndex(where: {
                $0.workflowRecord?.workflowID == workflowID
            }) else { continue }
            var changed = conversations[ci].messages[mi].workflowRecord != record
            if changed { conversations[ci].messages[mi].workflowRecord = record }
            // Project the workflow's final result into the chat exactly once (spec §20: the record
            // is the live row; the committed answer lands as a normal assistant message).
            if record.status == .completed,
               let answer = record.finalAnswer,
               !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !conversations[ci].messages.contains(where: { $0.workflowResultID == workflowID })
            {
                let assistant = Message(
                    role: .assistant,
                    createdAt: record.endTime ?? Date(),
                    answer: answer,
                    workflowResultID: workflowID
                )
                let index = conversations[ci].messages.firstIndex { $0.createdAt > assistant.createdAt }
                    ?? conversations[ci].messages.endIndex
                conversations[ci].messages.insert(assistant, at: index)
                conversations[ci].updatedAt = max(conversations[ci].updatedAt, assistant.createdAt)
                changed = true
            }
            if changed { persist(conversations[ci]) }
            return
        }
    }

    /// The runtime accepted the run; keep the UI busy state alive until the terminal event lands.
    private func agentRunDidStart(conversationID: UUID, assistantMessageID: UUID) {
        guard streamingMessageID == assistantMessageID else { return }
        if streaming?.phase != .stopping {
            streaming?.phase = .warming
        }
        onAgentRunStarted?(conversationID)
    }

    /// Project the committed journal answer into the conversation record (spec §9.1: journal first,
    /// JSON projection second).
    private func commitAgentAnswer(
        conversationID: UUID,
        assistantMessageID: UUID,
        text: String,
        reasoning: String?,
        steps: [AgentRunStep]
    ) {
        flushStreamingBuffer()
        guard let ci = conversations.firstIndex(where: { $0.id == conversationID }),
              let mi = conversations[ci].messages.firstIndex(where: { $0.id == assistantMessageID })
        else { return }
        pauseReasoningClock()
        var message = conversations[ci].messages[mi]
        message.answer = text
        let rawReasoning: String?
        if streamingMessageID == assistantMessageID,
           let streamedReasoning = streaming?.reasoning,
           streamedReasoning.count > (reasoning?.count ?? 0) {
            rawReasoning = streamedReasoning
        } else {
            rawReasoning = reasoning
        }
        let trimmedReasoning = rawReasoning?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedAnswer = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedReasoning.isEmpty || trimmedReasoning == trimmedAnswer {
            message.reasoning = nil
            message.thinkingSeconds = nil
        } else {
            message.reasoning = rawReasoning
            if let duration = streaming?.thinkingDuration, duration > 0 {
                message.thinkingSeconds = duration
            }
        }
        let toolRuns = steps.compactMap { step -> ToolRun? in
            guard step.kind == .toolCall else { return nil }
            let result = step.resultText ?? step.statusText
            let arguments = (step.rawArguments?.isEmpty == false) ? step.rawArguments! : step.detail
            return ToolRun(
                name: step.title,
                arguments: arguments,
                result: result,
                rawCallText: step.rawCallText,
                rawResponseText: step.rawResponseText
            )
        }
        if !toolRuns.isEmpty {
            message.toolRuns = toolRuns
            message.answer = Self.appendingMissingToolGeneratedImages(to: message.answer, from: toolRuns)
        }
        message.answer = Self.persistingInlineBase64Images(in: message.answer)
        if let generation = currentGenerationModel() { message.generatedBy = generation }
        let presentation = agentRuns?.presentation(for: conversationID)
        let realStopReason = presentation.flatMap { StopReasonBoard.shared.take(for: $0.runID.description) } ?? .eos
        if let usage = presentation?.usage {
            let outputTokens = usage.quantities[.outputTokens]
            let activeMilliseconds = usage.quantities[.activeMilliseconds]
            let seconds = max(1, Double(activeMilliseconds) / 1_000)
            message.stats = Stats(
                promptTokens: Int(usage.quantities[.inputTokens]),
                genTokens: Int(outputTokens),
                promptTPS: 0,
                tokensPerSecond: Double(outputTokens) / seconds,
                peakMemoryBytes: Int64(usage.quantities[.peakMemoryBytes]),
                stopReason: realStopReason
            )
        }
        conversations[ci].messages[mi] = message
        conversations[ci].updatedAt = Date()
        persist(conversations[ci])
        if activeID == conversationID, streaming?.phase != .stopping, !trimmedAnswer.isEmpty {
            speech?.finish(fullText: text, messageID: assistantMessageID)
        }
        onGenerationFinished?(text)
        if streamingMessageID == assistantMessageID {
            resetStreamingBuffer()
            streaming = nil
            streamingMessageID = nil
            genTask = nil
        }
        onAgentRunTerminal?(
            conversationID,
            agentRuns?.presentation(for: conversationID)?.terminalReason ?? .completed
        )
    }

    static func appendingMissingToolGeneratedImages(to answer: String, from toolRuns: [ToolRun]) -> String {
        guard !answer.contains("data:image/") else { return answer }
        var seen = Message.extractedMarkdownImages(from: answer)
        var additions: [String] = []
        for run in toolRuns {
            let sources = [run.rawResponseText, run.result].compactMap { $0 }
            for source in sources {
                for image in Message.extractedMarkdownImages(from: source) where !seen.contains(image) {
                    seen.append(image)
                    switch image {
                    case let .localImage(fileName):
                        additions.append("![Generated image](mobilellm-image://\(fileName))")
                    case let .remote(url):
                        additions.append("![Generated image](\(url.absoluteString))")
                    case let .base64(data, _):
                        if let saved = MarkdownImageDiskStore.persistBase64(data: data) {
                            additions.append("![Generated image](mobilellm-image://\(saved.lastPathComponent))")
                        }
                    }
                }
            }
        }
        guard !additions.isEmpty else { return answer }
        let block = additions.joined(separator: "\n\n")
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? block : "\(answer)\n\n\(block)"
    }

    private static let inlineBase64MarkdownRegex = try! NSRegularExpression(
        pattern: #"!\[([^\]]*)\]\((data:(?:image\/[a-zA-Z0-9.+-]+|application\/octet-stream);base64,([A-Za-z0-9+/=\s]+))\)"#,
        options: []
    )

    /// Persists any inline base64 markdown images in `text` to disk and rewrites their URLs to
    /// `mobilellm-image://<fileName>` so conversation JSON stays compact across direct cloud image replies.
    static func persistingInlineBase64Images(in text: String) -> String {
        guard text.contains("data:image/") || text.contains("data:application/octet-stream;base64,") else {
            return text
        }
        let nsText = text as NSString
        let range = NSRange(location: 0, length: nsText.length)
        let matches = inlineBase64MarkdownRegex.matches(in: text, options: [], range: range)
        guard !matches.isEmpty else { return text }

        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            guard match.numberOfRanges >= 4 else { continue }
            let alt = nsText.substring(with: match.range(at: 1))
            let base64Payload = nsText.substring(with: match.range(at: 3))
            guard let data = Data(base64Encoded: base64Payload, options: .ignoreUnknownCharacters),
                  let saved = MarkdownImageDiskStore.persistBase64(data: data) else {
                continue
            }
            let replacement = "![\(alt)](mobilellm-image://\(saved.lastPathComponent))"
            mutable.replaceCharacters(in: match.range, with: replacement)
        }
        return mutable as String
    }

    private func commitAgentFailure(
        conversationID: UUID,
        assistantMessageID: UUID,
        message: String
    ) {
        if let runID = agentRuns?.presentation(for: conversationID)?.runID {
            StopReasonBoard.shared.clear(for: runID.description)
        }
        finalizeAgentRun(
            conversationID: conversationID,
            assistantMessageID: assistantMessageID,
            failed: true,
            errorMessage: message
        )
    }

    /// A run that ended without an answer (Stop/cancel or failure) must settle the streaming row:
    /// mark the turn Stopped/Failed and release the composer for the next send.
    private func settleAgentRunTerminal(
        conversationID: UUID,
        assistantMessageID: UUID,
        reason: AgentTerminalReason,
        message: String?
    ) {
        if let runID = agentRuns?.presentation(for: conversationID)?.runID {
            StopReasonBoard.shared.clear(for: runID.description)
        }
        flushStreamingBuffer()
        pauseReasoningClock()
        guard let ci = conversations.firstIndex(where: { $0.id == conversationID }),
              let mi = conversations[ci].messages.firstIndex(where: { $0.id == assistantMessageID })
        else {
            if streamingMessageID == assistantMessageID {
                resetStreamingBuffer()
                streaming = nil
                streamingMessageID = nil
                genTask = nil
            }
            return
        }
        var turn = conversations[ci].messages[mi]
        turn.emptyOutcome = reason == .cancelledByUser ? .stopped : .failed
        if let currentStreaming = streaming, streamingMessageID == assistantMessageID {
            if !currentStreaming.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                turn.answer = currentStreaming.answer
            }
            if !currentStreaming.reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                turn.reasoning = currentStreaming.reasoning
                if let duration = currentStreaming.thinkingDuration, duration > 0 {
                    turn.thinkingSeconds = duration
                }
            }
        }
        conversations[ci].messages[mi] = turn
        conversations[ci].updatedAt = Date()
        persist(conversations[ci])
        if streamingMessageID == assistantMessageID {
            speech?.stop(suppressCurrentTurn: true)
            resetStreamingBuffer()
            streaming = nil
            streamingMessageID = nil
            genTask = nil
        }
        if let message, reason != .cancelledByUser {
            showToast(Toast(message, kind: .error, autoDismiss: 5))
        }
        onAgentRunTerminal?(conversationID, reason)
    }

    private func finalizeAgentRun(
        conversationID: UUID,
        assistantMessageID: UUID,
        failed: Bool,
        errorMessage: String
    ) {
        guard let ci = conversations.firstIndex(where: { $0.id == conversationID }),
              let mi = conversations[ci].messages.firstIndex(where: { $0.id == assistantMessageID })
        else { return }
        if failed {
            var message = conversations[ci].messages[mi]
            message.emptyOutcome = .failed
            conversations[ci].messages[mi] = message
            conversations[ci].updatedAt = Date()
            persist(conversations[ci])
            showToast(Toast(errorMessage, kind: .error, autoDismiss: 5))
            onGenerationFinished?("生成未完成: \(errorMessage)")
        }
        if streamingMessageID == assistantMessageID {
            if failed {
                speech?.stop(suppressCurrentTurn: true)
            }
            resetStreamingBuffer()
            streaming = nil
            streamingMessageID = nil
            genTask = nil
        }
    }

    /// Reattaches to recoverable runs for the active thread without resuming them (spec §9.4:
    /// recovery is explicit user intent).
    public func recoverAgentRuns() async {
        await agentRuns?.refreshRecoverableRuns()
    }

    /// Reopens a recoverable run when the user opens its thread; the run stays paused until Resume.
    public func reopenAgentRun(_ recoverable: RecoverableAgentRun) async {
        do {
            let assistantMessageID = activeConversation?.messages
                .last(where: { $0.role == .assistant })?.id
            try await agentRuns?.reopen(
                recoverable: recoverable,
                assistantMessageID: assistantMessageID
            )
        } catch {
            showToast(Toast(error.localizedDescription, kind: .error, autoDismiss: 5))
        }
    }

    /// Regenerate an assistant turn: drop it (and anything after) and stream a fresh reply to the
    /// preceding user turn. `parentID` is preserved for the v1.0 branch pager.
    public func regenerate(assistantMessageID: UUID) {
        guard acceptingNewActions, agentRuntimeUnavailableReason == nil,
              streaming == nil, let ci = conversations.firstIndex(where: { $0.id == activeID }),
              let mi = conversations[ci].messages.firstIndex(where: { $0.id == assistantMessageID }),
              conversations[ci].messages[mi].role == .assistant else { return }
        let parentID = conversations[ci].messages[mi].parentID
        guard let ui = conversations[ci].messages.firstIndex(where: { $0.id == parentID }),
              conversations[ci].messages[ui].role == .user else { return }
        let oldUser = conversations[ci].messages[ui]
        // Clone the user message with a fresh UUID so that re-submitting to the durable
        // executor never hits a UNIQUE constraint on the messages table (the original UUID
        // is already committed from the first run). Attachment references point to files on
        // disk and are keyed by their own UUID, so they are safe to carry over as-is.
        let user = Message(
            id: UUID(),
            role: .user,
            createdAt: oldUser.createdAt,
            answer: oldUser.answer,
            parentID: oldUser.parentID,
            attachments: oldUser.attachments,
            fileAttachments: oldUser.fileAttachments
        )
        conversations[ci].messages[ui] = user
        purgeAttachments(of: Array(conversations[ci].messages[mi...]))
        conversations[ci].messages.removeSubrange(mi...)
        if let contextCutoff = conversations[ci].contextCutoffMessageID,
           !conversations[ci].messages.contains(where: { $0.id == contextCutoff }) {
            conversations[ci].contextCutoffMessageID = nil
        }
        if let generation = currentGenerationModel() {
            conversations[ci].modelID = generation.modelID
            conversations[ci].variantID = generation.variantID
        }
        let fresh = Message(role: .assistant, answer: "", parentID: user.id)
        conversations[ci].messages.append(fresh)
        conversations[ci].updatedAt = Date()
        if isShortcutsActive {
            startShortcutsGeneration(
                assistantID: fresh.id,
                in: conversations[ci].id,
                currentPrompt: user.answer
            )
            return
        }
        if let agentRuns {
            materializeToolPolicyIfNeeded(at: ci)
            startAgentRun(
                conversationID: conversations[ci].id,
                user: user,
                assistant: fresh,
                text: user.answer,
                attachments: [],
                attachmentRollback: nil,
                agentRuns: agentRuns
            )
        } else {
            startGeneration(assistantID: fresh.id, in: conversations[ci].id)
        }
    }

    /// Truncation flows drop whole turns from a LIVE thread — their attachment pixels must leave the disk
    /// with them (the same privacy promise hard-delete keeps), or regenerate/edit quietly leaks orphans.
    private func purgeAttachments(of dropped: [Message]) {
        let refs = dropped.compactMap(\.attachments).flatMap { $0 }
        let fileNames = dropped.compactMap(\.fileAttachments).flatMap { $0 }.compactMap(\.storedFileName)
        guard !refs.isEmpty || !fileNames.isEmpty else { return }
        let store = self.store
        Task {
            if !refs.isEmpty { await store.removeAttachments(refs) }
            if !fileNames.isEmpty { await store.removeAttachmentFiles(fileNames) }
        }
    }

    /// True when `id` is the newest assistant turn in `convo` — regenerating it discards nothing after it,
    /// so it can stay one-tap; regenerating an earlier one silently drops later turns and needs a confirm.
    public func isLastAssistantMessage(_ id: UUID, in convo: Conversation) -> Bool {
        convo.messages.last(where: { $0.role == .assistant })?.id == id
    }

    /// How many later turns regenerating the assistant message `id` would drop (everything after it).
    public func discardedTurnCount(regeneratingFrom id: UUID) -> Int {
        guard let convo = activeConversation,
              let mi = convo.messages.firstIndex(where: { $0.id == id }) else { return 0 }
        return convo.messages.count - (mi + 1)
    }

    /// Edit a user turn and resend: truncate from it, replace the text, and regenerate (branch pager
    /// UI is TODO(v1.0); the `parentID` plumbing is in place).
    public func editAndResend(userMessageID: UUID, newText: String) {
        let text = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard acceptingNewActions, agentRuntimeUnavailableReason == nil,
              !text.isEmpty, streaming == nil,
              let ci = conversations.firstIndex(where: { $0.id == activeID }),
              let mi = conversations[ci].messages.firstIndex(where: { $0.id == userMessageID }),
              conversations[ci].messages[mi].role == .user else { return }
        purgeAttachments(of: Array(conversations[ci].messages[(mi + 1)...]))
        conversations[ci].messages.removeSubrange((mi + 1)...)
        if let contextCutoff = conversations[ci].contextCutoffMessageID,
           !conversations[ci].messages.contains(where: { $0.id == contextCutoff }) {
            conversations[ci].contextCutoffMessageID = nil
        }
        let oldUser = conversations[ci].messages[mi]
        // Clone the user message with a fresh UUID so that re-submitting to the durable
        // executor never hits a UNIQUE constraint on the messages table (the original UUID
        // is already committed from the first run).
        let user = Message(
            id: UUID(),
            role: .user,
            createdAt: Date(),
            answer: text,
            parentID: oldUser.parentID,
            attachments: oldUser.attachments,
            fileAttachments: oldUser.fileAttachments
        )
        conversations[ci].messages[mi] = user
        if let generation = currentGenerationModel() {
            conversations[ci].modelID = generation.modelID
            conversations[ci].variantID = generation.variantID
        }
        let assistant = Message(role: .assistant, answer: "", parentID: user.id)
        conversations[ci].messages.append(assistant)
        conversations[ci].updatedAt = Date()
        if isShortcutsActive {
            startShortcutsGeneration(
                assistantID: assistant.id,
                in: conversations[ci].id,
                currentPrompt: text
            )
            return
        }
        if let agentRuns {
            materializeToolPolicyIfNeeded(at: ci)
            startAgentRun(
                conversationID: conversations[ci].id,
                user: user,
                assistant: assistant,
                text: text,
                attachments: [],
                attachmentRollback: nil,
                agentRuns: agentRuns
            )
        } else {
            startGeneration(assistantID: assistant.id, in: conversations[ci].id)
        }
    }

    private func startGeneration(assistantID: UUID, in conversationID: UUID,
                                 writeAttachments: [(id: UUID, data: Data)] = [],
                                 writeFileAttachments: [(fileName: String, payload: StagedFilePayload)] = [],
                                 attachmentRollback: AttachmentSendRollback? = nil) {
        guard let convo = conversations.first(where: { $0.id == conversationID }) else { return }
        var state = StreamingState(messageID: assistantID)
        state.phase = .warming
        // Only a real network handshake earns the note — local tools connect to nothing, and a lingering
        // "Connecting tools…" over plain prefill reads as a hang. Cleared as soon as the registry is up.
        // A send is an authorization boundary. Capture every per-tool choice synchronously, before the task
        // can suspend for attachment I/O or a cold model load; settings changed while warming apply only to
        // the next turn and can neither grant nor revoke capabilities retroactively.
        let toolsOn = settings.toolsEnabled
        let turnToolConfig = settings.builtInToolConfig
        let turnMCPServers = settings.mcpServers.filter {
            $0.isEnabled && !$0.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let turnMemoryEnabled = turnToolConfig.enabled.contains(.recall)

        if toolsOn, !turnMCPServers.isEmpty {
            state.warmingNote = "Connecting tools…"
        }
        // A turn carrying an image makes the engine bring the vision encoder up — ~940 MB and a few
        // seconds for the FIRST image of a session (it's resident afterwards, so later ones only pay to
        // encode). Either way the pause is real and needs a reason on screen; without one it reads as a
        // hang. The note clears the moment tokens start.
        let delegateVision = usesCloudVisionToolForAttachments
        if !delegateVision,
           convo.messages.last(where: { $0.role == .user })?.attachments?.isEmpty == false,
           activeModel?.variant.supportsVisionInput == true {
            state.warmingNote = "Reading image…"
        }
        streaming = state
        streamingMessageID = assistantID
        speech?.resetForNewTurn(messageID: assistantID, preferSystemVoice: !isOnlineActive)

        let history = convo.messagesAfterContextClear.filter { $0.id != assistantID }
        // What this turn asks about — the query the memory block is searched with, below.
        let memoryQuery = Self.memoryQuery(history: history)
        let engine = self.engine
        let turnSettings = self.settings
        let store = self.store

        genTask = Task { @MainActor [weak self] in
            do {
                // Persist this turn's attachment bytes to disk FIRST, so the reload-from-disk below (and
                // any later follow-up / history replay) sees them. Files, not inline JSON (the privacy +
                // record-size promise).
                do {
                    for attachment in writeAttachments {
                        try await store.writeAttachment(attachment.data, id: attachment.id)
                    }
                    try await Self.persistFilePayloads(writeFileAttachments, in: store)
                    writeFileAttachments.forEach { $0.payload.deleteTempFileIfNeeded() }
                } catch {
                    // A multi-image turn may have written one file before a later write failed. Remove
                    // every ref best-effort, roll the in-memory turn back, and restore the composer payload:
                    // no conversation record is ever allowed to point at pixels that did not reach disk.
                    await store.removeAttachments(writeAttachments.map { ImageRef(id: $0.id) })
                    await store.removeAttachmentFiles(writeFileAttachments.map(\.fileName))
                    if let attachmentRollback {
                        self?.recoverFailedAttachmentSend(attachmentRollback, error: error)
                    }
                    return
                }
                // Cold launch restores only model identity; the first turn loads its weights here. A
                // real engine/load failure is surfaced by AppContainer and must not fall through into
                // `generate` on an empty engine.
                guard await self?.ensureModelReady?() ?? true else {
                    self?.finalizeIfNeeded(assistantID: assistantID, stopReason: .cancelled, failed: true)
                    return
                }
                try Task.checkCancellation()
                guard let readyModel = self?.activeModel else {
                    self?.finalizeIfNeeded(assistantID: assistantID, stopReason: .cancelled, failed: true)
                    return
                }
                guard self?.streaming?.messageID == assistantID else { return }
                self?.streaming?.generatedBy = GenerationModel(readyModel)
                // Read model-dependent state only AFTER readiness: a concurrent explicit switch may have
                // completed while this turn waited for the one engine-mutation lane.
                let params = self?.effectiveSampling(for: readyModel.model) ?? turnSettings.sampling(
                    thinking: (self?.thinkingEnabled ?? false) && turnSettings.thinkingDisplay != .hidden,
                    model: readyModel.model
                )
                let dialect = ToolDialect(readyModel.model.architecture.promptTemplate)
                // After switching an image-bearing thread to a text-only model, history degrades to text
                // rather than being rejected by the newly resident engine. When delegating to the cloud
                // `vision_analysis` tool, keep local vision off so images go through the tool instead.
                let imageCapable = !delegateVision
                    && readyModel.variant.engine == .llamaCpp
                    && readyModel.variant.supportsVisionInput
                // Re-attach image bytes from disk for every image-bearing turn in THIS thread — the new
                // turn AND earlier ones — so a follow-up question still sees the image context. Loaded only
                // while generating (this local map is released when the task ends) and bounded by the
                // thread's image count, keeping memory honest on the phone.
                let imagesByMessage = imageCapable ? await Self.loadAttachmentImages(for: history, from: store) : [:]
                // Re-read memory before composing, not after: a fact the model saved with `remember` last
                // turn — or one the user just typed on the memory screen — has to be in THIS turn's prompt.
                await self?.memoryBook?.refresh()
                // Base system prompt + the active thread's skill + what's worth remembering for this turn.
                // All three ride the same path into `chatTurns`, so trimming, token accounting, and the
                // model all see exactly what was composed. Composed HERE, not captured at send time, so it
                // sees the memory refreshed just above; if the store is gone there's no one to stream to,
                // so stop rather than generate against an empty prompt.
                guard let systemPrompt = self?.composedSystemPrompt(
                    query: memoryQuery,
                    memoryEnabled: turnMemoryEnabled
                ) else { return }
                let effectiveCap = self?.effectiveContextTokenCap ?? params.contextTokenCap
                let isOnline = self?.isOnlineActive ?? false
                let toolOverhead = toolsOn
                    ? ContextPolicy.toolOverheadTokens(
                        measuredSchema: self?.agentToolSchemaTokens?() ?? 0,
                        contextLength: effectiveCap,
                        online: isOnline
                    )
                    : 0
                let historyInputCap = max(
                    256,
                    effectiveCap - ContextPolicy.reservedOutputTokens(for: effectiveCap) - toolOverhead
                )
                let turns = Self.chatTurns(messages: history, systemPrompt: systemPrompt,
                                           cap: historyInputCap,
                                           images: { imagesByMessage[$0.id] ?? [] },
                                           delegateAttachmentsToVisionTool: delegateVision)
                if toolsOn {
                    // Agent loop: the model may call the local calculator/clock, a Wikipedia lookup, or any
                    // tool exposed by a configured MCP server before answering.
                    guard let registry = try await self?.toolRegistry(
                        config: turnToolConfig,
                        servers: turnMCPServers,
                        conversationID: conversationID,
                        usesCloudVisionTool: delegateVision
                    ) else { return }
                    self?.streaming?.warmingNote = nil   // handshake done — the rest is plain prefill
                    let loop = ToolLoop(engine: engine, registry: registry, dialect: dialect)
                    initialToolLoop: for try await event in loop.run(messages: turns, params: params) {
                        guard let self, self.streaming?.messageID == assistantID else { return }
                        self.applyLoopEvent(event)
                        if case .done = event { break initialToolLoop }
                    }
                } else {
                    initialGeneration: for try await delta in engine.generate(messages: turns, params: params) {
                        guard let self, self.streaming?.messageID == assistantID else { return }
                        self.apply(delta)
                        if case .done = delta { break initialGeneration }
                    }
                }

                // Some reasoning models occasionally stop after emitting only their hidden reasoning —
                // either at a healthy EOS or because the reasoning consumed the token budget. Give those
                // exact outcomes ONE short, answer-only completion pass: no thinking, no ToolLoop/registry,
                // and no recursion. Cancellation, engine errors, stop sequences, and genuinely empty
                // generations all remain terminal as-is.
                try Task.checkCancellation()
                if let first = self?.streaming,
                   first.messageID == assistantID,
                   let firstStopReason = first.stats?.stopReason,
                   firstStopReason == .eos || firstStopReason == .maxTokens,
                   !first.reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   first.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self?.beginAnswerRecovery()
                    var recoveryParams = params
                    recoveryParams.thinking = false
                    recoveryParams.maxTokens = min(max(1, recoveryParams.maxTokens),
                                                   Self.answerRecoveryMaxTokens)
                    let recoveryTurns = Self.answerRecoveryTurns(turns)
                    answerRecovery: for try await delta in engine.generate(
                        messages: recoveryTurns,
                        params: recoveryParams
                    ) {
                        try Task.checkCancellation()
                        guard let self, self.streaming?.messageID == assistantID else { return }
                        switch delta {
                        case .reasoning:
                            // `thinking=false` is the hard request. If a model disobeys it, do not append a
                            // second hidden chain or restart its clock; the original reasoning stays intact.
                            break
                        case .answer, .done:
                            self.apply(delta)
                        }
                        if case .done = delta { break answerRecovery }
                    }
                }
                // A cancelled consumer ends the stream by returning nil (not by throwing), so detect
                // Stop here too — the partial is committed, never discarded (DESIGN §2.3).
                let finalStats = self?.streaming?.stats
                self?.finalizeIfNeeded(
                    assistantID: assistantID,
                    stopReason: Task.isCancelled ? .cancelled : (finalStats?.stopReason ?? .eos),
                    stats: finalStats
                )
            } catch is CancellationError {
                self?.finalizeIfNeeded(assistantID: assistantID, stopReason: .cancelled)
            } catch {
                self?.finalizeIfNeeded(assistantID: assistantID, stopReason: .cancelled, failed: true)
                self?.present(error)
            }
        }
    }

    /// Attachment persistence is part of accepting a send, not an ignorable side effect. If it fails,
    /// remove the provisional user/assistant pair, restore the exact staged images, and put the text back
    /// in the composer. A user may already have started typing the next draft while the write was in
    /// flight, so preserve that text after the restored draft instead of overwriting it.
    private func recoverFailedAttachmentSend(_ rollback: AttachmentSendRollback, error _: Error) {
        var provisionalIDs: Set<UUID> = [rollback.userID]
        if let assistantID = rollback.assistantID { provisionalIDs.insert(assistantID) }
        if let ci = conversations.firstIndex(where: { $0.id == rollback.conversationID }) {
            conversations[ci].messages.removeAll { provisionalIDs.contains($0.id) }
            // Restore only fields that still carry this send's provisional values. A rename, pin, or other
            // main-actor edit made while the disk write was suspended must win over this rollback.
            if let provisionalTitle = rollback.provisionalTitle,
               conversations[ci].title == provisionalTitle {
                conversations[ci].title = rollback.originalTitle
            }
            if let provisionalModelID = rollback.provisionalModelID,
               conversations[ci].modelID == provisionalModelID {
                conversations[ci].modelID = rollback.originalModelID
            }
            if let provisionalVariantID = rollback.provisionalVariantID,
               conversations[ci].variantID == provisionalVariantID {
                conversations[ci].variantID = rollback.originalVariantID
            }
            if let provisionalUpdatedAt = rollback.provisionalUpdatedAt,
               conversations[ci].updatedAt == provisionalUpdatedAt {
                conversations[ci].updatedAt = rollback.originalUpdatedAt
            }
        }

        if !rollback.text.isEmpty {
            draft = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? rollback.text
                : rollback.text + "\n\n" + draft
        }
        let restoredIDs = Set(rollback.stagedImages.map(\.id))
        pendingImages = rollback.stagedImages + pendingImages.filter { !restoredIDs.contains($0.id) }

        if let assistantID = rollback.assistantID, streaming?.messageID == assistantID {
            resetStreamingBuffer()
            streaming = nil
            streamingMessageID = nil
        }
        genTask = nil
        showToast(Toast(
            "Couldn't save the attached image. Your draft was restored; check available storage and try again.",
            kind: .error,
            autoDismiss: 6
        ))
    }

    private var cachedRegistry: ToolRegistry?
    private var cachedRegistrySignature: String?

    /// The tool set for a turn: the persisted built-in tools (assembled from `settings.builtInToolConfig`
    /// plus the injected memory / calendar / location seams), then every enabled MCP server's tools layered
    /// on top. Cached by a signature that covers BOTH the built-in config and the servers, so flipping any
    /// tool — a built-in toggle, a search engine, a muted MCP tool — takes effect on the next send, not the
    /// next launch.
    private func toolRegistry(
        config: BuiltInToolConfig,
        servers: [MCPServer],
        conversationID: UUID? = nil,
        usesCloudVisionTool: Bool = false
    ) async throws -> ToolRegistry {
        try Task.checkCancellation()
        let remoteServiceID = settings.webSearchOnlineServiceID
        let remoteService = settings.webSearchOnlineService
        let visionServiceID = usesCloudVisionTool ? settings.visionOnlineServiceID : nil
        let visionService = usesCloudVisionTool ? settings.visionOnlineService : nil
        let signature = Self.registrySignature(
            config: config,
            servers: servers,
            webSearchServiceID: remoteServiceID,
            webSearchService: remoteService,
            visionServiceID: visionServiceID,
            visionService: visionService,
            visionConversationID: usesCloudVisionTool ? conversationID : nil
        )
        if let cachedRegistry, cachedRegistrySignature == signature { return cachedRegistry }

        let webSearchExecutor: (@Sendable (String) async throws -> String)?
        if remoteServiceID != nil {
            let service = remoteService
            let credentials = openAICredentials
            let dialects = compactionDialects
            webSearchExecutor = { query in
                guard let service else {
                    throw NSError(
                        domain: "mobileLLM.webSearch",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Cloud web search service is not configured."]
                    )
                }
                let apiKey = (try? credentials?.loadAPIKey(serviceID: service.id)) ?? ""
                guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw NSError(
                        domain: "mobileLLM.webSearch",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Missing API key for cloud web search service '\(service.name)'."
                        ]
                    )
                }
                return try await OnlineCompletionClient(dialects: dialects).webSearch(
                    service: service,
                    apiKey: apiKey,
                    query: query
                )
            }
        } else {
            webSearchExecutor = nil
        }

        let visionAnalysisExecutor: (@Sendable (VisionAnalysisArguments) async throws -> String)?
        if usesCloudVisionTool, let service = visionService, let conversationID {
            let credentials = openAICredentials
            let dialects = compactionDialects
            let store = self.store
            visionAnalysisExecutor = { [weak self] args in
                let apiKey = (try? credentials?.loadAPIKey(serviceID: service.id)) ?? ""
                guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw NSError(
                        domain: "mobileLLM.visionAnalysis",
                        code: 1,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Missing API key for vision service '\(service.name)'."
                        ]
                    )
                }
                let storeOwner = self
                let messages: [Message] = await MainActor.run {
                    storeOwner?.conversations.first(where: { $0.id == conversationID })?.messagesAfterContextClear ?? []
                }
                let resolvedMessages: [Message]
                if messages.isEmpty, let loaded = await store.load(conversationID) {
                    resolvedMessages = loaded.messagesAfterContextClear
                } else {
                    resolvedMessages = messages
                }
                let attachments = try await VisionAttachmentResolver.resolve(
                    messages: resolvedMessages,
                    store: store,
                    requestedAttachment: args.attachment
                )
                return try await OnlineCompletionClient(
                    session: OnlineCompletionClient.longTimeoutSession,
                    dialects: dialects
                ).analyzeAttachments(
                    service: service,
                    apiKey: apiKey,
                    prompt: args.prompt,
                    attachments: attachments
                )
            }
        } else {
            visionAnalysisExecutor = nil
        }

        // The tools get the DURABLE store, not the book: they run inside the agent loop, off the main
        // actor, and the book is only the screen's (and the injector's) main-actor mirror of it.
        let builtIns = ToolRegistry.assemble(config: config, memoryStore: memoryBook?.store,
                                             eventStore: eventStore, locationProvider: locationProvider,
                                             shortcutExecutor: shortcutExecutor,
                                             webSearchExecutor: webSearchExecutor,
                                             visionAnalysisExecutor: visionAnalysisExecutor,
                                             avatarExpressionExecutor: avatarExpressionExecutor)
        let registry: ToolRegistry
        if servers.isEmpty {
            registry = builtIns
        } else {
            // `includeStandard: false` yields ONLY the MCP tools, so the assembled built-ins aren't
            // duplicated; the two lists are then concatenated (built-ins advertise first).
            let mcp = try await ToolRegistry.build(mcpServers: servers, includeStandard: false)
            registry = ToolRegistry(builtIns.tools + mcp.tools)
        }
        try Task.checkCancellation()
        cachedRegistry = registry
        cachedRegistrySignature = signature
        return registry
    }

    /// A stable string over everything that changes the assembled tool set — the enabled built-in tools,
    /// the search-engine order, and each enabled server's URL / token / muted tools. Pure + nonisolated so
    /// the cache-invalidation contract is unit-testable off the main actor, without building real registries.
    nonisolated static func registrySignature(
        config: BuiltInToolConfig,
        servers: [MCPServer],
        webSearchServiceID: String? = nil,
        webSearchService: OnlineService? = nil,
        visionServiceID: String? = nil,
        visionService: OnlineService? = nil,
        visionConversationID: UUID? = nil
    ) -> String {
        let builtins = config.enabled.map(\.rawValue).sorted().joined(separator: "+")
        let engines = config.searchEngines.map(\.rawValue).joined(separator: "+")
        let mcp = servers.map {
            "\($0.url)|\($0.token ?? "")|\($0.disabledTools.sorted().joined(separator: "+"))"
        }.joined(separator: ",")
        let remote = webSearchServiceID.map {
            "\($0)|\(webSearchService?.baseURL ?? "")|\(webSearchService?.modelID ?? "")"
        } ?? "builtin"
        let vision = visionServiceID.map {
            "\($0)|\(visionService?.baseURL ?? "")|\(visionService?.modelID ?? "")|\(visionConversationID?.uuidString ?? "")"
        } ?? "none"
        return "builtins:[\(builtins)];engines:[\(engines)];mcp:[\(mcp)];webSearch:[\(remote)];vision:[\(vision)]"
    }

    /// Map an agent-loop event onto the streaming state — reasoning/answer as usual, plus tool activity.
    private func applyLoopEvent(_ event: ToolLoopEvent) {
        guard streaming != nil else { return }
        switch event {
        case .reasoning(let s): apply(.reasoning(s))
        case .answer(let s): apply(.answer(s))
        case .discardAnswer:
            flushStreamingBuffer()
            pauseReasoningClock()
            streaming?.answer = ""
            speech?.discardBufferedStream()
            if streaming?.phase != .stopping {
                let hasReasoning = streaming?.reasoning.isEmpty == false
                streaming?.phase = hasReasoning ? .thinking : .warming
            }
        case .toolCall(let call):
            flushStreamingBuffer()
            pauseReasoningClock()
            if streaming?.phase != .stopping {
                // Pre-tool prose is only an intermediate agent-loop step, not the final answer. Restore
                // a live disclosure when there is reasoning to show (otherwise return to warming while
                // the tool runs). The duration remains the accumulated MODEL reasoning only; the tool and
                // its network wait are outside the active clock segment.
                let hasReasoning = streaming?.reasoning.isEmpty == false
                streaming?.phase = hasReasoning ? .thinking : .warming
            }
            let rawContent = call.rawText ?? (call.argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "{}" : call.argumentsJSON)
            streaming?.toolActivity.append(ToolRun(name: call.name, arguments: call.argumentsJSON, rawCallText: rawContent))
        case .toolResult(let call, let result):
            if let n = streaming?.toolActivity.count, n > 0 {
                streaming?.toolActivity[n - 1].result = result
                let dialect = currentToolDialect()
                streaming?.toolActivity[n - 1].rawResponseText = ToolPrompt.frameToolResult(result, name: call.name, dialect: dialect)
            }
        case .done(let stats): apply(.done(stats))
        }
    }

    private func apply(_ delta: EngineDelta) {
        guard streaming != nil else { return }
        switch delta {
        case .reasoning(let s):
            appendStreamReasoning(s)
        case .answer(let s):
            appendStreamAnswer(s)
        case .done(let stats):
            flushStreamingBuffer()
            pauseReasoningClock()
            streaming?.stats = stats
        }
    }

    /// Transition the same live row into its one permitted answer-only completion pass. The original
    /// reasoning and its frozen duration remain untouched; clearing first-pass stats prevents a clean
    /// second stream that omits `.done` from accidentally inheriting the first pass's terminal marker.
    private func beginAnswerRecovery() {
        flushStreamingBuffer()
        pauseReasoningClock()
        guard streaming != nil else { return }
        streaming?.answer = ""
        streaming?.stats = nil
        streaming?.phase = .warming
        streaming?.warmingNote = "Finishing answer…"
    }

    /// Close the active reasoning segment and add it to the turn's accumulated reasoning-only duration.
    /// Calling this repeatedly at answer/tool/done boundaries is idempotent because the segment start is
    /// cleared after the first close.
    private func pauseReasoningClock(at now: Date = Date()) {
        guard let started = streaming?.thinkingStartedAt else { return }
        flushStreamingBuffer()
        let elapsed = max(0, now.timeIntervalSince(started))
        // Read before opening the observed property's `_modify` accessor. Combining the read and write in
        // one optional-chain assignment overlaps Swift's dynamic exclusivity accesses and crashes when a
        // stream is cancelled while this boundary is being applied.
        let accumulated = streaming?.thinkingDuration ?? 0
        streaming?.thinkingDuration = accumulated + elapsed
        streaming?.thinkingStartedAt = nil
    }

    /// Commit the streamed reasoning/answer into the assistant message + autosave. Called on `.done`,
    /// on clean stream end, and on Stop/cancel (which always commits the partial — never discards).
    private func finalizeIfNeeded(assistantID: UUID, stopReason: StopReason,
                                  stats: Stats? = nil, failed: Bool = false) {
        // Only finalize OUR stream: a just-cancelled generation task can reach here AFTER a new send has
        // started a fresh stream, and an unguarded commit would stamp this task's stop reason onto the new
        // turn (a real race the coverage work surfaced). The messageID gate makes finalize idempotent
        // per-turn — the winning `.done`/stop already niled `streaming`, so a late loser no-ops.
        guard streaming?.messageID == assistantID else { return }
        commit(stopReason: stopReason, stats: stats, failed: failed)
    }

    private func commit(stopReason: StopReason, stats: Stats?, failed: Bool = false) {
        flushStreamingBuffer()
        pauseReasoningClock()
        guard let state = streaming,
              let ci = conversations.firstIndex(where: { $0.messages.contains { $0.id == state.messageID } }),
              let mi = conversations[ci].messages.firstIndex(where: { $0.id == state.messageID }) else {
            resetStreamingBuffer()
            streaming = nil
            streamingMessageID = nil
            return
        }
        let visibleAnswer = state.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ""
            : state.answer
        conversations[ci].messages[mi].answer = visibleAnswer
        conversations[ci].messages[mi].reasoning = state.reasoning.isEmpty ? nil : state.reasoning
        // Persist model reasoning time only. Tool/MCP/network waits and non-reasoning generation are paused
        // at their boundaries, so "Thought for Xs" does not really mean "the whole tool turn took Xs".
        conversations[ci].messages[mi].thinkingSeconds =
            state.reasoning.isEmpty ? nil : state.thinkingDuration
        conversations[ci].messages[mi].toolRuns = state.toolActivity.isEmpty ? nil : state.toolActivity
        conversations[ci].messages[mi].generatedBy = state.generatedBy
        if visibleAnswer.isEmpty {
            // Nothing was generated — do NOT fake a "0 tok · stop:…" stats line (the ghost reply). Mark
            // the outcome so the row renders a compact Stopped / Failed — Retry instead.
            // Distinguish "you stopped it" from "it ran to EOS with nothing to say" — the second is the
            // model's own outcome and shouldn't read as the user's action.
            conversations[ci].messages[mi].emptyOutcome = failed ? .failed
                : (stopReason == .cancelled ? .stopped : .noReply)
            conversations[ci].messages[mi].stats = nil
        } else {
            conversations[ci].messages[mi].emptyOutcome = nil
            conversations[ci].messages[mi].stats = stats ?? Stats(
                promptTokens: 0, genTokens: 0, promptTPS: 0,
                tokensPerSecond: 0, peakMemoryBytes: 0, stopReason: stopReason)
        }
        conversations[ci].updatedAt = Date()
        let convo = conversations[ci]
        resetStreamingBuffer()
        streaming = nil
        streamingMessageID = nil
        genTask = nil
        conversations.sort(by: Self.recency)
        persist(convo)
        if failed {
            speech?.stop(suppressCurrentTurn: true)
            onGenerationFinished?("生成失败: \(stopReason.rawValue)")
        } else if stopReason == .cancelled {
            speech?.stop(suppressCurrentTurn: true)
        } else if !visibleAnswer.isEmpty {
            speech?.finish(fullText: visibleAnswer, messageID: state.messageID)
            onGenerationFinished?(visibleAnswer)
        }
    }

    /// Cooperative boundary-stop (DESIGN §2.3 critique D1): not instant — lands at the next token
    /// boundary and always commits the partial answer. Always honored — the accidental-double-tap
    /// protection lives on the composer's Stop BUTTON (briefly disabled after send), not here, so an
    /// intentional stop during a long warm-up still works.
    public func stop() {
        flushStreamingBuffer()
        speech?.stop(suppressCurrentTurn: true)
        // Agent runtime mode: Stop is a durable cancel command, not a task cancellation.
        if agentRuntimeEnabled,
           let agentRuns,
           let conversationID = activeConversation?.id,
           agentRuns.presentation(for: conversationID) != nil
        {
            pauseReasoningClock()
            streaming?.phase = .stopping
            Task { await agentRuns.cancel(conversationID: conversationID) }
            return
        }
        guard streaming != nil else { return }
        pauseReasoningClock()
        streaming?.phase = .stopping
        genTask?.cancel()
    }

    // MARK: - Skills (per-conversation instruction packs; Skills v1)

    /// Skills activated for the active thread, resolved nil-safely against `skillStore`.
    public var activeSkills: [Skill] {
        guard let ids = activeConversation?.activeSkillIDs, !ids.isEmpty else { return [] }
        return ids.compactMap { skillStore?.skill(id: $0) }
    }

    /// First activated skill for callers expecting a single optional skill.
    public var activeSkill: Skill? { activeSkills.first }

    /// Every skill available to pick from the composer menu (empty when no store is wired).
    public var availableSkills: [Skill] { skillStore?.skills ?? [] }

    /// Persist a per-conversation multi-skill selection. Does NOT bump `updatedAt` — activating a
    /// skill is a config change, not a message, so it must not reorder the conversation list.
    public func setSkills(_ skillIDs: [UUID], for conversationID: UUID) {
        guard let i = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        let before = conversations[i].activeSkillIDs
        conversations[i].activeSkillIDs = skillIDs
        guard conversations[i].activeSkillIDs != before else { return }
        persist(conversations[i])
    }

    /// Persist a per-conversation single-skill selection (nil clears all).
    public func setSkill(_ skillID: UUID?, for conversationID: UUID) {
        setSkills(skillID.map { [$0] } ?? [], for: conversationID)
    }

    /// Set a single skill on the ACTIVE thread (nil clears all).
    public func setActiveSkill(_ skillID: UUID?) {
        guard let convo = activeConversation ?? newConversation() else { return }
        setSkill(skillID, for: convo.id)
    }

    /// Toggle one skill in the ACTIVE thread's multi-skill selection.
    public func toggleActiveSkill(_ skillID: UUID) {
        guard let convo = activeConversation ?? newConversation() else { return }
        var ids = convo.activeSkillIDs
        if let idx = ids.firstIndex(of: skillID) {
            ids.remove(at: idx)
        } else {
            ids.append(skillID)
        }
        setSkills(ids, for: convo.id)
    }

    /// Ensure a skill is included in the ACTIVE thread's multi-skill selection (idempotent).
    public func activateSkill(_ skillID: UUID) {
        guard let convo = activeConversation ?? newConversation() else { return }
        var ids = convo.activeSkillIDs
        guard !ids.contains(skillID) else { return }
        ids.append(skillID)
        setSkills(ids, for: convo.id)
    }

    /// Remove one skill from the ACTIVE thread's multi-skill selection.
    public func removeActiveSkill(_ skillID: UUID) {
        guard let convo = activeConversation else { return }
        var ids = convo.activeSkillIDs
        ids.removeAll { $0 == skillID }
        setSkills(ids, for: convo.id)
    }

    /// The system prompt for a turn: the base prompt, all active skills' instruction fragments, and the
    /// facts worth remembering for `query` (blank — the default — means the freshest few). Both the
    /// generation path (`startGeneration`) and the context meter (`contextUsage`) route through this, so
    /// every part is charged to the window exactly once and shown honestly.
    func composedSystemPrompt(query: String = "", memoryEnabled: Bool? = nil) -> String {
        Self.systemPrompt(base: effectiveBaseSystemPrompt, skills: activeSkills,
                          memoryBlock: memoryBlock(for: query, enabled: memoryEnabled))
    }

    /// Pure composition (unit-tested) for a single optional skill (back-compat).
    nonisolated static func systemPrompt(base: String, skill: Skill?, memoryBlock: String? = nil) -> String {
        systemPrompt(base: base, skills: skill.map { [$0] } ?? [], memoryBlock: memoryBlock)
    }

    /// Pure composition (unit-tested): `base` + `"\n\n## Active skill: <name>\n<instructions>"` for each
    /// active skill, then the memory block.
    nonisolated static func systemPrompt(base: String, skills: [Skill], memoryBlock: String? = nil) -> String {
        var parts: [String] = []
        let trimmedBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBase.isEmpty { parts.append(base) }
        for skill in skills {
            parts.append("## Active skill: \(skill.name)\n\(skill.instructions)")
        }
        if let memoryBlock, !memoryBlock.isEmpty { parts.append(memoryBlock) }
        return parts.joined(separator: "\n\n")
    }

    // MARK: - Memory (auto-recall into the prompt)

    /// The memory block for `query`, or nil when memory is switched off (`AppSettings.memoryEnabled`),
    /// unwired, or empty. Reads the book's main-actor mirror — `startGeneration` refreshes it right before
    /// composing, and the meter shows whatever the last refresh left.
    private func memoryBlock(for query: String, enabled: Bool? = nil) -> String? {
        guard enabled ?? settings.memoryEnabled,
              let facts = memoryBook?.snapshotFacts, !facts.isEmpty else { return nil }
        return Self.memoryBlock(facts, query: query)
    }

    // MARK: - Context meter

    private struct ContextHistoryCache {
        let conversationID: UUID
        let messages: [Message]
        let compactionEnabled: Bool
        let contextCutoffID: UUID?
        let compactionCutoffID: UUID?
        let compactionSummary: String?
        let historyTokens: Int
        let recentUserTurns: [String]
    }
    @ObservationIgnored private var contextHistoryCache: ContextHistoryCache?

    private struct ContextOverheadCache {
        let conversationID: UUID
        let cap: Int
        let isOnline: Bool
        let recentUserTurns: [String]
        let baseSystemPrompt: String
        let activeSkills: [Skill]
        let memoryEnabled: Bool
        let memoryFacts: [MemoryFact]
        let toolSchemaTokens: Int
        let fixedOverheadTokens: Int
    }
    @ObservationIgnored private var contextOverheadCache: ContextOverheadCache?

    /// Tokens currently used by the active thread's context vs the cap (composer meter; DESIGN §4).
    public func contextUsage() -> (used: Int, cap: Int) {
        // The meter must show the cap the engine actually runs at, not the requested one.
        let cap = effectiveContextTokenCap
        guard let convo = activeConversation else {
            contextHistoryCache = nil
            contextOverheadCache = nil
            return (0, cap)
        }
        let online = isOnlineActive
        let compactionEnabled = settings.autoCompactionEnabled && !online

        let historyTokens: Int
        let recentUserTurns: [String]
        if let cache = contextHistoryCache,
           cache.conversationID == convo.id,
           cache.compactionEnabled == compactionEnabled,
           cache.contextCutoffID == convo.contextCutoffMessageID,
           cache.compactionCutoffID == convo.compactionCutoffMessageID,
           cache.compactionSummary == convo.compactionSummary,
           cache.messages == convo.messages {
            historyTokens = cache.historyTokens
            recentUserTurns = cache.recentUserTurns
        } else {
            let visibleContextMessages = convo.messagesAfterContextClear
            let messagesToCount: [Message]
            var summaryTokens = 0
            if compactionEnabled,
               let summary = convo.compactionSummary, !summary.isEmpty,
               let cutoff = convo.compactionCutoffMessageID,
               let active = ContextCompactor.activeMessages(visibleContextMessages, cutoffID: cutoff) {
                messagesToCount = active
                summaryTokens = ContextCompactor.tokens(in: ContextCompactor.summaryBlock(summary), role: .system)
            } else {
                messagesToCount = visibleContextMessages
            }
            var computedHistoryTokens = summaryTokens
            for message in messagesToCount where !message.answer.isEmpty {
                computedHistoryTokens += ContextCompactor.tokens(of: message)
            }
            let computedRecentUserTurns = messagesToCount
                .filter { $0.role == .user && !$0.answer.isEmpty }
                .suffix(2)
                .map(\.answer)
            contextHistoryCache = ContextHistoryCache(
                conversationID: convo.id,
                messages: convo.messages,
                compactionEnabled: compactionEnabled,
                contextCutoffID: convo.contextCutoffMessageID,
                compactionCutoffID: convo.compactionCutoffMessageID,
                compactionSummary: convo.compactionSummary,
                historyTokens: computedHistoryTokens,
                recentUserTurns: computedRecentUserTurns
            )
            historyTokens = computedHistoryTokens
            recentUserTurns = computedRecentUserTurns
        }

        // Measured with `ContextCompactor.tokens` — the runtime's own estimator — and the same fixed overhead
        // as the compaction trigger (system prompt, output reserve, tool schemas), so the meter,
        // compaction and the runtime's truncation all agree on what "full" means. Does not read `draft`,
        // so typing in the composer never invalidates `ContextMeterBar` or re-runs `MemoryRanking.rank`
        // on the main thread on every keystroke.
        let baseSystemPrompt = effectiveBaseSystemPrompt
        let skills = activeSkills
        let memoryOn = settings.memoryEnabled
        let facts = memoryOn ? (memoryBook?.facts ?? []) : []
        let toolSchemaTokens = settings.toolsEnabled ? (agentToolSchemaTokens?() ?? 0) : 0

        let fixedOverhead: Int
        if let cache = contextOverheadCache,
           cache.conversationID == convo.id,
           cache.cap == cap,
           cache.isOnline == online,
           cache.recentUserTurns == recentUserTurns,
           cache.baseSystemPrompt == baseSystemPrompt,
           cache.activeSkills == skills,
           cache.memoryEnabled == memoryOn,
           cache.memoryFacts == facts,
           cache.toolSchemaTokens == toolSchemaTokens {
            fixedOverhead = cache.fixedOverheadTokens
        } else {
            let query = recentUserTurns.filter { !$0.isEmpty }.joined(separator: " ")
            let memBlock = (!facts.isEmpty) ? Self.memoryBlock(facts, query: query) : nil
            let system = Self.systemPrompt(base: baseSystemPrompt, skills: skills, memoryBlock: memBlock)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let computedOverhead = ContextPolicy.fixedOverheadTokens(
                systemPromptTokens: ContextCompactor.tokens(in: system, role: .system),
                currentUserTokens: 0,
                toolSchemaTokens: toolSchemaTokens,
                contextLength: cap,
                online: online
            )
            contextOverheadCache = ContextOverheadCache(
                conversationID: convo.id,
                cap: cap,
                isOnline: online,
                recentUserTurns: recentUserTurns,
                baseSystemPrompt: baseSystemPrompt,
                activeSkills: skills,
                memoryEnabled: memoryOn,
                memoryFacts: facts,
                toolSchemaTokens: toolSchemaTokens,
                fixedOverheadTokens: computedOverhead
            )
            fixedOverhead = computedOverhead
        }

        var used = fixedOverhead + historyTokens
        used += streaming.map {
            ContextCompactor.tokens(in: $0.answer, role: .assistant) + ContextCompactor.tokens(in: $0.reasoning, role: .assistant)
        } ?? 0
        return (min(used, cap), cap)
    }

    // MARK: - Toasts

    public func showToast(_ toast: Toast, action: (@MainActor () -> Void)? = nil) {
        bannerDismissTask?.cancel()
        banner = toast
        bannerAction = action
        if let seconds = toast.autoDismiss {
            let id = toast.id
            bannerDismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if self?.banner?.id == id { self?.banner = nil; self?.bannerAction = nil }
            }
        }
    }

    public func runBannerAction() {
        let action = bannerAction
        banner = nil
        bannerAction = nil
        action?()
    }

    public func dismissBanner() { banner = nil; bannerAction = nil }

    /// Map an engine/runtime error to a banner with a forward action (DESIGN §2.5).
    private func present(_ error: Error) {
        if error is CancellationError { return }
        switch error {
        case ThermalError.pausedForHeat:
            showToast(Toast("Paused to let the device cool — it'll resume automatically.",
                            kind: .warning, autoDismiss: 4))
        case let activation as ModelActivationError:
            showToast(Toast(activation.message, kind: .error, actionTitle: activation.forwardTitle,
                            autoDismiss: nil))
        default:
            showToast(Toast(error.localizedDescription, kind: .error, autoDismiss: 4))
        }
    }

    // MARK: - Persistence

    private func persist(_ conversation: Conversation) {
        guard !conversationEraseInProgress else { return }
        persistenceSequence &+= 1
        let sequence = persistenceSequence
        let epoch = persistenceEpoch
        let predecessor = persistenceTail
        let task = Task { @MainActor [weak self] in
            await predecessor?.value
            guard let self else { return }
            guard self.persistenceEpoch == epoch, !self.conversationEraseInProgress else {
                self.completePersistence(sequence: sequence)
                return
            }
            do {
                try await self.store.save(conversation)
                guard self.persistenceEpoch == epoch, !self.conversationEraseInProgress else {
                    self.completePersistence(sequence: sequence)
                    return
                }
                self.pendingSaveFailures[conversation.id] = nil   // this thread is safe on disk again
            } catch {
                guard self.persistenceEpoch == epoch, !self.conversationEraseInProgress else {
                    self.completePersistence(sequence: sequence)
                    return
                }
                // Disk full / unwritable: don't lose the turn silently. Remember it for Retry and surface
                // one banner for the burst.
                self.pendingSaveFailures[conversation.id] = conversation
                self.surfacePersistFailure()
            }
            self.completePersistence(sequence: sequence)
        }
        persistenceTail = task
    }

    private func completePersistence(sequence: UInt64) {
        if persistenceSequence == sequence {
            persistenceTail = nil
        }
    }

    /// One save-failure banner per burst: suppressed while its banner is still on screen, re-shown once
    /// that banner is gone and a later save fails.
    private func surfacePersistFailure() {
        if let id = persistFailureBannerID, banner?.id == id { return }
        let toast = Toast("Couldn't save changes — the device may be out of storage.",
                          kind: .error, actionTitle: "Retry", autoDismiss: nil)
        persistFailureBannerID = toast.id
        showToast(toast, action: { [weak self] in self?.retryPersist() })
    }

    private func retryPersist() {
        let pending = Array(pendingSaveFailures.values)
        pendingSaveFailures.removeAll()
        for convo in pending { persist(convo) }
    }

    // MARK: - Shortcuts Model Generation

    private func startShortcutsGeneration(
        assistantID: UUID,
        in conversationID: UUID,
        currentPrompt: String,
        writeAttachments: [(id: UUID, data: Data)] = [],
        attachmentRollback: AttachmentSendRollback? = nil
    ) {
        guard let convo = conversations.first(where: { $0.id == conversationID }) else { return }
        var state = StreamingState(messageID: assistantID)
        state.phase = .warming
        state.warmingNote = "正在调用快捷指令..."
        streaming = state
        streamingMessageID = assistantID
        speech?.resetForNewTurn(messageID: assistantID, preferSystemVoice: !isOnlineActive)

        let completedTurns = convo.messagesAfterContextClear.filter { $0.id != assistantID && $0.role != .system }
        let priorHistory = completedTurns.dropLast()
        let historyTuples: [(role: String, content: String)] = priorHistory.map { ($0.role.rawValue, $0.answer) }
        let system = composedSystemPrompt(query: currentPrompt)

        let store = self.store
        let shortcutName = settings.shortcutsShortcutName
        let executor = self.shortcutExecutor

        genTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                var firstImageFileName: String? = nil
                do {
                    for attachment in writeAttachments {
                        try await store.writeAttachment(attachment.data, id: attachment.id)
                        if firstImageFileName == nil {
                            let fileName = "\(attachment.id.uuidString).jpg"
                            firstImageFileName = fileName
                            let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                            let tasksDir = documentsURL.appendingPathComponent("tasks")
                            try? FileManager.default.createDirectory(at: tasksDir, withIntermediateDirectories: true)
                            let imageURL = tasksDir.appendingPathComponent(fileName)
                            try? attachment.data.write(to: imageURL)
                        }
                    }
                } catch {
                    await store.removeAttachments(writeAttachments.map { ImageRef(id: $0.id) })
                    if let attachmentRollback {
                        self.recoverFailedAttachmentSend(attachmentRollback, error: error)
                    }
                    return
                }

                guard let executor else {
                    self.commitShortcutsFailure(
                        conversationID: conversationID,
                        assistantMessageID: assistantID,
                        message: "快捷指令服务未初始化"
                    )
                    return
                }

                // 格式化可用工具说明
                var toolDesc = ""
                if self.settings.toolsEnabled,
                   let registry = try? await self.toolRegistry(config: self.settings.builtInToolConfig, servers: self.settings.mcpServers) {
                    toolDesc = ShortcutsModelPromptBuilder.formatToolDeclarations(registry.tools.map(\.schema))
                }

                // 计算当前会话的指令配置哈希指纹（涵盖 System Prompt、活跃 Skill、工具列表及开关）
                var hasher = Hasher()
                hasher.combine(system)
                hasher.combine(toolDesc)
                let currentFingerprint = hasher.finalize()
                let lastFingerprint = self.lastShortcutsConfigFingerprint[conversationID]
                // 判定是否需要全量发送：新 Chat 首轮，或者检测到中途变更了 Skill / 工具配置 / 系统提示词
                let shouldSendFullContext = priorHistory.isEmpty || (lastFingerprint != currentFingerprint)

                var currentMsg = ShortcutsModelPromptBuilder.buildMessage(
                    systemPrompt: system,
                    toolDescriptions: toolDesc,
                    history: historyTuples,
                    currentPrompt: currentPrompt,
                    fullContext: shouldSendFullContext
                )
                self.lastShortcutsConfigFingerprint[conversationID] = currentFingerprint

                var toolRuns: [ToolRun] = []
                var iteration = 0
                let maxIterations = 5

                while iteration < maxIterations {
                    iteration += 1
                    let paramsDict = ShortcutsModelPromptBuilder.buildParams(msg: currentMsg, fileName: firstImageFileName)
                    firstImageFileName = nil // 仅首次传递附件图片
                    let paramsData = (try? JSONSerialization.data(withJSONObject: paramsDict, options: [])) ?? Data()
                    let paramsString = String(data: paramsData, encoding: .utf8) ?? "{}"
                    let taskId = UUID().uuidString
                    self.streaming?.warmingNote = iteration > 1 ? "正在将工具结果回传给快捷指令..." : "正在调用快捷指令..."

                    let rawResult = try await executor.executeTask(
                        action: "exec",
                        shortcut: shortcutName,
                        params: paramsString,
                        taskId: taskId,
                        timeoutSeconds: 25,
                        onTaskDispatched: { [weak self] in
                            Task { @MainActor in
                                // 仅在首轮任务派发时通知更新“思考中”，后续工具回传迭代不重复触发
                                if iteration == 1 {
                                    self?.onShortcutsTaskDispatched?()
                                }
                            }
                        }
                    )

                    let answerContent = ShortcutsModelPromptBuilder.extractResultContent(from: rawResult)

                    // 检查是否包含工具调用
                    if self.settings.toolsEnabled,
                       let toolCall = ShortcutsModelPromptBuilder.parseToolCall(from: answerContent) {

                        if let registry = try? await self.toolRegistry(config: self.settings.builtInToolConfig, servers: self.settings.mcpServers),
                           let tool = registry.tools.first(where: { $0.schema.name == toolCall.tool || $0.schema.name.lowercased() == toolCall.tool.lowercased() }) {

                            self.streaming?.warmingNote = "正在执行工具: \(toolCall.tool)..."
                            if self.streaming?.phase != .stopping {
                                self.streaming?.phase = .answering
                            }
                            let argsData = (try? JSONSerialization.data(withJSONObject: toolCall.arguments, options: [])) ?? Data()
                            let argsString = String(data: argsData, encoding: .utf8) ?? "{}"
                            let argsSummary = (try? String(data: JSONSerialization.data(withJSONObject: toolCall.arguments), encoding: .utf8)) ?? "{}"
                            self.streaming?.toolActivity.append(ToolRun(name: toolCall.tool, arguments: argsSummary, result: nil))
                            let liveIndex = (self.streaming?.toolActivity.count ?? 1) - 1
                            let toolResultText = await tool.execute(argumentsJSON: argsString)
                            if let count = self.streaming?.toolActivity.count, liveIndex >= 0, liveIndex < count {
                                self.streaming?.toolActivity[liveIndex].result = toolResultText
                            }

                            let run = ToolRun(name: toolCall.tool, arguments: argsSummary, result: toolResultText)
                            toolRuns.append(run)

                            // 将工具执行结果作为当前轮的纯净反馈回传给快捷指令模型
                            currentMsg = ShortcutsModelPromptBuilder.buildMessage(
                                systemPrompt: system,
                                toolDescriptions: toolDesc,
                                history: historyTuples,
                                currentPrompt: """
                                【原始提问】
                                \(currentPrompt)

                                【工具执行结果（tool: \(toolCall.tool)）】
                                \(toolResultText)

                                请根据上述工具执行结果，以自然语言直接回答用户最初的提问。
                                """,
                                fullContext: false
                            )
                            continue
                        } else {
                            // 工具不存在（模型幻觉防范）：回传明确错误提示，让模型改用其他工具或直接回答
                            currentMsg = ShortcutsModelPromptBuilder.buildMessage(
                                systemPrompt: system,
                                toolDescriptions: toolDesc,
                                history: historyTuples,
                                currentPrompt: """
                                【原始提问】
                                \(currentPrompt)

                                【工具执行错误】
                                未找到名为 '\(toolCall.tool)' 的工具。请仅使用【可用工具说明】中声明的工具，或直接以自然语言回答用户最初的提问。
                                """,
                                fullContext: false
                            )
                            continue
                        }
                    } else {
                        // 无工具调用，完成并以打字机呈现最终回答
                        await self.streamShortcutsTypewriter(
                            result: answerContent,
                            assistantID: assistantID,
                            conversationID: conversationID,
                            toolRuns: toolRuns
                        )
                        return
                    }
                }

                // 达到最大轮次时的安全退出
                self.commitShortcutsFailure(
                    conversationID: conversationID,
                    assistantMessageID: assistantID,
                    message: "快捷指令工具调用已达最大轮次上限"
                )
            } catch is CancellationError {
                if Task.isCancelled || self.streaming?.phase == .stopping {
                    self.finalizeIfNeeded(assistantID: assistantID, stopReason: .cancelled, failed: false)
                }
            } catch {
                if Task.isCancelled || self.streaming?.phase == .stopping {
                    self.finalizeIfNeeded(assistantID: assistantID, stopReason: .cancelled, failed: false)
                    return
                }
                var failureMessage = "快捷指令执行失败: \(error.localizedDescription)"
                if let shortcutError = error as? ShortcutAutomationError {
                    switch shortcutError {
                    case .timeout(let sec):
                        failureMessage = "快捷指令【\(shortcutName)】响应超时（\(sec)秒）。请检查系统快捷指令中是否存在同名指令，以及自动化是否已开启。"
                    case .permissionDenied:
                        failureMessage = "快捷指令自动化缺少通知权限，请在系统设置中允许本应用发送通知。"
                    case .missingShortcut:
                        failureMessage = "未指定快捷指令名称，请在设置中配置对应的快捷指令。"
                    default:
                        break
                    }
                }
                self.commitShortcutsFailure(
                    conversationID: conversationID,
                    assistantMessageID: assistantID,
                    message: failureMessage
                )
            }
        }
    }

    private func streamShortcutsTypewriter(
        result: String,
        assistantID: UUID,
        conversationID: UUID,
        toolRuns: [ToolRun] = []
    ) async {
        guard streamingMessageID == assistantID else { return }
        streaming?.warmingNote = nil
        streaming?.phase = .answering
        let text = result.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            commitShortcutsAnswer(
                conversationID: conversationID,
                assistantMessageID: assistantID,
                text: "快捷指令未返回任何结果。",
                toolRuns: toolRuns
            )
            return
        }

        speech?.finish(fullText: text, messageID: assistantID)

        var currentText = ""
        let chars = Array(text)
        let chunkSize = max(1, chars.count / 40)
        var index = 0
        while index < chars.count {
            if Task.isCancelled || streamingMessageID != assistantID { break }
            let nextIndex = min(index + chunkSize, chars.count)
            currentText.append(contentsOf: chars[index..<nextIndex])
            streaming?.answer = currentText
            index = nextIndex
            try? await Task.sleep(nanoseconds: 20_000_000)
        }

        commitShortcutsAnswer(
            conversationID: conversationID,
            assistantMessageID: assistantID,
            text: text,
            toolRuns: toolRuns
        )
    }

    private func commitShortcutsAnswer(
        conversationID: UUID,
        assistantMessageID: UUID,
        text: String,
        toolRuns: [ToolRun] = []
    ) {
        guard let ci = conversations.firstIndex(where: { $0.id == conversationID }),
              let mi = conversations[ci].messages.firstIndex(where: { $0.id == assistantMessageID })
        else { return }
        var message = conversations[ci].messages[mi]
        message.answer = text
        if !toolRuns.isEmpty {
            message.toolRuns = toolRuns
            message.answer = Self.appendingMissingToolGeneratedImages(to: message.answer, from: toolRuns)
        }
        message.answer = Self.persistingInlineBase64Images(in: message.answer)
        if let generation = currentGenerationModel() { message.generatedBy = generation }
        conversations[ci].messages[mi] = message
        conversations[ci].updatedAt = Date()
        persist(conversations[ci])
        onGenerationFinished?(text)
        if streamingMessageID == assistantMessageID {
            resetStreamingBuffer()
            streaming = nil
            streamingMessageID = nil
            genTask = nil
        }
    }

    private func commitShortcutsFailure(
        conversationID: UUID,
        assistantMessageID: UUID,
        message: String
    ) {
        finalizeIfNeeded(assistantID: assistantMessageID, stopReason: .cancelled, failed: true)
        showToast(Toast(message, kind: .error, autoDismiss: 5))
        onGenerationFinished?("快捷指令运行失败: \(message)")
    }
}
