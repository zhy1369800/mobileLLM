// SPDX-License-Identifier: MIT

import AppUI
import SwiftUI
import UniformTypeIdentifiers

/// Manage digital human avatars, pluggable rendering backends (`builtin3D` / future local lip-sync /
/// future remote API), imported ARKit `.usdz` 3D models, and optional thinking/working context clips.
struct AvatarManageSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var container: AppContainer

    @State private var showCreateForm = false
    @State private var draftName: String = ""
    @State private var stagedModelURL: URL?
    @State private var stagedModelDisplayName: String?
    @State private var stagedVideoURL: URL?
    @State private var stagedVideoDisplayName: String?
    @State private var stagedPortraitURL: URL?
    @State private var stagedPortraitDisplayName: String?
    @State private var stagedIdleVideoURL: URL?
    @State private var stagedIdleVideoDisplayName: String?
    @State private var selectedVoiceID: String = ""
    @State private var selectedSkillID: UUID?

    @State private var remoteTokenDraft: String = ""
    @State private var hasLoadedRemoteToken = false
    @State private var isTestingHealth = false
    @State private var healthStatusText: String?
    @State private var healthStatusIsOK = false
    @FocusState private var isRemoteTokenFocused: Bool

    @State private var activeImporterTarget: ImporterTarget?
    @State private var showFileImporter = false
    @State private var importerTypes: [UTType] = [.usdz]
    @State private var isImportingFile = false
    @State private var importGeneration: UInt64 = 0
    @State private var importTask: Task<Void, Never>?
    @State private var statusError: String?

    private enum ImporterTarget {
        case newModel
        case newThinkingVideo
        case newPortrait
        case newIdleVideo
        case existingModel(String)
        case existingThinkingVideo(String)
        case existingPortrait(String)
        case existingIdleVideo(String)
    }

    private var settings: AppSettings { container.settings }
    private var store: AvatarStore { container.avatars }
    private var controller: AvatarController { container.avatarController }

    private static let modelContentTypes: [UTType] = [
        .usdz,
        UTType(filenameExtension: "scn") ?? .data,
        UTType(filenameExtension: "usd") ?? .data,
    ]

    private static let videoContentTypes: [UTType] = [
        .mpeg4Movie,
        .quickTimeMovie,
        .movie,
    ]

    private static let imageContentTypes: [UTType] = [
        .jpeg,
        .png,
        .heic,
        .heif,
        UTType(filenameExtension: "webp") ?? .image,
    ]

    private var is3DEngine: Bool { settings.avatarEngineKind == .builtin3D }
    private var isRemoteEngine: Bool { settings.avatarEngineKind == .remoteStream }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.xl) {
                engineSection
                if is3DEngine || isRemoteEngine {
                    expressionPreviewSection
                }
                profilesSection
                if isImportingFile {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在导入资源文件…")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .padding(.horizontal, 4)
                }
                createProfileSection
            }
            .frame(maxWidth: Theme.Layout.form, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(Theme.Space.lg)
        }
        .background(Theme.bg)
        .navigationTitle("数字人管理")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") {
                    commitRemoteTokenIfNeeded()
                    dismiss()
                }
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: importerTypes,
            allowsMultipleSelection: false
        ) { result in
            handleFileImport(result)
        }
        .alert(
            "操作失败",
            isPresented: Binding(get: { statusError != nil }, set: { if !$0 { statusError = nil } })
        ) {
            Button("好", role: .cancel) { statusError = nil }
        } message: {
            Text(statusError ?? "")
        }
        .onAppear {
            if !hasLoadedRemoteToken {
                remoteTokenDraft = container.remoteAvatarAPIKey()
                hasLoadedRemoteToken = true
            }
        }
        .onDisappear {
            commitRemoteTokenIfNeeded()
            importTask?.cancel()
            importTask = nil
            cleanupStagedModel()
            cleanupStagedVideo()
            cleanupStagedPortrait()
            cleanupStagedIdleVideo()
        }
    }

    // MARK: - Extensible Engine Selector

    private var engineSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("RENDERING ENGINE")
                .font(.caption2.weight(.bold))
                .tracking(0.6)
                .foregroundStyle(Theme.textTertiary)
                .padding(.horizontal, 4)

            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Segmented(
                    selection: Binding(
                        get: { settings.avatarEngineKind },
                        set: { settings.avatarEngineKind = $0 }
                    ),
                    options: AvatarEngineKind.allCases
                ) { $0.shortLabel }

                let currentEngine = controller.engine(for: settings.avatarEngineKind)
                HStack(spacing: Theme.Space.sm) {
                    Circle()
                        .fill(currentEngine.isReady ? Theme.fitGreen : Theme.fitAmber)
                        .frame(width: 8, height: 8)
                    Text(currentEngine.isReady ? "已就绪" : (currentEngine.unavailableReason ?? "扩展槽位（未接入外部引擎）"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(currentEngine.isReady ? Theme.fitGreen : Theme.fitAmber)
                    Spacer()
                }

                Text(settings.avatarEngineKind.summary)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                if settings.avatarEngineKind == .localLipSync {
                    Divider().background(Theme.hairline)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("端侧嘴型模型路径（预留）")
                            .font(.caption)
                            .foregroundStyle(Theme.textTertiary)
                        TextField(
                            "例如：/path/to/MouthGenerator.mlpackage",
                            text: Binding(
                                get: { settings.localLipSyncModelPath },
                                set: { settings.localLipSyncModelPath = $0 }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.subheadline)
                    }
                } else if settings.avatarEngineKind == .remoteStream {
                    Divider().background(Theme.hairline)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Ditto 服务地址（HTTP / WebSocket）")
                            .font(.caption)
                            .foregroundStyle(Theme.textTertiary)
                        TextField(
                            "http://192.168.1.10:8765",
                            text: Binding(
                                get: { settings.remoteAvatarBaseURL },
                                set: {
                                    settings.remoteAvatarBaseURL = $0
                                    healthStatusText = nil
                                }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.subheadline)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                        .autocorrectionDisabled()

                        Text("鉴权 Token（Bearer Key，保存于系统 Keychain）")
                            .font(.caption)
                            .foregroundStyle(Theme.textTertiary)
                        HStack(spacing: Theme.Space.xs) {
                            SecureField("可选，输入服务端设置的 AVATAR_API_TOKEN", text: $remoteTokenDraft)
                                .textFieldStyle(.roundedBorder)
                                .font(.subheadline)
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                                .autocorrectionDisabled()
                                .focused($isRemoteTokenFocused)
                                .onSubmit {
                                    commitRemoteTokenIfNeeded()
                                }
                                .onChange(of: isRemoteTokenFocused) { _, focused in
                                    if !focused {
                                        commitRemoteTokenIfNeeded()
                                    }
                                }
                                .onChange(of: remoteTokenDraft) { _, _ in
                                    healthStatusText = nil
                                }

                            if !remoteTokenDraft.isEmpty {
                                Button {
                                    remoteTokenDraft = ""
                                    commitRemoteTokenIfNeeded()
                                    healthStatusText = nil
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(Theme.textTertiary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("清空鉴权 Token")
                            }
                        }

                        Text("Ditto 角色 / 模型标识（可选）")
                            .font(.caption)
                            .foregroundStyle(Theme.textTertiary)
                        TextField(
                            "例如：ditto-portrait-v1",
                            text: Binding(
                                get: { settings.remoteAvatarModelID },
                                set: { settings.remoteAvatarModelID = $0 }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.subheadline)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()

                        HStack(spacing: Theme.Space.sm) {
                            Button {
                                runRemoteHealthCheck()
                            } label: {
                                HStack(spacing: 6) {
                                    if isTestingHealth {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Image(systemName: "bolt.horizontal.circle")
                                    }
                                    Text(isTestingHealth ? "正在检测…" : "测试连接与鉴权")
                                }
                                .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.bordered)
                            .disabled(isTestingHealth || settings.remoteAvatarBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                            if let healthStatusText {
                                Text(healthStatusText)
                                    .font(.caption)
                                    .foregroundStyle(healthStatusIsOK ? Theme.fitGreen : Theme.danger)
                                    .lineLimit(2)
                            }
                        }
                        .padding(.top, 2)
                    }
                }

                if !currentEngine.isReady {
                    Text(
                        settings.avatarEngineKind == .remoteStream
                            ? "需搭配 Tools/ditto_avatar_server 服务端运行，支持 --mode mock 联调与 --mode ditto GPU 推理。"
                            : "当前模式为扩展预留槽位，需先配置对应后端才能驱动数字人舞台；如需立即体验请切回「原生 3D」。"
                    )
                    .font(.caption2)
                    .foregroundStyle(Theme.fitAmber)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .studioCard()
        }
    }

    // MARK: - Expression Preview

    private var expressionPreviewSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("MICRO-EXPRESSIONS")
                .font(.caption2.weight(.bold))
                .tracking(0.6)
                .foregroundStyle(Theme.textTertiary)
                .padding(.horizontal, 4)

            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Theme.Space.xs) {
                        ForEach(AvatarExpression.allCases) { expression in
                            let isActive = controller.currentExpression?.expression == expression
                            Button {
                                controller.triggerExpression(expression)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: expression.systemImage)
                                        .font(.caption)
                                    Text(expression.displayName)
                                        .font(.caption.weight(.medium))
                                }
                                .foregroundStyle(isActive ? Theme.onAccent : Theme.textPrimary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(isActive ? Theme.accent : Theme.surface2, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Text("支持在「设置 → 工具」开启「Avatar expressions」后，由对话中的大模型自动调用微表情。")
                    .font(.caption)
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .studioCard()
        }
    }

    // MARK: - Saved Profiles

    private var profilesSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("AVATAR PROFILES")
                .font(.caption2.weight(.bold))
                .tracking(0.6)
                .foregroundStyle(Theme.textTertiary)
                .padding(.horizontal, 4)

            VStack(spacing: Theme.Space.sm) {
                ForEach(store.profiles) { profile in
                    profileRow(profile)
                }
            }
        }
    }

    private func profileRow(_ profile: AvatarProfile) -> some View {
        let isSelected = controller.activeProfile.id == profile.id

        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack(spacing: Theme.Space.sm) {
                Button {
                    controller.selectProfile(profile.id, chat: container.chat)
                } label: {
                    HStack(spacing: Theme.Space.sm) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(isSelected ? Theme.accent : Theme.textTertiary)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(profile.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Theme.textPrimary)
                                if profile.isBuiltin {
                                    Text("默认")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(Theme.accent)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Theme.accentSoft, in: Capsule())
                                }
                            }
                            Text(profileSubtitle(profile))
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                            profileBindingBadges(profile)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if !profile.isBuiltin {
                    Button(role: .destructive) {
                        do {
                            try store.delete(id: profile.id)
                        } catch {
                            statusError = error.localizedDescription
                        }
                    } label: {
                        Image(systemName: "trash")
                            .font(.subheadline)
                            .foregroundStyle(Theme.danger)
                            .padding(6)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Delete \(profile.name)")
                }
            }

            Divider().background(Theme.hairline)

            if is3DEngine {
                HStack(spacing: Theme.Space.sm) {
                    Button {
                        activeImporterTarget = .existingModel(profile.id)
                        importerTypes = Self.modelContentTypes
                        showFileImporter = true
                    } label: {
                        Label(
                            profile.hasCustom3DModel ? "替换 .usdz 模型" : "导入 .usdz 模型",
                            systemImage: "cube"
                        )
                        .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .disabled(isImportingFile)

                    if profile.hasCustom3DModel {
                        Button {
                            do {
                                try store.removeCustomModel(profileID: profile.id)
                            } catch {
                                statusError = error.localizedDescription
                            }
                        } label: {
                            Text("重置")
                                .font(.caption)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Theme.textSecondary)
                    }

                    Spacer()

                    thinkingVideoControls(for: profile)
                }
            } else {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    HStack(spacing: Theme.Space.sm) {
                        Button {
                            activeImporterTarget = .existingPortrait(profile.id)
                            importerTypes = Self.imageContentTypes
                            showFileImporter = true
                        } label: {
                            Label(
                                profile.hasPortraitImage ? "替换人像底图" : "导入人像底图",
                                systemImage: "photo"
                            )
                            .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .disabled(isImportingFile)

                        if profile.hasPortraitImage {
                            Button {
                                do {
                                    try store.removePortraitImage(profileID: profile.id)
                                } catch {
                                    statusError = error.localizedDescription
                                }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(Theme.textTertiary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("移除人像底图")
                        }

                        Button {
                            activeImporterTarget = .existingIdleVideo(profile.id)
                            importerTypes = Self.videoContentTypes
                            showFileImporter = true
                        } label: {
                            Label(
                                profile.hasIdleVideo ? "替换待机视频" : "待机呼吸视频",
                                systemImage: "play.circle"
                            )
                            .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .disabled(isImportingFile)

                        if profile.hasIdleVideo {
                            Button {
                                do {
                                    try store.removeIdleVideo(profileID: profile.id)
                                } catch {
                                    statusError = error.localizedDescription
                                }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(Theme.textTertiary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("移除待机呼吸视频")
                        }

                        Spacer(minLength: 0)
                    }

                    HStack(spacing: Theme.Space.sm) {
                        thinkingVideoControls(for: profile)
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .studioCard()
        .overlay(
            RoundedRectangle(cornerRadius: Theme.corner, style: .continuous)
                .strokeBorder(isSelected ? Theme.accent.opacity(0.6) : .clear, lineWidth: 1.2)
        )
    }

    private func profileSubtitle(_ profile: AvatarProfile) -> String {
        var parts: [String] = []
        if is3DEngine {
            if profile.hasCustom3DModel {
                let displayName = profile.modelDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines)
                parts.append((displayName?.isEmpty == false ? displayName : nil) ?? "已绑定自定义 3D (.usdz)")
            } else {
                parts.append("内置程序化 3D 头像")
            }
        } else {
            parts.append(profile.hasPortraitImage ? "已导入 AI 人像底图" : "使用服务端默认形象")
        }
        if !is3DEngine && profile.hasIdleVideo {
            parts.append("含待机呼吸视频")
        }
        if profile.hasThinkingVideo {
            parts.append("含思考情境视频")
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func thinkingVideoControls(for profile: AvatarProfile) -> some View {
        Button {
            activeImporterTarget = .existingThinkingVideo(profile.id)
            importerTypes = Self.videoContentTypes
            showFileImporter = true
        } label: {
            Label(
                profile.hasThinkingVideo ? "替换思考视频" : "思考情境视频",
                systemImage: "film"
            )
            .font(.caption.weight(.medium))
        }
        .buttonStyle(.bordered)
        .disabled(isImportingFile)

        if profile.hasThinkingVideo {
            Button {
                do {
                    try store.removeThinkingVideo(profileID: profile.id)
                } catch {
                    statusError = error.localizedDescription
                }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(Theme.textTertiary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("移除思考视频")
        }
    }

    @ViewBuilder
    private func profileBindingBadges(_ profile: AvatarProfile) -> some View {
        let voiceName = resolvedVoiceName(for: profile.preferredVoiceID)
        let skillLabel = resolvedSkillLabel(for: profile.preferredSkillID)
        if voiceName != nil || skillLabel != nil {
            HStack(spacing: 6) {
                if let voiceName {
                    Label(voiceName, systemImage: "waveform")
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Theme.bg, in: Capsule())
                        .lineLimit(1)
                }
                if let skillLabel {
                    Label(skillLabel, systemImage: "sparkles")
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Theme.bg, in: Capsule())
                        .lineLimit(1)
                }
            }
            .padding(.top, 2)
        }
    }

    private func resolvedVoiceName(for voiceID: String?) -> String? {
        guard let voiceID = voiceID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !voiceID.isEmpty else {
            return nil
        }
        return container.voiceClones.profiles.first(where: { $0.id == voiceID })?.name ?? voiceID
    }

    private func resolvedSkillLabel(for skillID: UUID?) -> String? {
        guard let skillID,
              let skill = container.skills.skills.first(where: { $0.id == skillID }) else {
            return nil
        }
        return "\(skill.emoji) \(skill.name)"
    }

    // MARK: - Create New Profile

    private var createProfileSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if showCreateForm {
                HStack {
                    Text("NEW AVATAR")
                        .font(.caption2.weight(.bold))
                        .tracking(0.6)
                        .foregroundStyle(Theme.textTertiary)
                    Spacer()
                    Button("收起") {
                        withAnimation(Motion.select) {
                            showCreateForm = false
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 4)

                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    TextField("角色名称（如：林溪、工作搭子）", text: $draftName)
                        .textFieldStyle(.roundedBorder)
                        .font(.subheadline)

                    if is3DEngine {
                        HStack(spacing: Theme.Space.sm) {
                            Button {
                                activeImporterTarget = .newModel
                                importerTypes = Self.modelContentTypes
                                showFileImporter = true
                            } label: {
                                Label(
                                    stagedModelDisplayName ?? "选择 ARKit .usdz 模型（可选）",
                                    systemImage: "cube"
                                )
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            }
                            .buttonStyle(.bordered)
                            .disabled(isImportingFile)

                            if stagedModelURL != nil {
                                Button { cleanupStagedModel() } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(Theme.textTertiary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if !is3DEngine {
                        HStack(spacing: Theme.Space.sm) {
                            Button {
                                activeImporterTarget = .newPortrait
                                importerTypes = Self.imageContentTypes
                                showFileImporter = true
                            } label: {
                                Label(
                                    stagedPortraitDisplayName ?? "选择 AI 人像底图（可选 .jpg/.png）",
                                    systemImage: "photo"
                                )
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            }
                            .buttonStyle(.bordered)
                            .disabled(isImportingFile)

                            if stagedPortraitURL != nil {
                                Button { cleanupStagedPortrait() } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(Theme.textTertiary)
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        HStack(spacing: Theme.Space.sm) {
                            Button {
                                activeImporterTarget = .newIdleVideo
                                importerTypes = Self.videoContentTypes
                                showFileImporter = true
                            } label: {
                                Label(
                                    stagedIdleVideoDisplayName ?? "选择待机呼吸视频（可选 5s 循环 .mp4）",
                                    systemImage: "play.circle"
                                )
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            }
                            .buttonStyle(.bordered)
                            .disabled(isImportingFile)

                            if stagedIdleVideoURL != nil {
                                Button { cleanupStagedIdleVideo() } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(Theme.textTertiary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    HStack(spacing: Theme.Space.sm) {
                        Button {
                            activeImporterTarget = .newThinkingVideo
                            importerTypes = Self.videoContentTypes
                            showFileImporter = true
                        } label: {
                            Label(
                                stagedVideoDisplayName ?? "选择思考/工作短视频（可选 .mp4）",
                                systemImage: "film"
                            )
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isImportingFile)

                        if stagedVideoURL != nil {
                            Button { cleanupStagedVideo() } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(Theme.textTertiary)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    if !container.voiceClones.profiles.isEmpty {
                        Picker("专属音色", selection: $selectedVoiceID) {
                            Text("跟随当前设置").tag("")
                            ForEach(container.voiceClones.profiles) { clone in
                                Text(clone.name).tag(clone.id)
                            }
                        }
                        .font(.subheadline)
                    }

                    if !container.skills.skills.isEmpty {
                        Picker("专属人设", selection: $selectedSkillID) {
                            Text("不自动切换").tag(UUID?.none)
                            ForEach(container.skills.skills) { skill in
                                Text("\(skill.emoji) \(skill.name)").tag(Optional(skill.id))
                            }
                        }
                        .font(.subheadline)
                    }

                    Button {
                        createProfile()
                    } label: {
                        Text("添加并启用数字人")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.onAccent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(isImportingFile || draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .opacity((isImportingFile || draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) ? 0.45 : 1.0)
                }
                .studioCard()
            } else {
                Button {
                    withAnimation(Motion.select) {
                        showCreateForm = true
                    }
                } label: {
                    Label("新建数字人角色", systemImage: "plus.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.corner, style: .continuous)
                                .strokeBorder(Theme.hairline)
                        )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Actions

    private func createProfile() {
        do {
            let profile = try store.addProfile(
                name: draftName,
                modelSourceURL: is3DEngine ? stagedModelURL : nil,
                modelDisplayName: is3DEngine ? stagedModelDisplayName : nil,
                thinkingVideoSourceURL: stagedVideoURL,
                preferredVoiceID: selectedVoiceID.isEmpty ? nil : selectedVoiceID,
                preferredSkillID: selectedSkillID,
                portraitSourceURL: stagedPortraitURL,
                idleVideoSourceURL: is3DEngine ? nil : stagedIdleVideoURL
            )
            controller.selectProfile(profile.id, chat: container.chat)
            draftName = ""
            cleanupStagedModel()
            cleanupStagedVideo()
            cleanupStagedPortrait()
            cleanupStagedIdleVideo()
            selectedVoiceID = ""
            selectedSkillID = nil
            withAnimation(Motion.select) {
                showCreateForm = false
            }
        } catch {
            statusError = error.localizedDescription
        }
    }

    private func commitRemoteTokenIfNeeded() {
        guard hasLoadedRemoteToken else { return }
        container.saveRemoteAvatarAPIKey(remoteTokenDraft)
    }

    private func runRemoteHealthCheck() {
        let baseURL = settings.remoteAvatarBaseURL
        let token = remoteTokenDraft
        commitRemoteTokenIfNeeded()
        isTestingHealth = true
        healthStatusText = nil
        Task { @MainActor in
            let result = await RemoteAvatarProtocol.checkHealth(baseURL: baseURL, apiKey: token)
            isTestingHealth = false
            switch result {
            case .success(let summary):
                healthStatusIsOK = true
                healthStatusText = summary
            case .failure(let error):
                healthStatusIsOK = false
                healthStatusText = error.localizedDescription
            }
        }
    }

    private func cleanupStagedModel() {
        if let url = stagedModelURL {
            try? FileManager.default.removeItem(at: url)
            stagedModelURL = nil
        }
        stagedModelDisplayName = nil
    }

    private func cleanupStagedVideo() {
        if let url = stagedVideoURL {
            try? FileManager.default.removeItem(at: url)
            stagedVideoURL = nil
        }
        stagedVideoDisplayName = nil
    }

    private func cleanupStagedPortrait() {
        if let url = stagedPortraitURL {
            try? FileManager.default.removeItem(at: url)
            stagedPortraitURL = nil
        }
        stagedPortraitDisplayName = nil
    }

    private func cleanupStagedIdleVideo() {
        if let url = stagedIdleVideoURL {
            try? FileManager.default.removeItem(at: url)
            stagedIdleVideoURL = nil
        }
        stagedIdleVideoDisplayName = nil
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else {
            if case .failure(let error) = result {
                statusError = error.localizedDescription
            }
            return
        }
        guard let target = activeImporterTarget else { return }

        let kind: AvatarStore.ImportedAssetKind
        switch target {
        case .newModel, .existingModel:
            kind = .model
        case .newThinkingVideo, .existingThinkingVideo, .newIdleVideo, .existingIdleVideo:
            kind = .video
        case .newPortrait, .existingPortrait:
            kind = .image
        }

        let originalName = url.lastPathComponent
        importTask?.cancel()
        importGeneration &+= 1
        let generation = importGeneration
        isImportingFile = true
        importTask = Task { @MainActor in
            defer {
                if importGeneration == generation {
                    isImportingFile = false
                }
            }
            do {
                let stagedURL = try await AvatarStore.stageImportedFile(url, kind: kind)
                guard !Task.isCancelled, importGeneration == generation else {
                    try? FileManager.default.removeItem(at: stagedURL)
                    return
                }
                switch target {
                case .newModel:
                    cleanupStagedModel()
                    stagedModelURL = stagedURL
                    stagedModelDisplayName = originalName
                case .newThinkingVideo:
                    cleanupStagedVideo()
                    stagedVideoURL = stagedURL
                    stagedVideoDisplayName = originalName
                case .newPortrait:
                    cleanupStagedPortrait()
                    stagedPortraitURL = stagedURL
                    stagedPortraitDisplayName = originalName
                case .newIdleVideo:
                    cleanupStagedIdleVideo()
                    stagedIdleVideoURL = stagedURL
                    stagedIdleVideoDisplayName = originalName
                case .existingModel(let id):
                    defer { try? FileManager.default.removeItem(at: stagedURL) }
                    try store.attachModel(profileID: id, sourceURL: stagedURL, displayName: originalName)
                case .existingThinkingVideo(let id):
                    defer { try? FileManager.default.removeItem(at: stagedURL) }
                    try store.attachThinkingVideo(profileID: id, sourceURL: stagedURL)
                case .existingPortrait(let id):
                    defer { try? FileManager.default.removeItem(at: stagedURL) }
                    try store.attachPortraitImage(profileID: id, sourceURL: stagedURL)
                case .existingIdleVideo(let id):
                    defer { try? FileManager.default.removeItem(at: stagedURL) }
                    try store.attachIdleVideo(profileID: id, sourceURL: stagedURL)
                }
            } catch is CancellationError {
                return
            } catch {
                if importGeneration == generation {
                    statusError = error.localizedDescription
                }
            }
        }
    }
}
