// SPDX-License-Identifier: MIT

import SwiftUI
import AppUI

/// Full-screen real-time voice conversation view styled with mobileLLM's ink-wash palette (水墨).
/// Pushed natively onto `NavigationStack` like `ChatDetailView` so interactive pop swipe-back
/// and tab-bar hiding behave identically to the chat thread.
public struct VoiceChatView: View {
    @Bindable var container: AppContainer
    var onOpenModels: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isVisible = false
    @State private var showModelSwitcher = false
    @State private var showToolPicker = false
    @State private var showToolsSheet = false
    @State private var showSkillPicker = false
    @State private var showSkillsManage = false
    @State private var showBargeInSettings = false
    @State private var showAvatarManager = false
    @State private var isSubtitleExpanded = false
    @State private var subtitleUserScrolledUp = false
    @State private var subtitleAtBottom = true
    @State private var isSubtitleDragging = false
    @State private var subtitleMatchCursor = 0
    @State private var lastAutoScrolledLine: Int? = nil
    @State private var subtitleContentHeight: CGFloat = 0
    @State private var subtitleViewportHeight: CGFloat = 0
    @State private var didCopySubtitle = false
    @State private var copyResetTask: Task<Void, Never>? = nil
    @State private var showAvatarControls = true
    @State private var avatarControlsHideTask: Task<Void, Never>? = nil

    private var hasPresentedSheet: Bool {
        showModelSwitcher
            || showToolPicker
            || showToolsSheet
            || showSkillPicker
            || showSkillsManage
            || showBargeInSettings
            || showAvatarManager
    }

    private var isAvatarControlsVisible: Bool {
        container.settings.avatarPresentationMode != .avatar || hasPresentedSheet || showAvatarControls
    }

    public init(container: AppContainer, onOpenModels: @escaping () -> Void) {
        self.container = container
        self.onOpenModels = onOpenModels
    }

    private var session: VoiceChatSession { container.voiceChat }
    private var chat: ChatStore { container.chat }

    private var thinkingCapable: Bool {
        chat.isOnlineActive || (chat.activeModel?.model.architecture.thinkingCapable ?? true)
    }

    private var isImmersiveRemoteStage: Bool {
        container.settings.avatarPresentationMode == .avatar
            && container.settings.avatarEngineKind == .remoteStream
    }

    public var body: some View {
        let isAvatarMode = container.settings.avatarPresentationMode == .avatar
        let showingExpandedSubtitle = !isAvatarMode
            && isSubtitleExpanded
            && container.settings.showVoiceSubtitles
            && subtitleSource != .none

        return ZStack {
            // Adaptive ink-wash background: warm rice-paper (light) / wet ink night (dark).
            Theme.bg
                .ignoresSafeArea()

            if isAvatarMode {
                avatarCompanionLayout
            } else {
                RadialGradient(
                    colors: [Theme.surface.opacity(0.45), .clear],
                    center: .center,
                    startRadius: 20,
                    endRadius: 340
                )
                .ignoresSafeArea()

                orbMainLayout(showingExpandedSubtitle: showingExpandedSubtitle)
                    .onChange(of: subtitleSource) { _, newSource in
                        if newSource == .none {
                            isSubtitleExpanded = false
                            subtitleUserScrolledUp = false
                            subtitleAtBottom = true
                            subtitleMatchCursor = 0
                            lastAutoScrolledLine = nil
                            subtitleContentHeight = 0
                            subtitleViewportHeight = 0
                        }
                    }
            }
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(isImmersiveRemoteStage ? .hidden : .automatic, for: .navigationBar)
        .toolbar(isAvatarMode && !isAvatarControlsVisible ? .hidden : .visible, for: .navigationBar)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: isAvatarControlsVisible)
        .toolbar(.hidden, for: .tabBar)
        #endif
        .toolbar {
            ToolbarItem(placement: .principal) { modelHeader }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    withAnimation(Motion.spring) {
                        container.settings.avatarPresentationMode =
                            container.settings.avatarPresentationMode == .avatar ? .orb : .avatar
                    }
                } label: {
                    Image(
                        systemName: container.settings.avatarPresentationMode == .avatar
                            ? "circle.hexagongrid"
                            : "person.crop.rectangle"
                    )
                }
                .accessibilityLabel(
                    container.settings.avatarPresentationMode == .avatar
                        ? "Switch to voice orb"
                        : "Switch to digital human avatar"
                )
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    renewAvatarControlsIfNeeded()
                    if session.isActive {
                        session.stop()
                    }
                    _ = chat.newConversation()
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .accessibilityLabel("New voice conversation")
            }
            ToolbarItem(placement: .primaryAction) { optionsMenu }
        }
        .onAppear {
            isVisible = true
            session.isScreenVisible = true
            if container.settings.avatarPresentationMode == .avatar {
                scheduleAvatarControlsAutoHide(after: session.isActive ? 1.0 : 3.0)
            }
        }
        .onDisappear {
            isVisible = false
            session.isScreenVisible = false
            copyResetTask?.cancel()
            copyResetTask = nil
            avatarControlsHideTask?.cancel()
            avatarControlsHideTask = nil
            showAvatarControls = true
        }
        .onChange(of: session.isActive) { _, active in
            guard container.settings.avatarPresentationMode == .avatar else { return }
            if active {
                hideAvatarControls()
            }
        }
        .onChange(of: container.settings.avatarPresentationMode) { _, mode in
            if mode == .avatar {
                revealAvatarControls(autoHideAfter: 3.0)
            } else {
                avatarControlsHideTask?.cancel()
                avatarControlsHideTask = nil
                showAvatarControls = true
            }
        }
        .onChange(of: hasPresentedSheet) { _, presented in
            if presented {
                avatarControlsHideTask?.cancel()
                avatarControlsHideTask = nil
            } else if container.settings.avatarPresentationMode == .avatar {
                scheduleAvatarControlsAutoHide(after: 3.5)
            }
        }
        .sheet(isPresented: $showModelSwitcher) {
            ModelSwitcherSheet(container: container, onOpenModels: onOpenModels)
        }
        .sheet(isPresented: $showToolPicker) {
            NavigationStack {
                QuickToolsPickerSheet(
                    chat: chat,
                    settings: container.settings,
                    toolEventStore: container.toolEventStore,
                    toolLocationProvider: container.toolLocationProvider,
                    toolShortcutExecutor: container.toolShortcutExecutor,
                    onOpenToolSettings: { showToolsSheet = true },
                    onDone: { showToolPicker = false }
                )
            }
            #if os(iOS)
                .presentationDetents([.medium, .large])
            #else
                .frame(minWidth: 420, minHeight: 460)
            #endif
        }
        .sheet(isPresented: $showToolsSheet) {
            NavigationStack {
                ToolsView(
                    settings: container.settings,
                    eventStore: container.toolEventStore,
                    locationProvider: container.toolLocationProvider,
                    shortcutExecutor: container.toolShortcutExecutor
                )
                #if os(macOS)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showToolsSheet = false }
                    }
                }
                #endif
            }
        }
        .sheet(isPresented: $showSkillPicker) {
            NavigationStack {
                QuickSkillsPickerSheet(
                    chat: chat,
                    onManageSkills: { showSkillsManage = true },
                    onDone: { showSkillPicker = false }
                )
            }
            #if os(iOS)
                .presentationDetents([.medium, .large])
            #else
                .frame(minWidth: 420, minHeight: 440)
            #endif
        }
        .sheet(isPresented: $showSkillsManage) {
            if let store = chat.skillStore {
                NavigationStack { SkillsView(store: store) }
                #if os(macOS)
                    .frame(minWidth: 520, minHeight: 560)
                #endif
            }
        }
        .sheet(isPresented: $showBargeInSettings) {
            NavigationStack {
                VoiceBargeInSettingsSheet(
                    settings: container.settings,
                    onChanged: { session.refreshBargeInSettings() }
                )
            }
            #if os(iOS)
            .presentationDetents([.medium])
            #else
            .frame(minWidth: 380, minHeight: 320)
            #endif
        }
        .sheet(isPresented: $showAvatarManager) {
            NavigationStack {
                AvatarManageSheet(container: container)
            }
            #if os(iOS)
            .presentationDetents([.medium, .large])
            #else
            .frame(minWidth: 520, minHeight: 580)
            #endif
        }
    }

    // MARK: - Toolbar Controls

    private var modelHeader: some View {
        Button { showModelSwitcher = true } label: {
            HStack(spacing: 4) {
                Circle().fill(chat.hasModel ? Theme.fitGreen : Theme.fitGray).frame(width: 6, height: 6)
                Text(chat.activeModelLabel)
                    .font(.caption.weight(.medium)).foregroundStyle(Theme.textSecondary)
                Image(systemName: "chevron.down").font(.caption2).foregroundStyle(Theme.textTertiary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Active model")
        .accessibilityValue(chat.activeModel?.subtitle ?? "No model loaded")
        .accessibilityHint("Switch model")
    }

    private var optionsMenu: some View {
        let capabilitiesActive = chat.toolsEnabled
            || (thinkingCapable && chat.composerThinkingEnabled)
            || !chat.activeSkills.isEmpty

        return Menu {
            if thinkingCapable {
                Toggle(isOn: Binding(
                    get: { chat.composerThinkingEnabled },
                    set: {
                        chat.composerThinkingEnabled = $0
                        renewAvatarControlsIfNeeded()
                    }
                )) {
                    Label("Thinking", systemImage: "brain")
                }
            }

            Button {
                showToolPicker = true
            } label: {
                Label("Tools", systemImage: "wrench.and.screwdriver")
            }

            if chat.skillStore != nil {
                Button {
                    showSkillPicker = true
                } label: {
                    let count = chat.activeSkills.count
                    Label(count > 0 ? "Skills (\(count))" : "Skills", systemImage: "sparkles")
                }
            }

            Divider()

            Toggle(isOn: Binding(
                get: { container.settings.avatarPresentationMode == .avatar },
                set: { useAvatar in
                    withAnimation(Motion.spring) {
                        container.settings.avatarPresentationMode = useAvatar ? .avatar : .orb
                    }
                }
            )) {
                Label("Avatar Mode", systemImage: "person.crop.rectangle")
            }

            Button {
                showAvatarManager = true
            } label: {
                Label("Manage Avatars…", systemImage: "face.smiling")
            }

            Divider()

            Button {
                showBargeInSettings = true
            } label: {
                Label(bargeInMenuLabel, systemImage: "hand.raised")
            }

            if container.settings.showVoiceSubtitles {
                Toggle(isOn: Binding(
                    get: { container.settings.autoFollowVoiceSubtitles },
                    set: { newValue in
                        withAnimation(Motion.spring) {
                            container.settings.autoFollowVoiceSubtitles = newValue
                            if newValue {
                                subtitleUserScrolledUp = false
                            }
                        }
                        renewAvatarControlsIfNeeded()
                    }
                )) {
                    Label("Auto-Follow", systemImage: "arrow.down.to.line")
                }
            }

            Menu {
                ForEach(Composer.dictationLanguages, id: \.label) { lang in
                    Button {
                        chat.dictationLocale = lang.id
                        renewAvatarControlsIfNeeded()
                    } label: {
                        if chat.dictationLocale == lang.id {
                            Label(lang.label, systemImage: "checkmark")
                        } else {
                            Text(lang.label)
                        }
                    }
                }
            } label: {
                Label("Language", systemImage: "globe")
            }
        } label: {
            Image(systemName: capabilitiesActive ? "slider.horizontal.3" : "ellipsis.circle")
                .foregroundStyle(capabilitiesActive ? Theme.accent : Theme.textSecondary)
        }
        .accessibilityLabel("Voice call options")
    }

    private var bargeInMenuLabel: String {
        switch container.settings.voiceBargeInMode {
        case .free:
            return "Barge-in: Free"
        case .keyword:
            let keywords = container.settings.parsedVoiceBargeInKeywords
            if keywords.isEmpty {
                return "Barge-in: Manual"
            }
            return "Barge-in: Keyword (\(keywords.count))"
        }
    }

    // MARK: - Active Skill Chips

    private var activeSkillChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.xs) {
                ForEach(chat.activeSkills) { skill in
                    HStack(spacing: Theme.Space.xs) {
                        Text(skill.emoji).font(.caption).accessibilityHidden(true)
                        Text(skill.name)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Theme.accent)
                            .lineLimit(1)
                        Button {
                            chat.removeActiveSkill(skill.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(Theme.accent, Theme.accentSoft)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Deactivate \(skill.name)")
                    }
                    .padding(.leading, Theme.Space.sm)
                    .padding(.trailing, Theme.Space.xs)
                    .padding(.vertical, Theme.Space.xs)
                    .background(Theme.accentSoft, in: Capsule())
                }
            }
        }
    }

    // MARK: - Status, Tool Capsules & Live Subtitles

    private enum SubtitleSource: Equatable {
        case none
        case userListening
        case assistantThinking
        case assistantSpeaking
        case assistantPreviousTurn
    }

    private func statusAndSubtitleSection(expanded: Bool) -> some View {
        VStack(spacing: Theme.Space.md) {
            if let latestTool = session.activeToolRuns.last {
                toolActivityPill(latestTool)
            }

            if subtitleSource != .none && container.settings.showVoiceSubtitles {
                streamingSubtitleCard(expanded: expanded)
                    .frame(maxHeight: expanded ? .infinity : nil)
            }

            Text(statusHintText)
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.textTertiary)
                .multilineTextAlignment(.center)
        }
        .frame(minHeight: 90)
    }

    private func toolActivityPill(_ tool: ToolRun) -> some View {
        HStack(spacing: 6) {
            if tool.result == nil {
                ProgressView()
                    .controlSize(.mini)
                    .tint(Theme.accent)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(Theme.fitGreen)
            }
            Text(tool.name)
                .font(.caption.monospaced())
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Theme.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
    }

    private func streamingSubtitleCard(expanded: Bool) -> some View {
        let spokenSentence = activeSpokenSentence.trimmingCharacters(in: .whitespacesAndNewlines)
        let isFollowingSpokenAudio = (subtitleSource == .assistantSpeaking)
            && container.settings.autoFollowVoiceSubtitles
        let isFocusedSpokenMode = !expanded
            && isFollowingSpokenAudio
            && !spokenSentence.isEmpty
        let displayedText = isFocusedSpokenMode ? spokenSentence : subtitleText
        let lines = displayedText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let parseMarkdown = (subtitleSource != .userListening && !isFocusedSpokenMode)
        let progress: VoiceSubtitleProgressResult
        if isFocusedSpokenMode {
            progress = VoiceSubtitleProgressResult(
                emphases: Array(repeating: .active, count: lines.count),
                activeLineRange: lines.isEmpty ? nil : 0...(lines.count - 1),
                matchedStartOffset: nil
            )
        } else if isFollowingSpokenAudio && !spokenSentence.isEmpty {
            progress = VoiceSubtitleProgress.match(
                lines: lines,
                spokenSentence: spokenSentence,
                searchFrom: subtitleMatchCursor
            )
        } else {
            progress = VoiceSubtitleProgressResult(
                emphases: Array(repeating: .normal, count: lines.count),
                activeLineRange: nil,
                matchedStartOffset: nil
            )
        }
        let totalContentHeight = subtitleContentHeight + 10
        let collapsedSubtitleHeight: CGFloat? = subtitleContentHeight > 0
            ? min(max(totalContentHeight, 28), 116)
            : nil
        let focusedSpokenTransitionID = isFocusedSpokenMode ? "focused-\(spokenSentence)" : "stream"
        let subtitleSwapAnimation: Animation? = reduceMotion ? nil : .easeOut(duration: 0.22)
        let isSubtitleOverflowing = subtitleViewportHeight > 0
            && totalContentHeight > subtitleViewportHeight + 2
        let shouldAutoScrollCurrent = !subtitleUserScrolledUp && !isSubtitleDragging

        return ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Theme.Space.xs) {
                    Circle()
                        .fill(subtitleBadgeColor)
                        .frame(width: 6, height: 6)
                    Text(subtitleBadgeTitle)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.textTertiary)

                    Spacer()

                    Button {
                        copySubtitleText()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: didCopySubtitle ? "checkmark" : "doc.on.doc")
                            if didCopySubtitle {
                                Text("已复制")
                            }
                        }
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(didCopySubtitle ? Theme.fitGreen : Theme.textTertiary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("复制字幕")

                    Button {
                        withAnimation(Motion.spring) {
                            isSubtitleExpanded.toggle()
                        }
                    } label: {
                        Image(
                            systemName: expanded
                                ? "arrow.down.right.and.arrow.up.left"
                                : "arrow.up.left.and.arrow.down.right"
                        )
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Theme.textTertiary)
                        .padding(4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(expanded ? "收起字幕" : "展开字幕")
                }
                .padding(.bottom, 2)

                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                            VoiceSubtitleLineRow(
                                text: line.isEmpty ? " " : line,
                                parseMarkdown: parseMarkdown,
                                emphasis: progress.emphases.indices.contains(index) ? progress.emphases[index] : .normal,
                                reduceMotion: reduceMotion
                            )
                            .equatable()
                            .id("voice-subtitle-line-\(index)")
                        }
                        Color.clear
                            .frame(height: 1)
                            .id("voice-subtitle-bottom")
                            .onAppear { subtitleAtBottom = true }
                            .onDisappear { subtitleAtBottom = false }
                    }
                    .id(focusedSpokenTransitionID)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .asymmetric(
                                insertion: .opacity.combined(with: .offset(y: 6)),
                                removal: .opacity.combined(with: .offset(y: -4))
                            )
                    )
                    .background(
                        GeometryReader { geo in
                            Color.clear
                                .onAppear {
                                    let h = geo.size.height
                                    if abs(subtitleContentHeight - h) > 0.5 {
                                        subtitleContentHeight = h
                                    }
                                }
                                .onChange(of: geo.size.height) { _, newHeight in
                                    if abs(subtitleContentHeight - newHeight) > 0.5 {
                                        subtitleContentHeight = newHeight
                                    }
                                }
                        }
                    )
                }
                .id(subtitleScrollScope(focusedSpoken: isFocusedSpokenMode))
                .contentMargins(.top, 10, for: .scrollContent)
                .scrollBounceBehavior(.basedOnSize)
                .frame(
                    minHeight: expanded ? 180 : collapsedSubtitleHeight,
                    maxHeight: expanded ? .infinity : (collapsedSubtitleHeight ?? 116)
                )
                .clipped()
                .animation(subtitleSwapAnimation, value: focusedSpokenTransitionID)
                .animation(isFocusedSpokenMode ? subtitleSwapAnimation : nil, value: collapsedSubtitleHeight)
                .background(
                    GeometryReader { geo in
                        Color.clear
                            .onAppear {
                                let h = geo.size.height
                                if abs(subtitleViewportHeight - h) > 0.5 {
                                    subtitleViewportHeight = h
                                }
                            }
                            .onChange(of: geo.size.height) { _, newHeight in
                                if abs(subtitleViewportHeight - newHeight) > 0.5 {
                                    subtitleViewportHeight = newHeight
                                }
                            }
                    }
                )
                .scrollIndicators(.hidden)
                .mask(
                    VStack(spacing: 0) {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black.opacity(0.45), location: 0.45),
                                .init(color: .black, location: 1),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 18)
                        Rectangle().fill(.black)
                    }
                )
                .simultaneousGesture(
                    DragGesture(minimumDistance: 6)
                        .onChanged { value in
                            if !isSubtitleDragging { isSubtitleDragging = true }
                            guard !isFocusedSpokenMode, isSubtitleOverflowing else { return }
                            if isFollowingSpokenAudio {
                                if abs(value.translation.height) > 10 && !subtitleUserScrolledUp {
                                    subtitleUserScrolledUp = true
                                }
                            } else if value.translation.height > 6 && !subtitleUserScrolledUp {
                                subtitleUserScrolledUp = true
                            } else if value.translation.height < -16 && subtitleAtBottom && subtitleUserScrolledUp {
                                subtitleUserScrolledUp = false
                            }
                        }
                        .onEnded { value in
                            isSubtitleDragging = false
                            if !isFollowingSpokenAudio && value.translation.height < 0 && subtitleAtBottom && subtitleUserScrolledUp {
                                subtitleUserScrolledUp = false
                            }
                        }
                )
                .onChange(of: isSubtitleOverflowing) { _, overflowing in
                    if !overflowing && subtitleUserScrolledUp {
                        subtitleUserScrolledUp = false
                    }
                }
                .onAppear {
                    if isFocusedSpokenMode {
                        lastAutoScrolledLine = 0
                        proxy.scrollTo("voice-subtitle-line-0", anchor: .top)
                    } else if isFollowingSpokenAudio {
                        if let activeRange = progress.activeLineRange {
                            lastAutoScrolledLine = activeRange.lowerBound
                            proxy.scrollTo("voice-subtitle-line-\(activeRange.lowerBound)", anchor: .top)
                        }
                    } else {
                        proxy.scrollTo("voice-subtitle-bottom", anchor: .bottom)
                    }
                }
                .onChange(of: subtitleText) { _, _ in
                    guard shouldAutoScrollCurrent, !isFocusedSpokenMode else { return }
                    if isFollowingSpokenAudio {
                        guard let activeRange = progress.activeLineRange else { return }
                        if lastAutoScrolledLine != activeRange.lowerBound {
                            lastAutoScrolledLine = activeRange.lowerBound
                            withAnimation(.easeOut(duration: 0.14)) {
                                proxy.scrollTo("voice-subtitle-line-\(activeRange.lowerBound)", anchor: .top)
                            }
                        }
                    } else if isSubtitleOverflowing {
                        withAnimation(.easeOut(duration: 0.10)) {
                            proxy.scrollTo("voice-subtitle-bottom", anchor: .bottom)
                        }
                    }
                }
                .onChange(of: subtitleContentHeight) { _, _ in
                    guard shouldAutoScrollCurrent,
                          !isFocusedSpokenMode,
                          !isFollowingSpokenAudio,
                          isSubtitleOverflowing
                    else { return }
                    proxy.scrollTo("voice-subtitle-bottom", anchor: .bottom)
                }
                .onChange(of: spokenSentence) { _, _ in
                    guard isFollowingSpokenAudio else { return }
                    if isFocusedSpokenMode {
                        subtitleUserScrolledUp = false
                        lastAutoScrolledLine = 0
                        withAnimation(.easeOut(duration: 0.14)) {
                            proxy.scrollTo("voice-subtitle-line-0", anchor: .top)
                        }
                        return
                    }
                    if let start = progress.matchedStartOffset, start != subtitleMatchCursor {
                        subtitleMatchCursor = start
                    }
                    guard shouldAutoScrollCurrent,
                          let activeRange = progress.activeLineRange
                    else { return }
                    lastAutoScrolledLine = activeRange.lowerBound
                    withAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo("voice-subtitle-line-\(activeRange.lowerBound)", anchor: .top)
                    }
                }
                .onChange(of: subtitleSource) { oldSource, newSource in
                    if (oldSource == .userListening) != (newSource == .userListening) {
                        subtitleContentHeight = 0
                        subtitleViewportHeight = 0
                    }
                    if newSource == .none {
                        return
                    }
                    if oldSource == .assistantSpeaking && newSource == .assistantPreviousTurn {
                        if container.settings.autoFollowVoiceSubtitles {
                            subtitleUserScrolledUp = false
                        }
                        subtitleMatchCursor = 0
                        lastAutoScrolledLine = nil
                    } else if newSource == .assistantSpeaking && container.settings.autoFollowVoiceSubtitles {
                        subtitleUserScrolledUp = false
                        if isFocusedSpokenMode {
                            subtitleMatchCursor = 0
                            lastAutoScrolledLine = 0
                            proxy.scrollTo("voice-subtitle-line-0", anchor: .top)
                        } else if let activeRange = progress.activeLineRange {
                            subtitleMatchCursor = progress.matchedStartOffset ?? 0
                            lastAutoScrolledLine = activeRange.lowerBound
                            proxy.scrollTo("voice-subtitle-line-\(activeRange.lowerBound)", anchor: .top)
                        } else {
                            subtitleMatchCursor = 0
                            lastAutoScrolledLine = nil
                        }
                    } else {
                        subtitleUserScrolledUp = false
                        subtitleAtBottom = true
                        subtitleMatchCursor = 0
                        lastAutoScrolledLine = nil
                        proxy.scrollTo("voice-subtitle-bottom", anchor: .bottom)
                    }
                }
                .onChange(of: container.settings.autoFollowVoiceSubtitles) { _, enabled in
                    guard subtitleSource != .userListening else { return }
                    subtitleUserScrolledUp = false
                    withAnimation(Motion.canvas) {
                        if enabled {
                            if isFocusedSpokenMode {
                                lastAutoScrolledLine = 0
                                proxy.scrollTo("voice-subtitle-line-0", anchor: .top)
                            } else if isFollowingSpokenAudio {
                                if let activeRange = progress.activeLineRange {
                                    lastAutoScrolledLine = activeRange.lowerBound
                                    proxy.scrollTo("voice-subtitle-line-\(activeRange.lowerBound)", anchor: .top)
                                }
                            } else {
                                subtitleAtBottom = true
                                proxy.scrollTo("voice-subtitle-bottom", anchor: .bottom)
                            }
                        } else {
                            subtitleMatchCursor = 0
                            lastAutoScrolledLine = nil
                            subtitleAtBottom = true
                            proxy.scrollTo("voice-subtitle-bottom", anchor: .bottom)
                        }
                    }
                }
                .onChange(of: isSubtitleExpanded) { _, isNowExpanded in
                    guard isNowExpanded,
                          subtitleSource == .assistantSpeaking,
                          container.settings.autoFollowVoiceSubtitles
                    else { return }
                    subtitleUserScrolledUp = false
                }
                .overlay(alignment: .bottomTrailing) {
                    if !isFocusedSpokenMode
                        && subtitleUserScrolledUp
                        && isSubtitleOverflowing
                    {
                        Button {
                            subtitleUserScrolledUp = false
                            withAnimation(Motion.canvas) {
                                if isFollowingSpokenAudio,
                                   let activeRange = progress.activeLineRange
                                {
                                    lastAutoScrolledLine = activeRange.lowerBound
                                    proxy.scrollTo("voice-subtitle-line-\(activeRange.lowerBound)", anchor: .top)
                                } else {
                                    subtitleAtBottom = true
                                    proxy.scrollTo("voice-subtitle-bottom", anchor: .bottom)
                                }
                            }
                        } label: {
                            Label(
                                (isFollowingSpokenAudio && progress.activeLineRange != nil) ? "跟随朗读" : "最新",
                                systemImage: "chevron.down"
                            )
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Theme.surface.opacity(0.95), in: Capsule())
                            .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
                            .shadow(color: .black.opacity(0.10), radius: 4, y: 1)
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, 6)
                        .padding(.trailing, 2)
                        .transition(.opacity.combined(with: .scale(scale: 0.92)))
                        .accessibilityLabel("回到当前字幕位置")
                    }
                }
            }
            .padding(.leading, Theme.Space.md)
            .overlay(alignment: .leading) {
                Capsule().fill(Theme.accentSoft).frame(width: 2)
            }
            .padding(Theme.Space.md)
            .background(
                Theme.surface2.opacity(0.5),
                in: RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous)
            )
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous))
        }
    }

    private func subtitleScrollScope(focusedSpoken: Bool) -> Int {
        if subtitleSource == .userListening { return 1 }
        return focusedSpoken ? 3 : 2
    }

    private var subtitleSource: SubtitleSource {
        switch session.state {
        case .listening:
            if !session.liveUserTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .userListening
            }
            if !session.liveAssistantText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .assistantPreviousTurn
            }
            return .none
        case .thinking:
            return session.liveAssistantText.isEmpty ? .none : .assistantThinking
        case .speaking:
            return session.liveAssistantText.isEmpty ? .none : .assistantSpeaking
        case .idle, .denied, .unavailable:
            return .none
        }
    }

    private var subtitleText: String {
        switch subtitleSource {
        case .userListening:
            return session.liveUserTranscript
        case .assistantThinking, .assistantSpeaking, .assistantPreviousTurn:
            return session.liveAssistantText
        case .none:
            return ""
        }
    }

    private var subtitleBadgeTitle: String {
        switch subtitleSource {
        case .userListening:
            return "我 · 正在说"
        case .assistantThinking:
            return "AI · 生成中"
        case .assistantSpeaking:
            return "AI · 朗读中"
        case .assistantPreviousTurn:
            return "AI · 上一句"
        case .none:
            return ""
        }
    }

    private var subtitleBadgeColor: Color {
        switch subtitleSource {
        case .userListening, .assistantSpeaking:
            return Theme.accent
        case .assistantThinking, .assistantPreviousTurn, .none:
            return Theme.textTertiary
        }
    }

    private var activeSpokenSentence: String {
        subtitleSource == .assistantSpeaking ? session.currentSpokenSentence : ""
    }

    private func copySubtitleText() {
        guard !subtitleText.isEmpty else { return }
        Clipboard.copy(subtitleText)
        didCopySubtitle = true
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            didCopySubtitle = false
        }
    }

    private var statusHintText: String {
        switch session.state {
        case .idle:
            guard chat.hasModel else { return "请先选择或加载一个模型" }
            if chat.isOnlineActive {
                return "点击下方按钮或水墨球体开始语音对话"
            }
            return "点击下方按钮或水墨球体开始语音对话\n本地模型需保持在前台对话，切后台将自动结束（云端模型支持灵动岛后台通话）"
        case .listening:
            return session.liveUserTranscript.isEmpty ? "我在听…" : "停顿后自动发送"
        case .thinking:
            return "让我想想…（点击球体可打断）"
        case .speaking:
            if session.isVerifyingBargeInKeyword {
                return "正在识别打断词…"
            }
            switch container.settings.voiceBargeInMode {
            case .free:
                return "随时打断（开口说话或点击球体）"
            case .keyword:
                let keywords = container.settings.parsedVoiceBargeInKeywords
                if keywords.isEmpty {
                    return "仅手动打断（点击球体）"
                } else if keywords.count <= 2 {
                    return "说「\(keywords.joined(separator: "」「"))」或点击球体打断"
                } else {
                    return "说「\(keywords.prefix(2).joined(separator: "」「"))」等关键词或点击球体打断"
                }
            }
        case .denied:
            return "请在系统设置中允许麦克风与语音识别权限"
        case .unavailable:
            return "当前语言或设备暂不支持离线语音识别"
        }
    }

    // MARK: - Bottom Action Controls

    private var bottomActionSection: some View {
        Group {
            if session.isActive {
                Button {
                    session.stop()
                } label: {
                    Text("结束")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.onAccent)
                        .padding(.horizontal, 28)
                        .padding(.vertical, 10)
                        .background(
                            Theme.danger,
                            in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("End voice call")
            } else {
                Button {
                    session.start()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "waveform")
                        Text("开始语音对话")
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.onAccent)
                    .padding(.horizontal, 26)
                    .padding(.vertical, 12)
                    .background(Theme.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!chat.hasModel)
                .opacity(chat.hasModel ? 1.0 : 0.45)
                .accessibilityLabel("Start voice call")
            }
        }
    }

    // MARK: - Presentation Layouts

    @ViewBuilder
    private func orbMainLayout(showingExpandedSubtitle: Bool) -> some View {
        VStack(spacing: 0) {
            if !chat.activeSkills.isEmpty {
                activeSkillChips
                    .padding(.horizontal, Theme.Space.lg)
                    .padding(.top, Theme.Space.xs)
            }

            if showingExpandedSubtitle {
                Color.clear.frame(height: 8)
            } else {
                Spacer(minLength: 12)
            }

            VoiceOrbView(
                state: session.state,
                isPaused: !session.isActive || !isVisible || scenePhase != .active,
                levelProvider: { session.currentAudioLevel() },
                onTap: handleOrbTap
            )
            .frame(
                maxWidth: showingExpandedSubtitle ? 112 : 300,
                maxHeight: showingExpandedSubtitle ? 112 : 300
            )
            .aspectRatio(1, contentMode: .fit)
            .layoutPriority(showingExpandedSubtitle ? 0 : 1)

            if showingExpandedSubtitle {
                Color.clear.frame(height: 10)
            } else {
                Spacer(minLength: 16)
            }

            statusAndSubtitleSection(expanded: showingExpandedSubtitle)
                .padding(.horizontal, 24)
                .frame(maxHeight: showingExpandedSubtitle ? .infinity : nil)

            if let agentRuns = container.agentRuns, let activeID = chat.activeID {
                AgentDockedBar(store: agentRuns, conversationID: activeID)
                    .padding(.horizontal, Theme.Space.lg)
                    .padding(.top, Theme.Space.xs)
            }

            if showingExpandedSubtitle {
                Color.clear.frame(height: 12)
            } else {
                Spacer(minLength: 20)
            }

            bottomActionSection
                .padding(.bottom, 24)
        }
    }

    private var avatarCompanionLayout: some View {
        GeometryReader { geo in
            let isImmersive = isImmersiveRemoteStage
            let topInset = isImmersive ? geo.safeAreaInsets.top : 0
            let stageVisibleHeight = isImmersive
                ? max(260, min(geo.size.height * 0.52, 460))
                : max(230, min(geo.size.height * 0.45, 420))
            VStack(spacing: 0) {
                VoiceAvatarStageView(
                    container: container,
                    isVisible: isVisible,
                    isSceneActive: scenePhase == .active,
                    topSafeAreaInset: topInset,
                    showControls: isAvatarControlsVisible,
                    onTapStage: handleAvatarStageTap,
                    onOpenManager: { showAvatarManager = true },
                    onToggleControls: {
                        if showAvatarControls {
                            hideAvatarControls()
                        } else {
                            revealAvatarControls()
                        }
                    },
                    onControlInteraction: {
                        revealAvatarControls()
                    }
                )
                .frame(height: stageVisibleHeight + topInset)
                .clipped()

                if !chat.activeSkills.isEmpty {
                    activeSkillChips
                        .padding(.horizontal, Theme.Space.lg)
                        .padding(.top, Theme.Space.xs)
                }

                VoiceAvatarChatFeedView(
                    chat: chat,
                    session: session,
                    floatingStyle: isImmersive
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .simultaneousGesture(
                    TapGesture(count: 2).onEnded {
                        renewAvatarControlsIfNeeded()
                    }
                )

                if let agentRuns = container.agentRuns, let activeID = chat.activeID {
                    AgentDockedBar(store: agentRuns, conversationID: activeID)
                        .padding(.horizontal, Theme.Space.lg)
                        .padding(.top, Theme.Space.xs)
                }

                if !session.isActive {
                    bottomActionSection
                        .padding(.top, Theme.Space.sm)
                        .padding(.bottom, 18)
                } else {
                    VoiceAvatarStatusFooterView(
                        session: session,
                        settings: container.settings,
                        hasModel: chat.hasModel
                    )
                }
            }
            .frame(width: geo.size.width, height: geo.size.height + topInset, alignment: .top)
            .offset(y: -topInset)
        }
    }

    // MARK: - Interactions

    private func handleOrbTap() {
        switch session.state {
        case .speaking, .thinking:
            session.interruptAndListen()
        case .idle, .denied, .unavailable:
            if chat.hasModel {
                session.start()
            } else {
                showModelSwitcher = true
            }
        case .listening:
            break
        }
    }

    private func handleAvatarStageTap() {
        switch session.state {
        case .speaking, .thinking:
            session.interruptAndListen()
        case .idle, .denied, .unavailable:
            handleOrbTap()
        case .listening:
            if showAvatarControls {
                hideAvatarControls()
            } else {
                revealAvatarControls()
            }
        }
    }

    private func scheduleAvatarControlsAutoHide(after seconds: Double = 3.5) {
        avatarControlsHideTask?.cancel()
        guard container.settings.avatarPresentationMode == .avatar, !hasPresentedSheet else {
            avatarControlsHideTask = nil
            return
        }
        avatarControlsHideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled,
                  container.settings.avatarPresentationMode == .avatar,
                  !hasPresentedSheet
            else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                showAvatarControls = false
            }
        }
    }

    private func revealAvatarControls(autoHideAfter seconds: Double = 5.0) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
            showAvatarControls = true
        }
        scheduleAvatarControlsAutoHide(after: seconds)
    }

    private func renewAvatarControlsIfNeeded() {
        guard container.settings.avatarPresentationMode == .avatar else { return }
        revealAvatarControls()
    }

    private func hideAvatarControls() {
        avatarControlsHideTask?.cancel()
        avatarControlsHideTask = nil
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
            showAvatarControls = false
        }
    }
}

private struct VoiceAvatarChatFeedView: View {
    let chat: ChatStore
    let session: VoiceChatSession
    var floatingStyle: Bool = false

    var body: some View {
        let history = (chat.activeConversation?.messagesAfterContextClear ?? []).filter { msg in
            guard msg.role != .system else { return false }
            if msg.id == chat.streamingMessageID { return false }
            return !msg.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let streamingAnswer = (chat.streaming?.answer ?? session.liveAssistantText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let showLiveAssistant = chat.streaming != nil
            && (!streamingAnswer.isEmpty || !session.activeToolRuns.isEmpty || session.state == .thinking)
        let liveUser = session.liveUserTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let showLiveUser = session.state == .listening && !liveUser.isEmpty

        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: floatingStyle ? Theme.Space.xs : Theme.Space.sm) {
                    if history.isEmpty && !showLiveAssistant && !showLiveUser {
                        VStack(spacing: Theme.Space.xs) {
                            Text("数字人视频通话已就绪")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Theme.textSecondary)
                            Text("点击开始语音对话，或右上角菜单切换 3D 形象与微表情。")
                                .font(.caption)
                                .foregroundStyle(Theme.textTertiary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, Theme.Space.xl)
                    } else {
                        ForEach(history) { msg in
                            VoiceAvatarChatBubble(
                                isUser: msg.role == .user,
                                text: msg.answer,
                                isLive: false,
                                floatingStyle: floatingStyle
                            )
                            .id(msg.id)
                        }

                        if showLiveAssistant {
                            VoiceAvatarChatBubble(
                                isUser: false,
                                text: streamingAnswer.isEmpty ? "正在组织语言…" : streamingAnswer,
                                isLive: true,
                                floatingStyle: floatingStyle
                            )
                            .id("avatar-live-assistant")
                        }

                        if showLiveUser {
                            VoiceAvatarChatBubble(
                                isUser: true,
                                text: liveUser,
                                isLive: true,
                                floatingStyle: floatingStyle
                            )
                            .id("avatar-live-user")
                        }
                    }

                    Color.clear
                        .frame(height: 1)
                        .id("avatar-feed-bottom")
                }
                .padding(.horizontal, Theme.Space.lg)
                .padding(.vertical, Theme.Space.sm)
            }
            .scrollIndicators(.hidden)
            .mask {
                if floatingStyle {
                    VStack(spacing: 0) {
                        LinearGradient(
                            colors: [.clear, .black],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 18)
                        Color.black
                    }
                } else {
                    Color.black
                }
            }
            .onChange(of: history.count) { _, _ in
                withAnimation(Motion.canvas) {
                    proxy.scrollTo("avatar-feed-bottom", anchor: .bottom)
                }
            }
            .onChange(of: streamingAnswer) { _, _ in
                proxy.scrollTo("avatar-feed-bottom", anchor: .bottom)
            }
            .onChange(of: liveUser) { _, _ in
                proxy.scrollTo("avatar-feed-bottom", anchor: .bottom)
            }
        }
    }
}

private struct VoiceAvatarStatusFooterView: View {
    let session: VoiceChatSession
    let settings: AppSettings
    let hasModel: Bool

    var body: some View {
        Text(statusText)
            .font(.caption2.weight(.medium))
            .foregroundStyle(Theme.textTertiary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, Theme.Space.lg)
            .padding(.top, Theme.Space.xs)
            .padding(.bottom, 14)
    }

    private var statusText: String {
        switch session.state {
        case .idle:
            return hasModel ? "点击开始语音对话" : "请先选择或加载一个模型"
        case .listening:
            return session.liveUserTranscript.isEmpty ? "我在听…" : "停顿后自动发送"
        case .thinking:
            return "让我想想…（点击舞台可打断）"
        case .speaking:
            if session.isVerifyingBargeInKeyword {
                return "正在识别打断词…"
            }
            switch settings.voiceBargeInMode {
            case .free:
                return "随时打断（开口说话或点击舞台）"
            case .keyword:
                let keywords = settings.parsedVoiceBargeInKeywords
                if keywords.isEmpty {
                    return "仅手动打断（点击舞台）"
                } else if keywords.count <= 2 {
                    return "说「\(keywords.joined(separator: "」「"))」或点击舞台打断"
                } else {
                    return "说「\(keywords.prefix(2).joined(separator: "」「"))」等关键词或点击舞台打断"
                }
            }
        case .denied:
            return "请在系统设置中允许麦克风与语音识别权限"
        case .unavailable:
            return "当前语言或设备暂不支持离线语音识别"
        }
    }
}

private struct VoiceAvatarChatBubble: View {
    let isUser: Bool
    let text: String
    let isLive: Bool
    var floatingStyle: Bool = false

    var body: some View {
        if floatingStyle {
            HStack {
                if isUser { Spacer(minLength: 48) }

                renderedText
                    .font(.subheadline.weight(isUser ? .medium : .regular))
                    .foregroundStyle(isUser ? Theme.accent : Theme.textPrimary)
                    .lineSpacing(3)
                    .multilineTextAlignment(isUser ? .trailing : .leading)
                    .padding(.vertical, 3)

                if !isUser { Spacer(minLength: 48) }
            }
        } else {
            HStack {
                if isUser { Spacer(minLength: 48) }

                Text(text)
                    .font(.subheadline)
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(
                        isUser ? Theme.accentSoft : Theme.surface,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.field, style: .continuous)
                            .strokeBorder(
                                isLive ? Theme.accent.opacity(0.35) : Theme.hairline,
                                lineWidth: 1
                            )
                    )

                if !isUser { Spacer(minLength: 48) }
            }
        }
    }

    @ViewBuilder
    private var renderedText: some View {
        if let attributed = try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            Text(attributed)
        } else {
            Text(text)
        }
    }
}

private struct VoiceSubtitleLineRow: View, Equatable {
    let text: String
    let parseMarkdown: Bool
    let emphasis: VoiceSubtitleLineEmphasis
    let reduceMotion: Bool

    var body: some View {
        renderedText
            .font(rowFont)
            .foregroundStyle(rowColor)
            .multilineTextAlignment(.leading)
            .lineSpacing(3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: emphasis)
    }

    private var rowFont: Font {
        emphasis == .active ? .callout.weight(.medium) : .callout
    }

    private var rowColor: Color {
        switch emphasis {
        case .active:
            return Theme.fitGreen
        case .spoken:
            return Theme.textTertiary.opacity(0.75)
        case .upcoming, .normal:
            return Theme.textSecondary
        }
    }

    @ViewBuilder
    private var renderedText: some View {
        if !parseMarkdown {
            Text(text)
        } else if let attributed = try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            Text(attributed)
        } else {
            Text(text)
        }
    }
}

private struct VoiceBargeInSettingsSheet: View {
    @Bindable var settings: AppSettings
    var onChanged: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let parsedKeywords = settings.parsedVoiceBargeInKeywords

        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Segmented(selection: $settings.voiceBargeInMode, options: VoiceBargeInMode.allCases) {
                    $0.voiceCallLabel
                }

                switch settings.voiceBargeInMode {
                case .free:
                    Text("AI 播报时直接开口说话或点击水墨球即可打断。")
                        .font(.subheadline)
                        .foregroundStyle(Theme.textSecondary)

                case .keyword:
                    VStack(alignment: .leading, spacing: Theme.Space.sm) {
                        HStack {
                            Text("打断关键词（英文逗号分隔）")
                                .font(.caption)
                                .foregroundStyle(Theme.textTertiary)
                            Spacer()
                            Menu {
                                Button("停一下,等等,打断") { settings.voiceBargeInKeywords = "停一下,等等,打断" }
                                Button("停,别说了,换个话题") { settings.voiceBargeInKeywords = "停,别说了,换个话题" }
                                Button("stop,wait,hold on") { settings.voiceBargeInKeywords = "stop,wait,hold on" }
                                if !settings.voiceBargeInKeywords.isEmpty {
                                    Divider()
                                    Button("清空（仅手动打断）", role: .destructive) {
                                        settings.voiceBargeInKeywords = ""
                                    }
                                }
                            } label: {
                                Text("常用词")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Theme.accent)
                            }
                        }

                        TextField("多个关键词用英文逗号分隔，如：停一下,等等,stop", text: $settings.voiceBargeInKeywords)
                            .textFieldStyle(.roundedBorder)
                            .font(.subheadline)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()

                        if parsedKeywords.isEmpty {
                            Text("未填写关键词：当前仅支持点击水墨球手动打断")
                                .font(.caption)
                                .foregroundStyle(Theme.textTertiary)
                        } else {
                            Text("已生效关键词（\(parsedKeywords.count) 个）：\(parsedKeywords.joined(separator: " · "))")
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
            }
            .padding(Theme.Space.lg)
        }
        .background(Theme.bg)
        .navigationTitle("语音打断方式")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
            }
        }
        .onChange(of: settings.voiceBargeInMode) { _, _ in
            onChanged()
        }
        .onChange(of: settings.voiceBargeInKeywords) { _, _ in
            onChanged()
        }
    }
}
