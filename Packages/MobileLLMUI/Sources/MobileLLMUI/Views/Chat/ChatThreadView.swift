// SPDX-License-Identifier: MIT

import SwiftUI
import AppUI
import LLMCore
#if canImport(UIKit)
import UIKit
#endif

/// 纯数值容器：记录视口与内容高度，避免软键盘收放动画或流式增长时修改 @State 触发整树重绘闪烁
private final class ScrollMetrics {
    var viewportHeight: CGFloat = 0
    var keyboardOverlap: CGFloat = 0
    var contentHeight: CGFloat = 0
    var needsInitialScroll: Bool = true
    /// 软键盘完全收起后的真实视口高度（当前可视高 + 键盘遮挡高）
    var restingViewportHeight: CGFloat { viewportHeight + keyboardOverlap }
    /// 软键盘是否处于弹起或收起过渡态
    var isKeyboardElevated: Bool { keyboardOverlap > 1 }
    /// 内容是否真实超出无键盘的全屏视口（消除发送瞬间因半屏高度产生的假溢出回弹）
    var isOverflowing: Bool { restingViewportHeight > 0 && contentHeight > restingViewportHeight + 2 }
}

/// The message list + streaming surface (DESIGN §4). User turns are right-aligned bubbles; assistant
/// turns are full-width document text. History ALWAYS renders (a suspended/absent model never hides the
/// thread); a distinct loading state owns a cold-start load; sticky-bottom autoscroll with a "⌄ new"
/// pill when scrolled away.
struct ChatThreadView: View {
    let chat: ChatStore
    let displayMode: ThinkingDisplayMode
    /// A model is loading (cold start / switch) — shown as its own state, never as "no model".
    var isLoadingModel: Bool = false
    /// Best-effort name of the model being loaded (for the loading state).
    var loadingModelName: String = "your model"
    var onOpenModels: () -> Void
    /// Open the quick model switcher (the empty state's title is the picker).
    var onSwitchModel: () -> Void = {}
    /// The durable agent runtime projection surface; nil in legacy/preview layouts.
    var agentRuns: AgentRunStore? = nil
    /// Extra bottom lift while the software keyboard is up.
    var keyboardOverlap: CGFloat = 0

    @State private var atBottom = true
    @State private var userScrolledUp = false
    @State private var isUserDragging = false
    @State private var metrics = ScrollMetrics()
    @State private var editing: Message?
    @State private var editText = ""
    /// A mid-history regenerate awaiting confirmation (nil = none pending).
    @State private var regenTarget: Message?
    @State private var showingAgentTrace = false
    private let bottomID = "thread-bottom"

    private var conversation: Conversation? { chat.activeConversation }
    /// Stable across tokens (only flips at generation start/stop), so reading it here never makes the
    /// whole thread re-diff mid-stream — the live row observes `streaming` on its own.
    private var isBusy: Bool { chat.streamingMessageID != nil }

    var body: some View {
        Group {
            if let convo = conversation, !convo.messages.isEmpty {
                thread(convo)                                  // history first — never hidden by model state
            } else if isLoadingModel {
                centeredOrScrolling { ModelLoadingState(modelName: loadingModelName) }
            } else if !chat.hasModel {
                centeredOrScrolling { NoModelState(onOpenModels: onOpenModels) }
            } else {
                centeredOrScrolling {
                    EmptyChatState(modelName: chat.onlineModelID.map(OnlineModelIdentity.displayLabel)
                                   ?? chat.activeModel?.model.displayName ?? "your model",
                                   onExample: { prompt in
                                       chat.draft = prompt
                                       chat.send()
                                   },
                                   onSwitchModel: onSwitchModel,
                                   activeSkills: chat.activeSkills,
                                   isOnline: chat.isOnlineActive)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        // Tap anywhere in the thread AREA — every branch, including the suggestion/empty states, which
        // live outside the scroll view — to drop the keyboard. Simultaneous, so row buttons still work;
        // the composer is a sibling (safe-area inset), so focusing the field never self-dismisses.
        .simultaneousGesture(TapGesture().onEnded { Self.dismissKeyboard() })
        .sheet(item: $editing) { message in editSheet(message) }
        .sheet(isPresented: $showingAgentTrace) {
            if let convoID = conversation?.id,
               let run = agentRuns?.presentation(for: convoID) {
                AgentRunTraceSheet(run: run)
            }
        }
        .alert("Regenerate this reply?",
               isPresented: Binding(get: { regenTarget != nil }, set: { if !$0 { regenTarget = nil } }),
               presenting: regenTarget) { message in
            let n = chat.discardedTurnCount(regeneratingFrom: message.id)
            Button("Discard \(n) later turn\(n == 1 ? "" : "s")", role: .destructive) {
                chat.regenerate(assistantMessageID: message.id)
                regenTarget = nil
            }
            Button("Cancel", role: .cancel) { regenTarget = nil }
        } message: { _ in
            Text("Regenerating an earlier reply removes every turn after it.")
        }
    }

    /// Center a placeholder (empty / loading / no-model) in the available height, but SCROLL instead of
    /// overflowing when that height is tight. With the keyboard up, the composer's safe-area inset shrinks
    /// this area by the keyboard's height; a plain centered VStack that's taller than what's left overflows
    /// symmetrically, and the top half draws OVER the nav bar — the reported "empty-state header on top of
    /// the model name". Pinning the content to at least the viewport height keeps it centered when there's
    /// room and lets it scroll (below the bar, never over it) when there isn't. Dragging also dismisses the
    /// keyboard, so the prompts a lifted keyboard covers are one swipe away.
    @ViewBuilder private func centeredOrScrolling<Content: View>(
        @ViewBuilder _ content: @escaping () -> Content) -> some View {
        GeometryReader { geo in
            ScrollView {
                content().frame(minHeight: geo.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.immediately)
        }
    }

    // MARK: Thread

    private func thread(_ convo: Conversation) -> some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: Theme.Space.lg) {
                    ForEach(convo.messages) { message in
                        row(message).id(message.id)
                        if convo.contextCutoffMessageID == message.id {
                            ContextClearDivider {
                                chat.restoreClearedContext()
                            }
                            .id("context-clear-\(message.id.uuidString)")
                        }
                    }
                    if let agentRuns {
                        let lastFailed = convo.messages.last(where: { $0.role == .assistant && $0.emptyOutcome == .failed })
                        AgentRunPanelRow(
                            store: agentRuns,
                            conversationID: convo.id,
                            onRetry: lastFailed.map { msg in { requestRegenerate(msg) } }
                        )
                    }
                    Color.clear
                        .frame(height: Theme.Space.md)
                        .id(bottomID)
                        .onAppear {
                            atBottom = true
                            if !isBusy && !isUserDragging {
                                userScrolledUp = false
                            }
                        }
                        .onDisappear { atBottom = false }
                }
                .padding([.top, .horizontal], Theme.Space.lg)
                .frame(maxWidth: Theme.Layout.readingColumn, alignment: .leading)
                .frame(maxWidth: .infinity)
                .background(GeometryReader { geo in
                    Color.clear
                        .onAppear {
                            metrics.contentHeight = geo.size.height
                            performInitialScrollIfNeeded(proxy)
                        }
                        .onChange(of: geo.size.height) { oldHeight, newHeight in
                            metrics.contentHeight = newHeight
                            if metrics.needsInitialScroll {
                                performInitialScrollIfNeeded(proxy)
                                return
                            }
                            // 仅在生成/运行期间（isBusy）自动跟随滚底；静态阅读时展开/折叠卡片绝不抢夺 ScrollView 控制权，防止动画冲突卡死
                            guard isBusy, !userScrolledUp && !isUserDragging else { return }
                            if metrics.isOverflowing && newHeight > oldHeight + 0.5 {
                                // 1. 流式输出增长或回复完成帧挂载底部按钮栏/统计栏且总高已超出全屏视口：
                                // 仅在软键盘已收起时跟随到底部；若发送瞬间键盘尚未收起，交由视口展开完成回调对齐，避免先瞬移到半屏再跌落回全屏的闪烁
                                if !metrics.isKeyboardElevated {
                                    proxy.scrollTo(bottomID, anchor: .bottom)
                                }
                            } else if newHeight < oldHeight - 20 {
                                // 2. 思考框自动收纳导致高度骤降：在折叠排版完成后校正视口，防止画面悬空停在底部空白页
                                let overflowing = metrics.isOverflowing
                                let firstID = convo.messages.first?.id
                                DispatchQueue.main.async {
                                    guard !userScrolledUp && !isUserDragging else { return }
                                    if overflowing {
                                        proxy.scrollTo(bottomID, anchor: .bottom)
                                    } else if let firstID {
                                        proxy.scrollTo(firstID, anchor: .top)
                                        atBottom = true
                                    }
                                }
                            }
                        }
                })
            }
            .background(GeometryReader { geo in
                Color.clear
                    .onAppear {
                        metrics.viewportHeight = geo.size.height
                        metrics.keyboardOverlap = keyboardOverlap
                        performInitialScrollIfNeeded(proxy)
                    }
                    .onChange(of: geo.size.height) { oldHeight, newHeight in
                        metrics.viewportHeight = newHeight
                        metrics.keyboardOverlap = keyboardOverlap
                        if metrics.needsInitialScroll {
                            performInitialScrollIfNeeded(proxy)
                            return
                        }
                        // 软键盘收起使视口恢复全屏后，若处于底部跟随态且总高已超出全屏视口，按全屏尺寸一次对齐到底部
                        if newHeight > oldHeight + 1,
                           keyboardOverlap <= 1,
                           !userScrolledUp,
                           !isUserDragging,
                           metrics.isOverflowing {
                            proxy.scrollTo(bottomID, anchor: .bottom)
                        }
                    }
            })
            .onChange(of: keyboardOverlap) { _, newOverlap in
                metrics.keyboardOverlap = newOverlap
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { value in
                        if !isUserDragging { isUserDragging = true }
                        if value.translation.height > 6 && !userScrolledUp {
                            userScrolledUp = true
                        } else if !isBusy && value.translation.height < -24 && atBottom && userScrolledUp {
                            userScrolledUp = false
                        }
                    }
                    .onEnded { value in
                        isUserDragging = false
                        if !isBusy && value.translation.height < 0 && atBottom && userScrolledUp {
                            userScrolledUp = false
                        }
                    }
            )
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.bg)
            .onChange(of: convo.messages.count) { _, _ in
                // 发送新消息时若原本在底部，仅重置手势状态；不抢跑调用 scrollToBottom（交由新气泡排版后的高度增长自然驱动，消除发送瞬间闪烁）
                if atBottom {
                    userScrolledUp = false
                }
            }
            .onChange(of: isBusy) { wasBusy, busy in
                if busy && atBottom {
                    userScrolledUp = false
                } else if wasBusy && !busy, !userScrolledUp && !isUserDragging {
                    // 回复完成瞬间，actionBar 与 statsFooter 挂载导致内容增高，此时 isBusy 已为 false
                    // 会跳过高度监听，因此等本帧排版完成后补一次对齐底部，完整露出按钮与运行统计行
                    DispatchQueue.main.async {
                        guard !userScrolledUp && !isUserDragging,
                              !metrics.isKeyboardElevated,
                              metrics.isOverflowing else { return }
                        proxy.scrollTo(bottomID, anchor: .bottom)
                    }
                }
            }
            .onChange(of: chat.activeID) { _, _ in
                userScrolledUp = false
                atBottom = true
                metrics.contentHeight = 0
                metrics.needsInitialScroll = true
                warmupCurrentConversation(convo)
                performInitialScrollIfNeeded(proxy)
            }
            .onAppear {
                userScrolledUp = false
                atBottom = true
                metrics.needsInitialScroll = true
                warmupCurrentConversation(convo)
                performInitialScrollIfNeeded(proxy)
            }
            .overlay(alignment: .bottom) {
                if (!atBottom && !isBusy) || userScrolledUp {
                    scrollPill(proxy)
                }
            }
        }
    }

    private func performInitialScrollIfNeeded(_ proxy: ScrollViewProxy) {
        guard metrics.needsInitialScroll, metrics.viewportHeight > 0, metrics.contentHeight > 0 else { return }
        metrics.needsInitialScroll = false
        userScrolledUp = false
        if metrics.isOverflowing {
            scrollToBottom(proxy, animated: false)
            DispatchQueue.main.async {
                guard !userScrolledUp && !isUserDragging else { return }
                scrollToBottom(proxy, animated: false)
            }
        } else {
            atBottom = true
        }
    }

    private func warmupCurrentConversation(_ convo: Conversation) {
        let texts = convo.messages.compactMap { m -> String? in
            guard m.role == .assistant, !m.answer.isEmpty else { return nil }
            return m.answer
        }
        MarkdownBlockCache.warmup(texts: texts)
    }

    @ViewBuilder private func row(_ message: Message) -> some View {
        let isStreamingRow = message.id == chat.streamingMessageID
        let isLastAssistant = message.role == .assistant &&
            (conversation.map { chat.isLastAssistantMessage(message.id, in: $0) } ?? false)
        let isSpeakingThisMessage = chat.speech?.isSpeaking == true && chat.speech?.speakingMessageID == message.id
        MessageRowItem(
            message: message,
            isStreamingRow: isStreamingRow,
            displayMode: displayMode,
            thinkSeconds: completedThinkSeconds(message),
            onEdit: { beginEdit(message) },
            onCopy: { Clipboard.copy(message.answer); chat.showToast(Toast("Copied")) },
            onRegenerate: { requestRegenerate(message) },
            isLastAssistant: isLastAssistant,
            isSpeakingThisMessage: isSpeakingThisMessage,
            onSpeak: chat.speech.map { speech in
                { speech.toggleSpeakMessage(text: message.answer, messageID: message.id) }
            },
            agentRuns: agentRuns,
            onShowRunTrace: { showingAgentTrace = true },
            attachmentLoader: { await chat.attachmentData($0) },
            workflowStore: chat.workflowStore,
            activeID: chat.activeID,
            chat: chat
        )
        .equatable()
    }

    /// One-tap regenerate for the newest assistant turn; confirm first when regenerating an earlier one
    /// (it silently drops every turn after it — DESIGN §4, no unrecoverable surprise).
    private func requestRegenerate(_ message: Message) {
        guard !isBusy, let convo = conversation else { return }
        if chat.isLastAssistantMessage(message.id, in: convo) {
            chat.regenerate(assistantMessageID: message.id)
        } else {
            regenTarget = message
        }
    }

    /// A completed turn's thinking time — the persisted wall-clock when we have it, else estimated from
    /// stats (older records that predate `thinkingSeconds`).
    private func completedThinkSeconds(_ message: Message) -> Double? {
        if let s = message.thinkingSeconds, s > 0 { return s }
        guard let reasoning = message.reasoning, !reasoning.isEmpty,
              let tps = message.stats?.tokensPerSecond, tps > 0 else { return nil }
        return Double(max(1, reasoning.count / 4)) / tps
    }

    // MARK: Scroll-to-bottom pill

    private func scrollPill(_ proxy: ScrollViewProxy) -> some View {
        Button {
            atBottom = true
            userScrolledUp = false
            scrollToBottom(proxy)
        } label: {
            Label(isBusy ? "New" : "Latest", systemImage: "chevron.down")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
                .padding(.horizontal, Theme.Space.md).padding(.vertical, Theme.Space.xs)
                .background(Theme.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.hairline))
                .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .padding(.bottom, Theme.Space.md)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .accessibilityLabel("Scroll to latest")
    }

    /// Resign whatever is first responder (the composer field) — SwiftUI has no global "dismiss keyboard",
    /// and threading a FocusState binding up from the composer for one tap isn't worth the coupling.
    static func dismissKeyboard() {
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool = true) {
        if animated && !Motion.reduce {
            withAnimation(Motion.canvas) { proxy.scrollTo(bottomID, anchor: .bottom) }
        } else {
            proxy.scrollTo(bottomID, anchor: .bottom)
        }
        atBottom = true
        userScrolledUp = false
    }

    // MARK: Edit & resend

    private func beginEdit(_ message: Message) {
        guard !isBusy else { return }
        editText = message.answer
        editing = message
    }

    private func editSheet(_ message: Message) -> some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Editing your message resends it and regenerates the reply.")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
                TextEditor(text: $editText)
                    .font(.body)
                    .foregroundStyle(Theme.textPrimary)
                    .frame(minHeight: 140)
                    .padding(Theme.Space.sm)
                    .background(Theme.surface2, in: RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous))
                Spacer()
            }
            .padding(Theme.Space.lg)
            .background(Theme.bg)
            .navigationTitle("Edit message")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { editing = nil } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Resend") {
                        chat.editAndResend(userMessageID: message.id, newText: editText)
                        editing = nil
                    }
                    .disabled(editText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 280)
        #endif
    }
}

/// The single live assistant row — the ONLY view that observes the per-token `streaming` state, so the
/// rest of the thread stays put while it types. Reasoning is throttled to the same ~50 ms gate the
/// answer uses.
private struct StreamingRow: View {
    let chat: ChatStore
    let displayMode: ThinkingDisplayMode

    var body: some View {
        Group {
            if let s = chat.streaming {
                let modelName = s.generatedBy?.displayName ?? chat.activeModel?.model.displayName ?? "Model"
                if s.phase == .warming && !s.hasAnyContent {
                    VStack(alignment: .leading, spacing: Theme.Space.xs) {
                        WarmingShimmer()
                        if let note = s.warmingNote {
                            Text(note).font(.caption).foregroundStyle(Theme.textTertiary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    VStack(alignment: .leading, spacing: Theme.Space.xs) {
                        AssistantView(
                            reasoning: s.reasoning,
                            answer: s.answer,
                            disclosurePhase: s.phase == .thinking ? .thinking
                                : .answered(seconds: s.thinkingDuration),
                            displayMode: displayMode,
                            isStreaming: true,
                            stats: nil,
                            modelName: modelName,
                            toolRuns: s.toolActivity,
                            highFrameRateStreaming: chat.isOnlineActive)
                        if let note = s.warmingNote {
                            HStack(spacing: Theme.Space.xs) {
                                ProgressView().controlSize(.small)
                                Text(note)
                            }
                            .font(.caption)
                            .foregroundStyle(Theme.textTertiary)
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
            }
        }
    }
}

/// Isolated container for AgentRunPanel so observing `store.presentation` does not invalidate the entire ChatThreadView
private struct AgentRunPanelRow: View {
    let store: AgentRunStore
    let conversationID: UUID
    var onRetry: (() -> Void)? = nil

    var body: some View {
        let isVisible = store.presentation(for: conversationID)?.needsBannerPanel == true
        Group {
            if let run = store.presentation(for: conversationID), run.needsBannerPanel {
                AgentRunPanel(store: store, conversationID: conversationID, onRetry: onRetry)
                    .id("agent-run-\(run.runID.description)")
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)),
                        removal: .opacity
                    ))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.82), value: isVisible)
    }
}

/// Equatable message row to eliminate unnecessary re-renders of history cards during scrolling
private struct MessageRowItem: View, Equatable {
    let message: Message
    let isStreamingRow: Bool
    let displayMode: ThinkingDisplayMode
    let thinkSeconds: Double?
    let onEdit: (() -> Void)?
    let onCopy: () -> Void
    let onRegenerate: (() -> Void)?
    let isLastAssistant: Bool
    let isSpeakingThisMessage: Bool
    let onSpeak: (() -> Void)?
    let agentRuns: AgentRunStore?
    let onShowRunTrace: () -> Void
    let attachmentLoader: (ImageRef) async -> Data?
    let workflowStore: WorkflowStore?
    let activeID: UUID?
    let chat: ChatStore

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.message.id == rhs.message.id &&
        lhs.message.answer == rhs.message.answer &&
        lhs.message.reasoning == rhs.message.reasoning &&
        lhs.isStreamingRow == rhs.isStreamingRow &&
        lhs.displayMode == rhs.displayMode &&
        lhs.thinkSeconds == rhs.thinkSeconds &&
        lhs.message.stats == rhs.message.stats &&
        lhs.message.emptyOutcome == rhs.message.emptyOutcome &&
        lhs.message.toolRuns == rhs.message.toolRuns &&
        lhs.isLastAssistant == rhs.isLastAssistant &&
        lhs.isSpeakingThisMessage == rhs.isSpeakingThisMessage
    }

    var body: some View {
        if message.role == .user {
            VStack(alignment: .trailing, spacing: Theme.Space.xs) {
                UserBubble(message: message,
                           onEdit: onEdit,
                           onCopy: onCopy,
                           attachmentLoader: attachmentLoader)
                if let workflow = message.workflowRecord {
                    NavigationLink {
                        WorkflowSummaryPage(
                            store: workflowStore,
                            conversationID: workflow.conversationID ?? activeID
                        )
                    } label: {
                        WorkflowMessageRow(record: workflow)
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: 360, alignment: .trailing)
                }
            }
        } else if isStreamingRow {
            StreamingRow(chat: chat, displayMode: displayMode)
        } else {
            let showTrace: Bool = {
                guard isLastAssistant,
                      let convoID = activeID,
                      let run = agentRuns?.presentation(for: convoID),
                      run.hasTraceSteps,
                      agentRuns?.assistantMessageID(for: convoID) == message.id else {
                    return false
                }
                return true
            }()
            let suppressFailedRow: Bool = {
                guard isLastAssistant,
                      message.emptyOutcome == .failed,
                      let convoID = activeID,
                      let run = agentRuns?.presentation(for: convoID),
                      run.state == .failed,
                      agentRuns?.assistantMessageID(for: convoID) == message.id else {
                    return false
                }
                return true
            }()
            AssistantView(
                reasoning: message.reasoning ?? "",
                answer: message.answer,
                disclosurePhase: .answered(seconds: thinkSeconds),
                displayMode: displayMode,
                isStreaming: false,
                stats: message.stats,
                modelName: message.generatedBy?.displayName ?? "Model",
                toolRuns: message.toolRuns ?? [],
                emptyOutcome: suppressFailedRow ? nil : message.emptyOutcome,
                onCopy: onCopy,
                onRegenerate: onRegenerate,
                onShowRunTrace: showTrace ? onShowRunTrace : nil,
                isSpeakingThisMessage: isSpeakingThisMessage,
                onSpeak: onSpeak,
                onSelectElicitation: isLastAssistant ? { query in chat.send(query) } : nil)
        }
    }
}

/// Visual divider rendered below the message where `/clear` truncated model context,
/// with an inline close button to undo the clear and restore prior context.
private struct ContextClearDivider: View {
    let onRestore: () -> Void

    var body: some View {
        HStack(spacing: Theme.Space.sm) {
            Rectangle()
                .fill(Theme.hairline)
                .frame(height: 1)

            HStack(spacing: 6) {
                Image(systemName: "eraser")
                    .font(.caption)
                Text("清空上下文")
                    .font(.caption)
                Button(action: onRestore) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .padding(4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("撤销清空上下文")
            }
            .foregroundStyle(Theme.textSecondary)
            .fixedSize()

            Rectangle()
                .fill(Theme.hairline)
                .frame(height: 1)
        }
        .padding(.vertical, Theme.Space.xs)
    }
}
