// SPDX-License-Identifier: MIT

import AVFoundation
import QuartzCore
import SwiftUI

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

enum LoopingVideoContentAlignment: Equatable, Sendable {
    case center
    case top
}

enum LoopingVideoLayout {
    static func aspectFillRect(
        containerSize: CGSize,
        mediaAspectRatio: CGFloat,
        alignment: LoopingVideoContentAlignment,
        isFlipped: Bool
    ) -> CGRect {
        guard containerSize.width > 0,
              containerSize.height > 0,
              mediaAspectRatio > 0 else {
            return CGRect(origin: .zero, size: containerSize)
        }

        let containerRatio = containerSize.width / containerSize.height
        if mediaAspectRatio < containerRatio {
            let width = containerSize.width
            let height = containerSize.width / mediaAspectRatio
            let y: CGFloat
            switch alignment {
            case .center:
                y = (containerSize.height - height) * 0.5
            case .top:
                y = isFlipped ? 0 : (containerSize.height - height)
            }
            return CGRect(x: 0, y: y, width: width, height: height)
        } else {
            let height = containerSize.height
            let width = containerSize.height * mediaAspectRatio
            let x = (containerSize.width - width) * 0.5
            return CGRect(x: x, y: 0, width: width, height: height)
        }
    }
}

/// Looping, muted local video view that never touches `AVAudioSession` and supports
/// top-aligned `aspectFill` geometry matching `RemoteAvatarStageView.stageImageLayer`.
struct LoopingMutedVideoView: View {
    let url: URL
    let isPlaying: Bool
    var alignment: LoopingVideoContentAlignment = .center
    var preferredAspectRatio: CGFloat? = nil

    var body: some View {
        LoopingPlayerRepresentable(
            url: url,
            isPlaying: isPlaying,
            alignment: alignment,
            preferredAspectRatio: preferredAspectRatio
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor
private final class LoopingPlayerCoordinator {
    private var queuePlayer: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var loadedURL: URL?
    private var presentationSizeObservation: NSKeyValueObservation?
    weak var hostView: LoopingPlayerHostView?

    func configure(
        hostView: LoopingPlayerHostView,
        url: URL,
        isPlaying: Bool,
        alignment: LoopingVideoContentAlignment,
        preferredAspectRatio: CGFloat?
    ) {
        self.hostView = hostView
        hostView.updateLayoutParameters(
            alignment: alignment,
            preferredAspectRatio: preferredAspectRatio
        )

        if loadedURL != url || queuePlayer == nil {
            tearDownPlayerOnly(layer: hostView.playerLayer)
            hostView.updateVideoAspectRatio(nil)

            let item = AVPlayerItem(url: url)
            let player = AVQueuePlayer()
            player.isMuted = true
            player.actionAtItemEnd = .none
            player.allowsExternalPlayback = false
            #if os(iOS)
            player.preventsDisplaySleepDuringVideoPlayback = false
            player.audiovisualBackgroundPlaybackPolicy = .pauses
            #endif
            let playerLooper = AVPlayerLooper(player: player, templateItem: item)
            hostView.playerLayer.player = player

            self.queuePlayer = player
            self.looper = playerLooper
            self.loadedURL = url
            self.presentationSizeObservation = player.observe(
                \.currentItem?.presentationSize,
                options: [.initial, .new]
            ) { [weak self] _, change in
                let rawSize = change.newValue ?? nil
                guard let size = rawSize, size.width > 0, size.height > 0 else { return }
                let ratio = size.width / size.height
                Task { @MainActor [weak self] in
                    self?.hostView?.updateVideoAspectRatio(ratio)
                }
            }
        }

        if isPlaying {
            queuePlayer?.play()
        } else {
            queuePlayer?.pause()
        }
    }

    func tearDown(layer: AVPlayerLayer) {
        tearDownPlayerOnly(layer: layer)
        hostView = nil
    }

    private func tearDownPlayerOnly(layer: AVPlayerLayer) {
        presentationSizeObservation?.invalidate()
        presentationSizeObservation = nil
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
private final class LoopingPlayerHostView: UIView {
    let playerLayer = AVPlayerLayer()
    private var alignment: LoopingVideoContentAlignment = .center
    private var preferredAspectRatio: CGFloat?
    private var videoAspectRatio: CGFloat?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = true
        playerLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(playerLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateLayoutParameters(alignment: LoopingVideoContentAlignment, preferredAspectRatio: CGFloat?) {
        let changed = self.alignment != alignment || self.preferredAspectRatio != preferredAspectRatio
        self.alignment = alignment
        self.preferredAspectRatio = preferredAspectRatio
        if changed {
            setNeedsLayout()
        }
    }

    func updateVideoAspectRatio(_ ratio: CGFloat?) {
        guard videoAspectRatio != ratio else { return }
        videoAspectRatio = ratio
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyPlayerLayerFrame(bounds: bounds, isFlipped: true)
    }

    private func applyPlayerLayerFrame(bounds: CGRect, isFlipped: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        playerLayer.videoGravity = .resizeAspectFill
        guard alignment == .top,
              let resolvedRatio = videoAspectRatio ?? preferredAspectRatio,
              resolvedRatio > 0 else {
            playerLayer.frame = bounds
            return
        }
        playerLayer.frame = LoopingVideoLayout.aspectFillRect(
            containerSize: bounds.size,
            mediaAspectRatio: resolvedRatio,
            alignment: .top,
            isFlipped: isFlipped
        )
    }
}

private struct LoopingPlayerRepresentable: UIViewRepresentable {
    let url: URL
    let isPlaying: Bool
    let alignment: LoopingVideoContentAlignment
    let preferredAspectRatio: CGFloat?

    func makeCoordinator() -> LoopingPlayerCoordinator { LoopingPlayerCoordinator() }

    func makeUIView(context: Context) -> LoopingPlayerHostView {
        let view = LoopingPlayerHostView(frame: .zero)
        context.coordinator.configure(
            hostView: view,
            url: url,
            isPlaying: isPlaying,
            alignment: alignment,
            preferredAspectRatio: preferredAspectRatio
        )
        return view
    }

    func updateUIView(_ uiView: LoopingPlayerHostView, context: Context) {
        context.coordinator.configure(
            hostView: uiView,
            url: url,
            isPlaying: isPlaying,
            alignment: alignment,
            preferredAspectRatio: preferredAspectRatio
        )
    }

    static func dismantleUIView(_ uiView: LoopingPlayerHostView, coordinator: LoopingPlayerCoordinator) {
        coordinator.tearDown(layer: uiView.playerLayer)
    }
}
#elseif os(macOS)
private final class LoopingPlayerHostView: NSView {
    let playerLayer = AVPlayerLayer()
    private var alignment: LoopingVideoContentAlignment = .center
    private var preferredAspectRatio: CGFloat?
    private var videoAspectRatio: CGFloat?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        playerLayer.videoGravity = .resizeAspectFill
        layer?.addSublayer(playerLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateLayoutParameters(alignment: LoopingVideoContentAlignment, preferredAspectRatio: CGFloat?) {
        let changed = self.alignment != alignment || self.preferredAspectRatio != preferredAspectRatio
        self.alignment = alignment
        self.preferredAspectRatio = preferredAspectRatio
        if changed {
            needsLayout = true
            applyPlayerLayerFrame(bounds: bounds, isFlipped: isFlipped)
        }
    }

    func updateVideoAspectRatio(_ ratio: CGFloat?) {
        guard videoAspectRatio != ratio else { return }
        videoAspectRatio = ratio
        needsLayout = true
        applyPlayerLayerFrame(bounds: bounds, isFlipped: isFlipped)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        applyPlayerLayerFrame(bounds: bounds, isFlipped: isFlipped)
    }

    override func layout() {
        super.layout()
        applyPlayerLayerFrame(bounds: bounds, isFlipped: isFlipped)
    }

    private func applyPlayerLayerFrame(bounds: CGRect, isFlipped: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        playerLayer.videoGravity = .resizeAspectFill
        guard alignment == .top,
              let resolvedRatio = videoAspectRatio ?? preferredAspectRatio,
              resolvedRatio > 0 else {
            playerLayer.frame = bounds
            return
        }
        playerLayer.frame = LoopingVideoLayout.aspectFillRect(
            containerSize: bounds.size,
            mediaAspectRatio: resolvedRatio,
            alignment: .top,
            isFlipped: isFlipped
        )
    }
}

private struct LoopingPlayerRepresentable: NSViewRepresentable {
    let url: URL
    let isPlaying: Bool
    let alignment: LoopingVideoContentAlignment
    let preferredAspectRatio: CGFloat?

    func makeCoordinator() -> LoopingPlayerCoordinator { LoopingPlayerCoordinator() }

    func makeNSView(context: Context) -> LoopingPlayerHostView {
        let view = LoopingPlayerHostView(frame: .zero)
        context.coordinator.configure(
            hostView: view,
            url: url,
            isPlaying: isPlaying,
            alignment: alignment,
            preferredAspectRatio: preferredAspectRatio
        )
        return view
    }

    func updateNSView(_ nsView: LoopingPlayerHostView, context: Context) {
        context.coordinator.configure(
            hostView: nsView,
            url: url,
            isPlaying: isPlaying,
            alignment: alignment,
            preferredAspectRatio: preferredAspectRatio
        )
    }

    static func dismantleNSView(_ nsView: LoopingPlayerHostView, coordinator: LoopingPlayerCoordinator) {
        coordinator.tearDown(layer: nsView.playerLayer)
    }
}
#endif
