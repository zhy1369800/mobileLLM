// SPDX-License-Identifier: MIT

import AppUI
import SwiftUI

#if canImport(SceneKit)
import SceneKit

#if os(iOS)
import UIKit
private typealias PlatformColor = UIColor
private typealias PlatformViewRepresentable = UIViewRepresentable
private typealias SceneScalar = Float
#elseif os(macOS)
import AppKit
private typealias PlatformColor = NSColor
private typealias PlatformViewRepresentable = NSViewRepresentable
private typealias SceneScalar = CGFloat
#endif

/// Native SceneKit implementation of `AvatarEngine` supporting both a built-in stylized 3D portrait
/// and user-imported ARKit 52-BlendShape `.usdz` / `.scn` character models at 60fps.
@MainActor
public final class Builtin3DAvatarEngine: AvatarEngine {
    public let kind: AvatarEngineKind = .builtin3D
    public let displayName: String = AvatarEngineKind.builtin3D.displayName
    public let isReady: Bool = true
    public let supportsExpressions: Bool = true
    public let supportsCustomUSDZ: Bool = true

    public init() {}

    public func makeStageView(context: AvatarStageRenderContext) -> AnyView {
        AnyView(
            Avatar3DSceneView(
                modelURL: context.modelURL,
                voiceState: context.voiceState,
                isPaused: context.isPaused,
                preferredFPS: context.preferredFPS,
                topSafeAreaInset: context.topSafeAreaInset,
                hasSpokenSentence: !context.spokenSentenceProvider()
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                visemeProvider: context.visemeProvider,
                levelProvider: context.levelProvider,
                expressionProvider: context.expressionProvider,
                onTap: context.onTap
            )
        )
    }
}

/// Thread-safe bundle of live render-thread callbacks, kept in a `nonisolated` `Sendable` struct so
/// `@MainActor` SwiftUI view structs do not pass bare function properties across isolation boundaries.
private struct AvatarSceneSignalProviders: Sendable {
    let viseme: @Sendable () -> AvatarVisemeFrame
    let level: @Sendable () -> Float
    let expression: @Sendable () -> AvatarExpressionRequest?
}

/// Cross-platform `SCNView` wrapper that advances `AvatarAnimator` at 60fps on SceneKit's render callback
/// without causing SwiftUI view re-evaluations.
public struct Avatar3DSceneView: View {
    public let modelURL: URL?
    public let voiceState: VoiceChatState
    public let isPaused: Bool
    public let preferredFPS: Int
    public let topSafeAreaInset: CGFloat
    public let hasSpokenSentence: Bool
    public let visemeProvider: @Sendable () -> AvatarVisemeFrame
    public let levelProvider: @Sendable () -> Float
    public let expressionProvider: @Sendable () -> AvatarExpressionRequest?
    public let onTap: @MainActor () -> Void
    private let signalProviders: AvatarSceneSignalProviders

    public init(
        modelURL: URL?,
        voiceState: VoiceChatState,
        isPaused: Bool = false,
        preferredFPS: Int = 60,
        topSafeAreaInset: CGFloat = 0,
        hasSpokenSentence: Bool = false,
        visemeProvider: @escaping @Sendable () -> AvatarVisemeFrame,
        levelProvider: @escaping @Sendable () -> Float,
        expressionProvider: @escaping @Sendable () -> AvatarExpressionRequest?,
        onTap: @escaping @MainActor () -> Void
    ) {
        self.modelURL = modelURL
        self.voiceState = voiceState
        self.isPaused = isPaused
        self.preferredFPS = preferredFPS
        self.topSafeAreaInset = topSafeAreaInset
        self.hasSpokenSentence = hasSpokenSentence
        self.visemeProvider = visemeProvider
        self.levelProvider = levelProvider
        self.expressionProvider = expressionProvider
        self.onTap = onTap
        self.signalProviders = AvatarSceneSignalProviders(
            viseme: visemeProvider,
            level: levelProvider,
            expression: expressionProvider
        )
    }

    @State private var morphDiagnosticBadge: String?

    public var body: some View {
        ZStack(alignment: .topLeading) {
            AvatarSCNRepresentable(
                modelURL: modelURL,
                voiceState: voiceState,
                isPaused: isPaused,
                preferredFPS: preferredFPS,
                hasSpokenSentence: hasSpokenSentence,
                signalProviders: signalProviders,
                onDiagnostic: { message in
                    if morphDiagnosticBadge != message {
                        morphDiagnosticBadge = message
                    }
                }
            )
            if let morphDiagnosticBadge {
                Text(morphDiagnosticBadge)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Theme.fitAmber)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Theme.surface.opacity(0.9), in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.hairline))
                    .padding(.top, topSafeAreaInset + 10)
                    .padding(.leading, 14)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            onTap()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("3D digital human avatar")
        .accessibilityHint(
            voiceState == .speaking || voiceState == .thinking
                ? "Tap to interrupt and listen"
                : "Tap to start voice chat"
        )
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Thread-safe Render State Bridge

private struct AvatarRenderSnapshot: Sendable {
    var voiceState: VoiceChatState = .idle
    var isPaused: Bool = false
    var hasSpokenSentence: Bool = false
}

private final class AvatarRenderSnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot = AvatarRenderSnapshot()

    func get() -> AvatarRenderSnapshot {
        lock.lock()
        let current = snapshot
        lock.unlock()
        return current
    }

    func update(voiceState: VoiceChatState, isPaused: Bool, hasSpokenSentence: Bool) {
        lock.lock()
        snapshot.voiceState = voiceState
        snapshot.isPaused = isPaused
        snapshot.hasSpokenSentence = hasSpokenSentence
        lock.unlock()
    }
}

// MARK: - Platform Representable

private struct AvatarSCNRepresentable: PlatformViewRepresentable {
    let modelURL: URL?
    let voiceState: VoiceChatState
    let isPaused: Bool
    let preferredFPS: Int
    let hasSpokenSentence: Bool
    let signalProviders: AvatarSceneSignalProviders
    let onDiagnostic: @MainActor (String?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(signalProviders: signalProviders, onDiagnostic: onDiagnostic)
    }

    #if os(iOS)
    func makeUIView(context: Context) -> SCNView {
        let view = makeConfiguredSCNView(coordinator: context.coordinator)
        context.coordinator.snapshotBox.update(
            voiceState: voiceState,
            isPaused: isPaused,
            hasSpokenSentence: hasSpokenSentence
        )
        context.coordinator.setInitialPaused(isPaused)
        context.coordinator.configure(view: view, modelURL: modelURL)
        return view
    }

    func updateUIView(_ uiView: SCNView, context: Context) {
        applyUpdates(to: uiView, coordinator: context.coordinator)
    }

    static func dismantleUIView(_ uiView: SCNView, coordinator: Coordinator) {
        coordinator.tearDown(view: uiView)
    }
    #elseif os(macOS)
    func makeNSView(context: Context) -> SCNView {
        let view = makeConfiguredSCNView(coordinator: context.coordinator)
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.clear.cgColor
        context.coordinator.snapshotBox.update(
            voiceState: voiceState,
            isPaused: isPaused,
            hasSpokenSentence: hasSpokenSentence
        )
        context.coordinator.setInitialPaused(isPaused)
        context.coordinator.configure(view: view, modelURL: modelURL)
        return view
    }

    func updateNSView(_ nsView: SCNView, context: Context) {
        applyUpdates(to: nsView, coordinator: context.coordinator)
    }

    static func dismantleNSView(_ nsView: SCNView, coordinator: Coordinator) {
        coordinator.tearDown(view: nsView)
    }
    #endif

    private func makeConfiguredSCNView(coordinator: Coordinator) -> SCNView {
        let view = SCNView(frame: .zero)
        view.backgroundColor = .clear
        #if os(iOS)
        view.antialiasingMode = .multisampling2X
        #else
        view.antialiasingMode = .multisampling4X
        #endif
        view.preferredFramesPerSecond = preferredFPS
        view.autoenablesDefaultLighting = false
        view.allowsCameraControl = false
        view.isPlaying = !isPaused
        view.rendersContinuously = !isPaused
        view.delegate = coordinator
        return view
    }

    private func applyUpdates(to scnView: SCNView, coordinator: Coordinator) {
        let transitionedToPaused = coordinator.consumePauseTransition(isPaused: isPaused)
        coordinator.snapshotBox.update(
            voiceState: voiceState,
            isPaused: isPaused,
            hasSpokenSentence: hasSpokenSentence
        )
        if transitionedToPaused {
            coordinator.resetToNeutralFrame(in: scnView)
        }
        if scnView.preferredFramesPerSecond != preferredFPS {
            scnView.preferredFramesPerSecond = preferredFPS
        }
        if scnView.rendersContinuously != !isPaused {
            scnView.rendersContinuously = !isPaused
        }
        if scnView.isPlaying != !isPaused {
            scnView.isPlaying = !isPaused
        }
        coordinator.reloadModelIfNeeded(in: scnView, modelURL: modelURL)
    }

    final class Coordinator: NSObject, SCNSceneRendererDelegate, @unchecked Sendable {
        let snapshotBox = AvatarRenderSnapshotBox()
        private let signalProviders: AvatarSceneSignalProviders
        private let onDiagnostic: @MainActor (String?) -> Void

        private let renderLock = NSLock()
        private let animator = AvatarAnimator(initialTime: ProcessInfo.processInfo.systemUptime)
        private var activeRig: any Avatar3DRig = Procedural3DAvatarRig()
        private var lastUpdateTime: TimeInterval?

        @MainActor private var requestedModelURL: URL?
        @MainActor private var loadGeneration: UInt64 = 0
        @MainActor private var loadTask: Task<Void, Never>?
        @MainActor private var wasPaused: Bool = true

        init(
            signalProviders: AvatarSceneSignalProviders,
            onDiagnostic: @escaping @MainActor (String?) -> Void
        ) {
            self.signalProviders = signalProviders
            self.onDiagnostic = onDiagnostic
        }

        @MainActor
        func configure(view: SCNView, modelURL: URL?) {
            requestedModelURL = modelURL
            loadTask?.cancel()
            loadTask = nil
            loadGeneration &+= 1
            let generation = loadGeneration

            if let modelURL {
                loadTask = Task { @MainActor [weak self, weak view] in
                    self?.onDiagnostic(nil)
                    let loadedRig: (any Avatar3DRig)? = await Task.detached(priority: .userInitiated) {
                        CustomUSDZAvatarRig(url: modelURL)
                    }.value
                    guard !Task.isCancelled,
                          let self,
                          let view,
                          self.loadGeneration == generation else { return }
                    if let loadedRig {
                        self.installRig(loadedRig, in: view)
                        self.onDiagnostic(loadedRig.diagnosticMessage)
                    } else {
                        self.installRig(Procedural3DAvatarRig(), in: view)
                        self.onDiagnostic("无法加载 3D 模型，已回退默认头像")
                    }
                    self.loadTask = nil
                }
            } else {
                installRig(Procedural3DAvatarRig(), in: view)
                Task { @MainActor [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    self.onDiagnostic(nil)
                }
            }
        }

        @MainActor
        func reloadModelIfNeeded(in view: SCNView, modelURL: URL?) {
            guard modelURL != requestedModelURL else { return }
            configure(view: view, modelURL: modelURL)
        }

        @MainActor
        func tearDown(view: SCNView) {
            loadTask?.cancel()
            loadTask = nil
            loadGeneration &+= 1
            requestedModelURL = nil

            view.rendersContinuously = false
            view.isPlaying = false
            view.delegate = nil
            view.scene = nil

            renderLock.lock()
            activeRig = Procedural3DAvatarRig()
            lastUpdateTime = nil
            renderLock.unlock()
        }

        @MainActor
        func setInitialPaused(_ paused: Bool) {
            wasPaused = paused
        }

        @MainActor
        func consumePauseTransition(isPaused: Bool) -> Bool {
            let transitioned = !wasPaused && isPaused
            wasPaused = isPaused
            return transitioned
        }

        @MainActor
        func resetToNeutralFrame(in view: SCNView) {
            let neutralPose = AvatarPoseFrame(
                blendShapes: [
                    .mouthSmileLeft: 0.06,
                    .mouthSmileRight: 0.06,
                ],
                blushAmount: 0.08
            )
            SCNTransaction.begin()
            SCNTransaction.animationDuration = 0
            renderLock.lock()
            animator.reset(now: ProcessInfo.processInfo.systemUptime)
            lastUpdateTime = nil
            activeRig.apply(pose: neutralPose)
            renderLock.unlock()
            SCNTransaction.commit()

            #if os(iOS)
            view.setNeedsDisplay()
            #elseif os(macOS)
            view.needsDisplay = true
            #endif
        }

        @MainActor
        private func installRig(_ rig: any Avatar3DRig, in view: SCNView) {
            renderLock.lock()
            activeRig = rig
            animator.reset(now: ProcessInfo.processInfo.systemUptime)
            lastUpdateTime = nil
            renderLock.unlock()
            view.scene = rig.scene
        }

        func renderer(_ renderer: any SCNSceneRenderer, updateAtTime time: TimeInterval) {
            let state = snapshotBox.get()
            guard !state.isPaused else { return }

            let now = ProcessInfo.processInfo.systemUptime
            let level = signalProviders.level()
            var viseme = signalProviders.viseme()
            if state.voiceState == .speaking, viseme == .silent {
                if level > 0.02 || state.hasSpokenSentence {
                    viseme = VoiceLipSyncAnalyzer.fallbackViseme(
                        level: level,
                        time: now,
                        sentence: state.hasSpokenSentence ? "speaking" : ""
                    )
                }
            }
            let expression = signalProviders.expression()

            renderLock.lock()
            let dt: TimeInterval
            if let last = lastUpdateTime {
                dt = max(0.001, time - last)
            } else {
                dt = 1.0 / 60.0
            }
            lastUpdateTime = time

            let pose = animator.step(
                dt: dt,
                voiceState: state.voiceState,
                viseme: viseme,
                audioLevel: level,
                expression: expression,
                now: now
            )
            activeRig.apply(pose: pose)
            renderLock.unlock()
        }
    }
}

// MARK: - 3D Rig Abstraction

private protocol Avatar3DRig: AnyObject, Sendable {
    var scene: SCNScene { get }
    var diagnosticMessage: String? { get }
    func apply(pose: AvatarPoseFrame)
}

private extension Avatar3DRig {
    var diagnosticMessage: String? { nil }
}

private func installStudioLightingAndCamera(in scene: SCNScene, cameraDistance: SceneScalar = 2.65, targetY: SceneScalar = 0.08) {
    let cameraNode = SCNNode()
    let camera = SCNCamera()
    camera.fieldOfView = 30
    camera.zNear = 0.1
    camera.zFar = 50
    cameraNode.camera = camera
    cameraNode.position = SCNVector3(0, targetY + 0.03, cameraDistance)
    cameraNode.look(at: SCNVector3(0, targetY, 0))
    scene.rootNode.addChildNode(cameraNode)

    let ambientNode = SCNNode()
    let ambientLight = SCNLight()
    ambientLight.type = .ambient
    ambientLight.intensity = 420
    ambientLight.color = PlatformColor(white: 1.0, alpha: 1.0)
    ambientNode.light = ambientLight
    scene.rootNode.addChildNode(ambientNode)

    let keyNode = SCNNode()
    let keyLight = SCNLight()
    keyLight.type = .directional
    keyLight.intensity = 900
    keyLight.color = PlatformColor(red: 1.0, green: 0.96, blue: 0.92, alpha: 1.0)
    keyNode.light = keyLight
    keyNode.position = SCNVector3(1.4, 1.8, 2.2)
    keyNode.look(at: SCNVector3(0, targetY, 0))
    scene.rootNode.addChildNode(keyNode)

    let rimNode = SCNNode()
    let rimLight = SCNLight()
    rimLight.type = .directional
    rimLight.intensity = 520
    rimLight.color = PlatformColor(red: 0.78, green: 0.87, blue: 1.0, alpha: 1.0)
    rimNode.light = rimLight
    rimNode.position = SCNVector3(-1.8, 0.8, -1.2)
    rimNode.look(at: SCNVector3(0, targetY, 0))
    scene.rootNode.addChildNode(rimNode)
}

// MARK: - Custom ARKit .usdz / .scn Rig

private final class CustomUSDZAvatarRig: Avatar3DRig, @unchecked Sendable {
    let scene: SCNScene
    let diagnosticMessage: String?
    private let morphTargets: [ARKitBlendShape: [(morpher: SCNMorpher, index: Int)]]
    private let headNode: SCNNode?
    private let headRestEuler: SCNVector3
    private let avatarContainer: SCNNode
    private let baseContainerY: SceneScalar

    init?(url: URL) {
        guard let loaded = try? SCNScene(url: url, options: [.checkConsistency: true]) else {
            return nil
        }

        // Clear any baked/idle SkelAnimation tracks so they cannot overwrite live morpher or head poses.
        loaded.rootNode.removeAllAnimations()
        loaded.rootNode.enumerateChildNodes { node, _ in
            node.removeAllAnimations()
        }

        let container = SCNNode()
        for child in loaded.rootNode.childNodes {
            container.addChildNode(child)
        }

        var discoveredTargets: [ARKitBlendShape: [(morpher: SCNMorpher, index: Int)]] = [:]
        var totalMorphTargetCount = 0
        var discoveredBoneHead: SCNNode?
        var discoveredMeshHead: SCNNode?
        var geometryBounds: (min: SCNVector3, max: SCNVector3)?
        var faceCandidates: [(bounds: (min: SCNVector3, max: SCNVector3), height: Double, matchedCount: Int)] = []

        container.enumerateChildNodes { node, _ in
            if let name = node.name?.lowercased(), Self.isHeadNodeName(name) {
                if node.geometry == nil {
                    if discoveredBoneHead == nil { discoveredBoneHead = node }
                } else if discoveredMeshHead == nil {
                    discoveredMeshHead = node
                }
            }
            var nodeMatchedMorphCount = 0
            if let morpher = node.morpher {
                // SceneKit drops USDZ morph-target meshes whose materials bind a normal map without morphed tangents.
                if let materials = node.geometry?.materials {
                    for material in materials where material.normal.contents != nil {
                        material.normal.contents = nil
                    }
                }
                totalMorphTargetCount += morpher.targets.count
                for (index, target) in morpher.targets.enumerated() {
                    guard let rawName = target.name,
                          let shape = ARKitBlendShape.matching(rawName) else {
                        continue
                    }
                    discoveredTargets[shape, default: []].append((morpher, index))
                    nodeMatchedMorphCount += 1
                }
            }
            if node.geometry != nil,
               let worldBox = Self.convertedBoundingBox(of: node, in: container) {
                geometryBounds = Self.unionBounds(geometryBounds, worldBox)
                if nodeMatchedMorphCount > 0 {
                    let h = Double(worldBox.max.y - worldBox.min.y)
                    if h > 0.001 {
                        faceCandidates.append((worldBox, h, nodeMatchedMorphCount))
                    }
                }
            }
        }

        // Frame the imported character cleanly in portrait upper-bust view, ignoring oversized
        // invisible armature/helper bones (e.g. VRoid rigs) that would shrink and push the face off-screen.
        let resolvedBounds = geometryBounds ?? container.boundingBox
        let minBound = resolvedBounds.min
        let maxBound = resolvedBounds.max
        let sizeX = Double(maxBound.x - minBound.x)
        let sizeY = Double(maxBound.y - minBound.y)
        let sizeZ = Double(maxBound.z - minBound.z)
        let maxDim = max(sizeX, max(sizeY, sizeZ))

        let scaleFactor: Double
        let centerX: Double
        let centerZ: Double
        let focusY: Double

        let primaryFace = sizeY > 0.001
            ? faceCandidates
                .filter { $0.height < sizeY * 0.45 && $0.height >= sizeY * 0.06 }
                .max { lhs, rhs in
                    if lhs.matchedCount != rhs.matchedCount {
                        return lhs.matchedCount < rhs.matchedCount
                    }
                    return lhs.height < rhs.height
                }
            : nil

        if let face = primaryFace {
            // Full-body character with a dedicated head/face mesh: frame around head + upper shoulders.
            let targetSpan = face.height * 2.35
            scaleFactor = targetSpan > 0.001 ? 0.72 / targetSpan : 1.0
            centerX = Double(face.bounds.min.x + face.bounds.max.x) * 0.5 * scaleFactor
            centerZ = Double(face.bounds.min.z + face.bounds.max.z) * 0.5 * scaleFactor
            let faceMidY = Double(face.bounds.min.y + face.bounds.max.y) * 0.5
            focusY = (faceMidY - face.height * 0.22) * scaleFactor
        } else {
            scaleFactor = maxDim > 0.001 ? 1.15 / maxDim : 1.0
            centerX = Double(minBound.x + maxBound.x) * 0.5 * scaleFactor
            centerZ = Double(minBound.z + maxBound.z) * 0.5 * scaleFactor
            let bias = sizeY > max(sizeX, sizeZ) * 1.15 ? 0.76 : 0.52
            focusY = (Double(minBound.y) + sizeY * bias) * scaleFactor
        }

        container.scale = SCNVector3(SceneScalar(scaleFactor), SceneScalar(scaleFactor), SceneScalar(scaleFactor))
        let containerY = SceneScalar(-focusY)
        container.position = SCNVector3(SceneScalar(-centerX), containerY, SceneScalar(-centerZ))

        let scene = SCNScene()
        scene.background.contents = PlatformColor.clear
        scene.rootNode.addChildNode(container)
        installStudioLightingAndCamera(in: scene, cameraDistance: 2.1, targetY: 0.05)

        let resolvedHead = discoveredBoneHead ?? discoveredMeshHead
        self.scene = scene
        self.morphTargets = discoveredTargets
        self.headNode = resolvedHead
        self.headRestEuler = resolvedHead?.eulerAngles ?? SCNVector3(0, 0, 0)
        self.avatarContainer = container
        self.baseContainerY = containerY
        self.diagnosticMessage = discoveredTargets.isEmpty
            ? "未识别到 ARKit 表情通道 (targets=\(totalMorphTargetCount))"
            : nil
    }

    func apply(pose: AvatarPoseFrame) {
        for (shape, targets) in morphTargets {
            let weight = CGFloat(pose.weight(for: shape))
            for entry in targets {
                entry.morpher.setWeight(weight, forTargetAt: entry.index)
            }
        }

        let pitch = SceneScalar(pose.headPitch)
        let yaw = SceneScalar(pose.headYaw)
        let roll = SceneScalar(pose.headRoll)

        if let headNode {
            headNode.eulerAngles = SCNVector3(
                headRestEuler.x + pitch,
                headRestEuler.y + yaw,
                headRestEuler.z + roll
            )
        } else {
            avatarContainer.eulerAngles = SCNVector3(pitch * 0.65, yaw * 0.65, roll * 0.65)
        }

        avatarContainer.position.y = baseContainerY + SceneScalar(pose.breathingOffset)
    }

    private static func isHeadNodeName(_ lowercased: String) -> Bool {
        let candidates = ["head", "mixamorig:head", "j_bip_c_head", "cc_base_head", "bip01_head"]
        if candidates.contains(lowercased) { return true }
        return lowercased.hasSuffix("_head") || lowercased.hasSuffix(":head") || lowercased.hasSuffix(".head")
    }

    private static func convertedBoundingBox(
        of node: SCNNode,
        in container: SCNNode
    ) -> (min: SCNVector3, max: SCNVector3)? {
        let (localMin, localMax) = node.boundingBox
        let dx = Double(localMax.x - localMin.x)
        let dy = Double(localMax.y - localMin.y)
        let dz = Double(localMax.z - localMin.z)
        guard dx.isFinite, dy.isFinite, dz.isFinite, (dx > 0 || dy > 0 || dz > 0) else {
            return nil
        }
        let corners = [
            SCNVector3(localMin.x, localMin.y, localMin.z),
            SCNVector3(localMax.x, localMin.y, localMin.z),
            SCNVector3(localMin.x, localMax.y, localMin.z),
            SCNVector3(localMax.x, localMax.y, localMin.z),
            SCNVector3(localMin.x, localMin.y, localMax.z),
            SCNVector3(localMax.x, localMin.y, localMax.z),
            SCNVector3(localMin.x, localMax.y, localMax.z),
            SCNVector3(localMax.x, localMax.y, localMax.z),
        ]
        var minX = Double.infinity
        var minY = Double.infinity
        var minZ = Double.infinity
        var maxX = -Double.infinity
        var maxY = -Double.infinity
        var maxZ = -Double.infinity
        for corner in corners {
            let p = node.convertPosition(corner, to: container)
            minX = min(minX, Double(p.x))
            minY = min(minY, Double(p.y))
            minZ = min(minZ, Double(p.z))
            maxX = max(maxX, Double(p.x))
            maxY = max(maxY, Double(p.y))
            maxZ = max(maxZ, Double(p.z))
        }
        return (
            SCNVector3(SceneScalar(minX), SceneScalar(minY), SceneScalar(minZ)),
            SCNVector3(SceneScalar(maxX), SceneScalar(maxY), SceneScalar(maxZ))
        )
    }

    private static func unionBounds(
        _ lhs: (min: SCNVector3, max: SCNVector3)?,
        _ rhs: (min: SCNVector3, max: SCNVector3)
    ) -> (min: SCNVector3, max: SCNVector3) {
        guard let lhs else { return rhs }
        return (
            SCNVector3(
                min(lhs.min.x, rhs.min.x),
                min(lhs.min.y, rhs.min.y),
                min(lhs.min.z, rhs.min.z)
            ),
            SCNVector3(
                max(lhs.max.x, rhs.max.x),
                max(lhs.max.y, rhs.max.y),
                max(lhs.max.z, rhs.max.z)
            )
        )
    }
}

// MARK: - Built-in Procedural Stylized 3D Avatar Rig

private final class Procedural3DAvatarRig: Avatar3DRig, @unchecked Sendable {
    let scene: SCNScene

    private let bustPivot = SCNNode()
    private let headPivot = SCNNode()

    private let leftIrisPivot = SCNNode()
    private let rightIrisPivot = SCNNode()
    private let leftEyelid = SCNNode()
    private let rightEyelid = SCNNode()
    private let leftBrow = SCNNode()
    private let rightBrow = SCNNode()

    private let leftCheek = SCNNode()
    private let rightCheek = SCNNode()
    private let leftBlushMaterial: SCNMaterial
    private let rightBlushMaterial: SCNMaterial

    private let mouthCavity = SCNNode()
    private let upperLip = SCNNode()
    private let lowerLip = SCNNode()
    private let leftMouthCorner = SCNNode()
    private let rightMouthCorner = SCNNode()

    init() {
        let scene = SCNScene()
        scene.background.contents = PlatformColor.clear
        installStudioLightingAndCamera(in: scene, cameraDistance: 2.45, targetY: 0.04)

        let skinMat = Self.pbrMaterial(color: PlatformColor(red: 0.96, green: 0.87, blue: 0.82, alpha: 1.0), roughness: 0.62)
        let hairMat = Self.pbrMaterial(color: PlatformColor(red: 0.11, green: 0.12, blue: 0.16, alpha: 1.0), roughness: 0.55)
        let coatMat = Self.pbrMaterial(color: PlatformColor(red: 0.17, green: 0.19, blue: 0.23, alpha: 1.0), roughness: 0.78)
        let innerShirtMat = Self.pbrMaterial(color: PlatformColor(red: 0.92, green: 0.91, blue: 0.89, alpha: 1.0), roughness: 0.82)
        let scleraMat = Self.pbrMaterial(color: PlatformColor(red: 0.99, green: 0.99, blue: 0.99, alpha: 1.0), roughness: 0.25)
        let irisMat = Self.pbrMaterial(color: PlatformColor(red: 0.14, green: 0.18, blue: 0.24, alpha: 1.0), roughness: 0.15)
        let catchlightMat = Self.emissiveMaterial(color: .white)
        let lipMat = Self.pbrMaterial(color: PlatformColor(red: 0.82, green: 0.45, blue: 0.44, alpha: 1.0), roughness: 0.46)
        let cavityMat = Self.pbrMaterial(color: PlatformColor(red: 0.28, green: 0.10, blue: 0.12, alpha: 1.0), roughness: 0.90)

        let blushColor = PlatformColor(red: 0.95, green: 0.48, blue: 0.50, alpha: 1.0)
        self.leftBlushMaterial = Self.pbrMaterial(color: blushColor, roughness: 0.85)
        self.rightBlushMaterial = Self.pbrMaterial(color: blushColor, roughness: 0.85)
        self.leftBlushMaterial.transparency = 0.08
        self.rightBlushMaterial.transparency = 0.08

        // Torso & Neck
        let shoulders = SCNNode(geometry: SCNCapsule(capRadius: 0.26, height: 0.96))
        shoulders.geometry?.firstMaterial = coatMat
        shoulders.eulerAngles = SCNVector3(0, 0, SceneScalar.pi / 2)
        shoulders.position = SCNVector3(0, -0.58, -0.02)
        shoulders.scale = SCNVector3(0.85, 1.0, 0.58)
        bustPivot.addChildNode(shoulders)

        let collar = SCNNode(geometry: SCNCylinder(radius: 0.145, height: 0.14))
        collar.geometry?.firstMaterial = innerShirtMat
        collar.position = SCNVector3(0, -0.37, 0.01)
        bustPivot.addChildNode(collar)

        let neck = SCNNode(geometry: SCNCylinder(radius: 0.115, height: 0.26))
        neck.geometry?.firstMaterial = skinMat
        neck.position = SCNVector3(0, -0.25, 0.0)
        bustPivot.addChildNode(neck)

        // Head
        headPivot.position = SCNVector3(0, 0.08, 0)
        bustPivot.addChildNode(headPivot)

        let cranium = SCNNode(geometry: SCNSphere(radius: 0.34))
        cranium.geometry?.firstMaterial = skinMat
        cranium.scale = SCNVector3(0.90, 1.06, 0.92)
        headPivot.addChildNode(cranium)

        // Ears
        for side in [-1.0, 1.0] {
            let ear = SCNNode(geometry: SCNSphere(radius: 0.065))
            ear.geometry?.firstMaterial = skinMat
            ear.scale = SCNVector3(0.45, 0.95, 0.65)
            ear.position = SCNVector3(SceneScalar(0.305 * side), -0.02, -0.02)
            headPivot.addChildNode(ear)
        }

        // Hair (back cap + side locks + textured bangs)
        let hairCap = SCNNode(geometry: SCNSphere(radius: 0.365))
        hairCap.geometry?.firstMaterial = hairMat
        hairCap.scale = SCNVector3(0.93, 1.06, 0.97)
        hairCap.position = SCNVector3(0, 0.055, -0.045)
        headPivot.addChildNode(hairCap)

        for side in [-1.0, 1.0] {
            let sideLock = SCNNode(geometry: SCNCapsule(capRadius: 0.065, height: 0.42))
            sideLock.geometry?.firstMaterial = hairMat
            sideLock.position = SCNVector3(SceneScalar(0.265 * side), 0.03, 0.06)
            sideLock.eulerAngles = SCNVector3(0.08, 0, SceneScalar(-0.14 * side))
            headPivot.addChildNode(sideLock)
        }

        let bangSpecs: [(x: Double, y: Double, z: Double, rz: Double, r: Double, h: Double)] = [
            (-0.15, 0.24, 0.23, 0.38, 0.058, 0.24),
            (-0.04, 0.26, 0.25, 0.14, 0.062, 0.26),
            (0.08, 0.25, 0.24, -0.22, 0.060, 0.25),
            (0.18, 0.22, 0.21, -0.44, 0.052, 0.22),
        ]
        for b in bangSpecs {
            let strand = SCNNode(geometry: SCNCapsule(capRadius: CGFloat(b.r), height: CGFloat(b.h)))
            strand.geometry?.firstMaterial = hairMat
            strand.position = SCNVector3(SceneScalar(b.x), SceneScalar(b.y), SceneScalar(b.z))
            strand.eulerAngles = SCNVector3(0.28, 0, SceneScalar(b.rz))
            headPivot.addChildNode(strand)
        }

        // Eyes & Eyelids
        Self.setupEye(
            side: -1,
            irisPivot: leftIrisPivot,
            eyelid: leftEyelid,
            parent: headPivot,
            scleraMat: scleraMat,
            irisMat: irisMat,
            catchlightMat: catchlightMat,
            eyelidMat: skinMat,
            lashMat: hairMat
        )
        Self.setupEye(
            side: 1,
            irisPivot: rightIrisPivot,
            eyelid: rightEyelid,
            parent: headPivot,
            scleraMat: scleraMat,
            irisMat: irisMat,
            catchlightMat: catchlightMat,
            eyelidMat: skinMat,
            lashMat: hairMat
        )

        // Brows
        for (side, browNode) in [(-1.0, leftBrow), (1.0, rightBrow)] {
            let browGeom = SCNCapsule(capRadius: 0.014, height: 0.125)
            browGeom.firstMaterial = hairMat
            browNode.geometry = browGeom
            browNode.eulerAngles = SCNVector3(0, 0, SceneScalar.pi / 2 + SceneScalar(-0.08 * side))
            browNode.position = SCNVector3(SceneScalar(0.115 * side), 0.12, 0.285)
            headPivot.addChildNode(browNode)
        }

        // Nose
        let nose = SCNNode(geometry: SCNCapsule(capRadius: 0.022, height: 0.085))
        nose.geometry?.firstMaterial = skinMat
        nose.position = SCNVector3(0, -0.02, 0.315)
        nose.eulerAngles = SCNVector3(-0.18, 0, 0)
        headPivot.addChildNode(nose)

        // Cheeks (for puffCheeks & shy blush)
        for (side, cheekNode, blushMat) in [
            (-1.0, leftCheek, leftBlushMaterial),
            (1.0, rightCheek, rightBlushMaterial),
        ] {
            let cheekGeom = SCNSphere(radius: 0.075)
            cheekGeom.firstMaterial = skinMat
            cheekNode.geometry = cheekGeom
            cheekNode.scale = SCNVector3(1.1, 0.85, 0.6)
            cheekNode.position = SCNVector3(SceneScalar(0.145 * side), -0.075, 0.245)
            headPivot.addChildNode(cheekNode)

            let blush = SCNNode(geometry: SCNSphere(radius: 0.055))
            blush.geometry?.firstMaterial = blushMat
            blush.scale = SCNVector3(1.25, 0.72, 0.25)
            blush.position = SCNVector3(SceneScalar(0.155 * side), -0.055, 0.275)
            headPivot.addChildNode(blush)
        }

        // Mouth group
        let cavityGeom = SCNSphere(radius: 0.052)
        cavityGeom.firstMaterial = cavityMat
        mouthCavity.geometry = cavityGeom
        mouthCavity.position = SCNVector3(0, -0.145, 0.275)
        mouthCavity.scale = SCNVector3(1.25, 0.08, 0.45)
        headPivot.addChildNode(mouthCavity)

        let upperLipGeom = SCNCapsule(capRadius: 0.015, height: 0.115)
        upperLipGeom.firstMaterial = lipMat
        upperLip.geometry = upperLipGeom
        upperLip.eulerAngles = SCNVector3(0, 0, SceneScalar.pi / 2)
        upperLip.position = SCNVector3(0, -0.132, 0.295)
        headPivot.addChildNode(upperLip)

        let lowerLipGeom = SCNCapsule(capRadius: 0.017, height: 0.110)
        lowerLipGeom.firstMaterial = lipMat
        lowerLip.geometry = lowerLipGeom
        lowerLip.eulerAngles = SCNVector3(0, 0, SceneScalar.pi / 2)
        lowerLip.position = SCNVector3(0, -0.156, 0.292)
        headPivot.addChildNode(lowerLip)

        for (side, corner) in [(-1.0, leftMouthCorner), (1.0, rightMouthCorner)] {
            let cornerGeom = SCNSphere(radius: 0.014)
            cornerGeom.firstMaterial = lipMat
            corner.geometry = cornerGeom
            corner.position = SCNVector3(SceneScalar(0.052 * side), -0.144, 0.285)
            headPivot.addChildNode(corner)
        }

        scene.rootNode.addChildNode(bustPivot)
        self.scene = scene
    }

    func apply(pose: AvatarPoseFrame) {
        // Head & breathing
        headPivot.eulerAngles = SCNVector3(
            SceneScalar(pose.headPitch),
            SceneScalar(pose.headYaw),
            SceneScalar(pose.headRoll)
        )
        bustPivot.position.y = SceneScalar(pose.breathingOffset)

        // Eyes: blink + squint + gaze
        let leftBlink = min(max(pose.weight(for: .eyeBlinkLeft) + pose.weight(for: .eyeSquintLeft) * 0.35, 0), 1)
        let rightBlink = min(max(pose.weight(for: .eyeBlinkRight) + pose.weight(for: .eyeSquintRight) * 0.35, 0), 1)
        let leftWide = pose.weight(for: .eyeWideLeft)
        let rightWide = pose.weight(for: .eyeWideRight)

        leftEyelid.scale.y = SceneScalar(max(0.08, 0.12 + leftBlink * 1.15 - leftWide * 0.06))
        leftEyelid.position.y = SceneScalar(0.085 - leftBlink * 0.042 + leftWide * 0.015)

        rightEyelid.scale.y = SceneScalar(max(0.08, 0.12 + rightBlink * 1.15 - rightWide * 0.06))
        rightEyelid.position.y = SceneScalar(0.085 - rightBlink * 0.042 + rightWide * 0.015)

        let gazeY = (pose.weight(for: .eyeLookUpLeft) + pose.weight(for: .eyeLookUpRight)) * 0.5
            - (pose.weight(for: .eyeLookDownLeft) + pose.weight(for: .eyeLookDownRight)) * 0.5
        let gazeX = (pose.weight(for: .eyeLookOutRight) - pose.weight(for: .eyeLookInRight))
            + (pose.weight(for: .eyeLookInLeft) - pose.weight(for: .eyeLookOutLeft))

        let offsetX = SceneScalar(gazeX * 0.012)
        let offsetY = SceneScalar(gazeY * 0.012)
        leftIrisPivot.position = SCNVector3(offsetX, offsetY, 0.036)
        rightIrisPivot.position = SCNVector3(offsetX, offsetY, 0.036)

        // Brows
        let browLiftL = pose.weight(for: .browInnerUp) * 0.018 + pose.weight(for: .browOuterUpLeft) * 0.014
        let browLiftR = pose.weight(for: .browInnerUp) * 0.018 + pose.weight(for: .browOuterUpRight) * 0.014
        leftBrow.position.y = SceneScalar(0.12 + browLiftL)
        rightBrow.position.y = SceneScalar(0.12 + browLiftR)
        leftBrow.eulerAngles.z = SceneScalar.pi / 2 + SceneScalar(0.08 + pose.weight(for: .browInnerUp) * 0.18)
        rightBrow.eulerAngles.z = SceneScalar.pi / 2 + SceneScalar(-0.08 - pose.weight(for: .browInnerUp) * 0.18)

        // Cheeks & blush
        let cheekPuff = pose.weight(for: .cheekPuff)
        let cheekScale = SceneScalar(1.0 + cheekPuff * 0.42)
        leftCheek.scale = SCNVector3(1.1 * cheekScale, 0.85 * cheekScale, 0.6 + SceneScalar(cheekPuff * 0.65))
        rightCheek.scale = SCNVector3(1.1 * cheekScale, 0.85 * cheekScale, 0.6 + SceneScalar(cheekPuff * 0.65))

        let blushAlpha = CGFloat(min(max(pose.blushAmount, 0.04), 0.72))
        leftBlushMaterial.transparency = blushAlpha
        rightBlushMaterial.transparency = blushAlpha

        // Mouth articulation
        let jaw = pose.weight(for: .jawOpen)
        let funnel = pose.weight(for: .mouthFunnel)
        let pucker = pose.weight(for: .mouthPucker)
        let stretch = (pose.weight(for: .mouthStretchLeft) + pose.weight(for: .mouthStretchRight)) * 0.5
        let smile = (pose.weight(for: .mouthSmileLeft) + pose.weight(for: .mouthSmileRight)) * 0.5
        let frown = (pose.weight(for: .mouthFrownLeft) + pose.weight(for: .mouthFrownRight)) * 0.5

        let widthFactor = max(0.55, 1.0 + stretch * 0.35 + smile * 0.25 - pucker * 0.42 - funnel * 0.25)
        let heightOpen = max(0.06, jaw * 0.88 + funnel * 0.28)

        mouthCavity.scale = SCNVector3(
            SceneScalar(1.25 * widthFactor),
            SceneScalar(heightOpen),
            0.45
        )
        mouthCavity.position.y = SceneScalar(-0.144 - jaw * 0.016)

        upperLip.position.y = SceneScalar(-0.132 + smile * 0.005 + funnel * 0.005)
        upperLip.scale = SCNVector3(SceneScalar(1.0 + pucker * 0.25), SceneScalar(widthFactor), SceneScalar(1.0 + pucker * 0.35))

        lowerLip.position.y = SceneScalar(-0.152 - jaw * 0.048 - funnel * 0.014)
        lowerLip.scale = SCNVector3(SceneScalar(1.0 + pucker * 0.25), SceneScalar(widthFactor), SceneScalar(1.0 + pucker * 0.35))

        let cornerY = SceneScalar(-0.144 + smile * 0.018 - frown * 0.014 - jaw * 0.010)
        let cornerX = 0.052 * Double(widthFactor)
        leftMouthCorner.position = SCNVector3(SceneScalar(-cornerX), cornerY, 0.285)
        rightMouthCorner.position = SCNVector3(SceneScalar(cornerX), cornerY, 0.285)
    }

    private static func setupEye(
        side: Double,
        irisPivot: SCNNode,
        eyelid: SCNNode,
        parent: SCNNode,
        scleraMat: SCNMaterial,
        irisMat: SCNMaterial,
        catchlightMat: SCNMaterial,
        eyelidMat: SCNMaterial,
        lashMat: SCNMaterial
    ) {
        let eyeAnchor = SCNNode()
        eyeAnchor.position = SCNVector3(SceneScalar(0.112 * side), 0.042, 0.258)

        let sclera = SCNNode(geometry: SCNSphere(radius: 0.048))
        sclera.geometry?.firstMaterial = scleraMat
        sclera.scale = SCNVector3(1.05, 0.92, 0.72)
        eyeAnchor.addChildNode(sclera)

        let iris = SCNNode(geometry: SCNSphere(radius: 0.025))
        iris.geometry?.firstMaterial = irisMat
        iris.scale = SCNVector3(1.0, 1.05, 0.45)
        irisPivot.addChildNode(iris)

        let catchlight = SCNNode(geometry: SCNSphere(radius: 0.006))
        catchlight.geometry?.firstMaterial = catchlightMat
        catchlight.position = SCNVector3(0.009, 0.009, 0.012)
        irisPivot.addChildNode(catchlight)

        irisPivot.position = SCNVector3(0, 0, 0.036)
        eyeAnchor.addChildNode(irisPivot)

        let lidGeom = SCNCapsule(capRadius: 0.048, height: 0.115)
        lidGeom.firstMaterial = eyelidMat
        eyelid.geometry = lidGeom
        eyelid.eulerAngles = SCNVector3(0, 0, SceneScalar.pi / 2)
        eyelid.position = SCNVector3(SceneScalar(0.112 * side), 0.085, 0.276)
        eyelid.scale = SCNVector3(1.0, 0.12, 0.55)

        let lash = SCNNode(geometry: SCNCapsule(capRadius: 0.008, height: 0.105))
        lash.geometry?.firstMaterial = lashMat
        lash.position = SCNVector3(0, -0.042, 0.035)
        eyelid.addChildNode(lash)

        parent.addChildNode(eyeAnchor)
        parent.addChildNode(eyelid)
    }

    private static func pbrMaterial(color: PlatformColor, roughness: Double) -> SCNMaterial {
        let mat = SCNMaterial()
        mat.lightingModel = .physicallyBased
        mat.diffuse.contents = color
        mat.roughness.contents = NSNumber(value: roughness)
        mat.metalness.contents = NSNumber(value: 0.0)
        return mat
    }

    private static func emissiveMaterial(color: PlatformColor) -> SCNMaterial {
        let mat = SCNMaterial()
        mat.lightingModel = .constant
        mat.diffuse.contents = color
        return mat
    }
}
#else
@MainActor
public final class Builtin3DAvatarEngine: AvatarEngine {
    public let kind: AvatarEngineKind = .builtin3D
    public let displayName: String = AvatarEngineKind.builtin3D.displayName
    public let isReady: Bool = false
    public let unavailableReason: String? = "SceneKit is unavailable on this platform."

    public init() {}

    public func makeStageView(context: AvatarStageRenderContext) -> AnyView {
        AnyView(
            VStack(spacing: Theme.Space.sm) {
                Image(systemName: "cube.transparent")
                    .font(.largeTitle)
                    .foregroundStyle(Theme.textTertiary)
                Text("SceneKit unavailable")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        )
    }
}
#endif
