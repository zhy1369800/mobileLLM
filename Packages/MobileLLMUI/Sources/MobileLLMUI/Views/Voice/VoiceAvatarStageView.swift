// SPDX-License-Identifier: MIT

import AppUI
import AVFoundation
import SwiftUI

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Upper-half digital human stage inspired by companion video-call layouts:
/// hosts any pluggable `AvatarEngine` (`builtin3D`, future `localLipSync`, or `remoteStream`),
/// seamlessly cross-fades optional thinking/working context loops, and surfaces floating controls.
struct VoiceAvatarStageView: View {
    @Bindable var container: AppContainer
    let isVisible: Bool
    let isSceneActive: Bool
    var topSafeAreaInset: CGFloat = 0
    var showControls: Bool = true
    let onTapStage: () -> Void
    let onOpenManager: () -> Void
    var onToggleControls: (() -> Void)? = nil
    var onControlInteraction: (() -> Void)? = nil

    private var session: VoiceChatSession { container.voiceChat }
    private var controller: AvatarController { container.avatarController }

    private var isThinkingOrWorking: Bool {
        session.state == .thinking || session.activeToolRuns.contains(where: { $0.result == nil })
    }

    private var activeThinkingClipURL: URL? {
        guard isThinkingOrWorking else { return nil }
        return controller.activeThinkingVideoURL
    }

    var body: some View {
        ZStack {
            // Soft studio backdrop
            RadialGradient(
                colors: [Theme.surface2.opacity(0.85), Theme.bg],
                center: .center,
                startRadius: 24,
                endRadius: 280
            )

            // Active pluggable engine view
            activeEngineStage
                .opacity(activeThinkingClipURL == nil ? 1 : 0)
                .animation(Motion.select, value: activeThinkingClipURL != nil)

            // Optional thinking/working loop clip (e.g. typing on laptop while running tools)
            if let videoURL = controller.activeThinkingVideoURL {
                ThinkingContextVideoView(
                    url: videoURL,
                    isPlaying: activeThinkingClipURL != nil && isVisible && isSceneActive
                )
                .opacity(activeThinkingClipURL != nil ? 1 : 0)
                .allowsHitTesting(false)
                .animation(Motion.select, value: activeThinkingClipURL != nil)
            }

            // Subtle top scrim so status bar & transparent navigation bar remain legible over bright portraits
            if topSafeAreaInset > 0 {
                VStack(spacing: 0) {
                    LinearGradient(
                        stops: [
                            .init(color: Theme.bg.opacity(0.28), location: 0),
                            .init(color: .clear, location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: topSafeAreaInset + 20)
                    Spacer()
                }
                .opacity(showControls ? 1 : 0)
                .animation(.easeInOut(duration: 0.25), value: showControls)
                .allowsHitTesting(false)
            }

            // Bottom gradient blend into the chat message stream
            VStack(spacing: 0) {
                Spacer()
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: Theme.bg.opacity(0.65), location: 0.58),
                        .init(color: Theme.bg, location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 84)
            }
            .allowsHitTesting(false)

            // Floating right-side call & expression controls
            HStack(alignment: .top) {
                if !controller.activeEngine.isReady {
                    engineFallbackBadge
                }
                Spacer()
                ZStack(alignment: .topTrailing) {
                    floatingControlRail
                        .opacity(showControls ? 1 : 0)
                        .scaleEffect(showControls ? 1 : 0.94, anchor: .topTrailing)
                        .allowsHitTesting(showControls)
                        .accessibilityHidden(!showControls)

                    if let onToggleControls {
                        Button {
                            onToggleControls()
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Theme.textPrimary)
                                .frame(width: 28, height: 28)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 0.8))
                                .frame(width: 48, height: 48, alignment: .center)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .opacity(showControls ? 0 : 0.62)
                        .allowsHitTesting(!showControls)
                        .accessibilityHidden(showControls)
                        .accessibilityLabel("Show avatar controls")
                    }
                }
            }
            .padding(.horizontal, Theme.Space.lg)
            .padding(.top, showControls ? (topSafeAreaInset + Theme.Space.sm) : max(topSafeAreaInset, 12))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .zIndex(2)
            .animation(.easeInOut(duration: 0.24), value: showControls)

            // Bottom-center character name & live activity capsule (isolated so speech transcripts do not re-render 3D stage)
            VStack(spacing: 6) {
                Spacer()
                VoiceAvatarStatusCapsuleView(
                    session: session,
                    controller: controller,
                    hasModel: container.chat.hasModel,
                    isThinkingOrWorking: isThinkingOrWorking
                )
            }
            .padding(.bottom, Theme.Space.sm)
            .allowsHitTesting(false)
        }
        .clipped()
    }

    private var activeEngineStage: some View {
        let controller = container.avatarController
        let session = container.voiceChat
        let settings = container.settings
        let hasActiveExpression = controller.currentExpression != nil
        let isStageIdle = !session.isActive && !hasActiveExpression
        let pauseForThinkingClip = (activeThinkingClipURL != nil) && (controller.activeEngineKind != .remoteStream)
        let isStagePaused = !isVisible || !isSceneActive || pauseForThinkingClip || isStageIdle

        let context = AvatarStageRenderContext(
            profile: controller.activeProfile,
            modelURL: controller.activeModelURL,
            portraitURL: controller.activePortraitURL,
            voiceState: session.state,
            isPaused: isStagePaused,
            preferredFPS: adaptivePreferredFPS(
                voiceState: session.state,
                hasActiveExpression: hasActiveExpression
            ),
            topSafeAreaInset: topSafeAreaInset,
            remoteBaseURL: settings.remoteAvatarBaseURL,
            remoteModelID: settings.remoteAvatarModelID,
            remoteAPIKeyProvider: { container.remoteAvatarAPIKey() },
            remoteCredentialRevision: container.remoteAvatarCredentialRevision,
            localLipSyncModelPath: settings.localLipSyncModelPath,
            visemeProvider: { session.currentVisemeFrame() },
            levelProvider: {
                let playback = session.currentPlaybackLevel()
                return playback > 0.01 ? playback : session.currentAudioLevel()
            },
            spokenSentenceProvider: { session.currentSpokenSentence },
            expressionProvider: { controller.currentExpressionRequest() },
            onTap: onTapStage
        )
        return controller.activeEngine.makeStageView(context: context)
    }

    private func adaptivePreferredFPS(voiceState: VoiceChatState, hasActiveExpression: Bool) -> Int {
        let info = ProcessInfo.processInfo
        let thermal = info.thermalState
        let highMotion = voiceState == .speaking || hasActiveExpression
        if thermal == .serious || thermal == .critical || info.isLowPowerModeEnabled {
            return highMotion ? 24 : 20
        }
        #if os(iOS)
        if highMotion {
            return thermal == .fair ? 30 : 60
        }
        return 30
        #else
        return highMotion ? 60 : 30
        #endif
    }

    private var engineFallbackBadge: some View {
        Button {
            onOpenManager()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(Theme.fitAmber)
                Text(controller.activeEngineKind.shortLabel)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Theme.textSecondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private var floatingControlRail: some View {
        VStack(spacing: 10) {
            Button {
                onControlInteraction?()
                if session.isActive {
                    session.stop()
                } else if container.chat.hasModel {
                    session.start()
                } else {
                    onTapStage()
                }
            } label: {
                Image(systemName: session.isActive ? "phone.down.fill" : "phone.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(session.isActive ? Theme.danger : Theme.fitGreen, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(session.isActive ? "End voice call" : "Start voice call")

            Button {
                onControlInteraction?()
                onTapStage()
            } label: {
                Image(systemName: stageSecondaryIcon)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(session.state == .listening ? Theme.accent : Theme.textPrimary)
                    .frame(width: 34, height: 34)
                    .background(Theme.surface.opacity(0.85), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(session.state == .speaking || session.state == .thinking ? "Interrupt and listen" : "Voice status")

            Menu {
                ForEach(AvatarExpression.allCases) { expression in
                    Button {
                        onControlInteraction?()
                        controller.triggerExpression(expression)
                    } label: {
                        Label(expression.displayName, systemImage: expression.systemImage)
                    }
                }
            } label: {
                Image(systemName: "face.smiling")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(controller.currentExpression != nil ? Theme.accent : Theme.textPrimary)
                    .frame(width: 34, height: 34)
                    .background(Theme.surface.opacity(0.85), in: Circle())
            }
            .accessibilityLabel("Trigger avatar expression")

            Button {
                onControlInteraction?()
                onOpenManager()
            } label: {
                Image(systemName: "person.crop.rectangle.stack")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                    .frame(width: 34, height: 34)
                    .background(Theme.surface.opacity(0.85), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Manage avatars")
        }
        .padding(6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
    }

    private var stageSecondaryIcon: String {
        switch session.state {
        case .speaking, .thinking:
            return "hand.raised.fill"
        case .listening:
            return "mic.fill"
        case .idle, .denied, .unavailable:
            return "waveform"
        }
    }
}

private struct VoiceAvatarStatusCapsuleView: View {
    let session: VoiceChatSession
    let controller: AvatarController
    let hasModel: Bool
    let isThinkingOrWorking: Bool

    var body: some View {
        VStack(spacing: 4) {
            Text(controller.activeProfile.name)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(Theme.surface.opacity(0.92), in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))

            if let statusLine = liveSubstatusText {
                HStack(spacing: 5) {
                    if isThinkingOrWorking {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(Theme.accent)
                    }
                    Text(statusLine)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(Theme.surface2.opacity(0.88), in: Capsule())
            }
        }
    }

    private var liveSubstatusText: String? {
        if let runningTool = session.activeToolRuns.last(where: { $0.result == nil }) {
            return "正在执行 · \(runningTool.name)"
        }
        if let expressionLabel = controller.activeExpressionLabel {
            return "表情 · \(expressionLabel)"
        }
        switch session.state {
        case .thinking:
            return "努力思考中…"
        case .listening:
            return session.liveUserTranscript.isEmpty ? "我在听…" : "聆听中"
        case .speaking:
            return "说话中"
        case .idle:
            return hasModel ? "点击开始通话" : "请先选择模型"
        case .denied:
            return "需要麦克风与语音识别权限"
        case .unavailable:
            return "语音识别暂不可用"
        }
    }
}

// MARK: - Looping Muted Context Video Player

private struct ThinkingContextVideoView: View {
    let url: URL
    let isPlaying: Bool

    var body: some View {
        ThinkingPlayerRepresentable(url: url, isPlaying: isPlaying)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor
private final class ThinkingPlayerCoordinator {
    private var queuePlayer: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var loadedURL: URL?

    func configure(layer: AVPlayerLayer, url: URL, isPlaying: Bool) {
        if loadedURL != url || queuePlayer == nil {
            looper?.disableLooping()
            looper = nil
            queuePlayer?.pause()
            queuePlayer?.removeAllItems()

            let item = AVPlayerItem(url: url)
            let player = AVQueuePlayer()
            player.isMuted = true
            player.actionAtItemEnd = .none
            let playerLooper = AVPlayerLooper(player: player, templateItem: item)
            layer.player = player

            self.queuePlayer = player
            self.looper = playerLooper
            self.loadedURL = url
        }
        if isPlaying {
            queuePlayer?.play()
        } else {
            queuePlayer?.pause()
        }
    }

    func tearDown(layer: AVPlayerLayer) {
        looper?.disableLooping()
        looper = nil
        queuePlayer?.pause()
        queuePlayer?.removeAllItems()
        queuePlayer = nil
        loadedURL = nil
        layer.player = nil
    }
}

#if os(iOS)
private final class PlayerLayerHostView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

private struct ThinkingPlayerRepresentable: UIViewRepresentable {
    let url: URL
    let isPlaying: Bool

    func makeCoordinator() -> ThinkingPlayerCoordinator { ThinkingPlayerCoordinator() }

    func makeUIView(context: Context) -> PlayerLayerHostView {
        let view = PlayerLayerHostView(frame: .zero)
        view.backgroundColor = .clear
        view.playerLayer.videoGravity = .resizeAspectFill
        context.coordinator.configure(layer: view.playerLayer, url: url, isPlaying: isPlaying)
        return view
    }

    func updateUIView(_ uiView: PlayerLayerHostView, context: Context) {
        context.coordinator.configure(layer: uiView.playerLayer, url: url, isPlaying: isPlaying)
    }

    static func dismantleUIView(_ uiView: PlayerLayerHostView, coordinator: ThinkingPlayerCoordinator) {
        coordinator.tearDown(layer: uiView.playerLayer)
    }
}
#elseif os(macOS)
private final class PlayerLayerHostView: NSView {
    let playerLayer = AVPlayerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        playerLayer.videoGravity = .resizeAspectFill
        layer = playerLayer
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private struct ThinkingPlayerRepresentable: NSViewRepresentable {
    let url: URL
    let isPlaying: Bool

    func makeCoordinator() -> ThinkingPlayerCoordinator { ThinkingPlayerCoordinator() }

    func makeNSView(context: Context) -> PlayerLayerHostView {
        let view = PlayerLayerHostView(frame: .zero)
        context.coordinator.configure(layer: view.playerLayer, url: url, isPlaying: isPlaying)
        return view
    }

    func updateNSView(_ nsView: PlayerLayerHostView, context: Context) {
        context.coordinator.configure(layer: nsView.playerLayer, url: url, isPlaying: isPlaying)
    }

    static func dismantleNSView(_ nsView: PlayerLayerHostView, coordinator: ThinkingPlayerCoordinator) {
        coordinator.tearDown(layer: nsView.playerLayer)
    }
}
#endif
