// SPDX-License-Identifier: MIT

import XCTest
import AppRuntime
@testable import LLMCore
@testable import MobileLLMUI

@MainActor
final class LocalTTSModelManagerTests: XCTestCase {
    private var tempBase: URL!

    override func setUp() {
        super.setUp()
        tempBase = FileManager.default.temporaryDirectory
            .appending(component: "local-tts-manager-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempBase, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempBase {
            try? FileManager.default.removeItem(at: tempBase)
        }
        super.tearDown()
    }

    func testCatalogPrioritizesCosyVoice3AndIncludesQwen3TTS() {
        XCTAssertEqual(LocalTTSModelCatalog.all.map(\.id), ["cosyvoice3-0.5b", "qwen3-tts-12hz-0.6b-customvoice", "qwen3-tts-12hz-0.6b-base"])
        XCTAssertEqual(LocalTTSModelCatalog.defaultModel.id, "cosyvoice3-0.5b")
        XCTAssertEqual(LocalTTSModelCatalog.defaultVariant.id, "cosyvoice3-0.5b-4bit")
        XCTAssertEqual(LocalTTSModelCatalog.defaultVoiceID, "default_zh")

        let cosy = LocalTTSModelCatalog.cosyVoice305B
        XCTAssertEqual(cosy.variants.count, 2)
        XCTAssertEqual(cosy.defaultQuant, .int4)
        XCTAssertTrue(cosy.presetVoices.contains { $0.id == "default_zh" })
        XCTAssertNotNil(LocalTTSModelCatalog.variant(id: "cosyvoice3-0.5b-8bit"))

        let qwen = LocalTTSModelCatalog.qwen3TTS06B
        XCTAssertEqual(qwen.variants.count, 2)
        XCTAssertTrue(qwen.presetVoices.contains { $0.id == "Vivian" })

        let qwenBase = LocalTTSModelCatalog.qwen3TTS06BBase
        XCTAssertEqual(qwenBase.variants.count, 1)
        XCTAssertTrue(LocalTTSModelCatalog.supportsVoiceCloning(modelID: qwenBase.id))
        XCTAssertFalse(LocalTTSModelCatalog.supportsVoiceCloning(modelID: qwen.id))
    }

    func testDownloadInstallsVariantAndDeleteNotifiesAndRemovesFiles() async {
        let variant = LocalTTSModelCatalog.defaultVariant
        let base = tempBase!

        let manager = LocalTTSModelManager(
            downloadBase: base,
            downloader: { _, _, _, progress in
                progress(0.5)
                let root = ModelDownloader(downloadBase: base).localURL(repoId: variant.huggingFaceRepo)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                try Data("weights".utf8).write(to: root.appending(component: "model.safetensors"))
                progress(1.0)
            },
            installProbe: { candidate, _ in
                let root = ModelDownloader(downloadBase: base).localURL(repoId: candidate.huggingFaceRepo)
                return FileManager.default.fileExists(atPath: root.appending(component: "model.safetensors").path)
            }
        )

        var deletedIDs: [String] = []
        manager.onModelDeleted = { deletedIDs.append($0) }

        XCTAssertFalse(manager.isInstalled(variant))
        XCTAssertEqual(manager.installedBytes, 0)

        manager.download(variant)
        for _ in 0..<25 where manager.isDownloading(variant) {
            await Task.yield()
        }

        XCTAssertTrue(manager.isInstalled(variant))
        XCTAssertGreaterThan(manager.installedBytes, 0)
        XCTAssertNil(manager.downloadState(variant))

        manager.delete(variant)
        XCTAssertFalse(manager.isInstalled(variant))
        XCTAssertEqual(manager.installedBytes, 0)
        XCTAssertEqual(deletedIDs, [variant.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: manager.localDirectory(for: variant).path))
    }

    func testPauseMarksPausedAndEraseRemovesAllInstalledVoiceDirectories() async throws {
        let base = tempBase!
        let v4 = LocalTTSModelCatalog.defaultModel.variant(for: .int4)!
        let v8 = LocalTTSModelCatalog.defaultModel.variant(for: .int8)!

        let manager = LocalTTSModelManager(
            downloadBase: base,
            downloader: { _, _, _, progress in
                progress(0.25)
                try await Task.sleep(for: .seconds(10))
            },
            installProbe: { candidate, _ in
                let root = ModelDownloader(downloadBase: base).localURL(repoId: candidate.huggingFaceRepo)
                return FileManager.default.fileExists(atPath: root.appending(component: "model.safetensors").path)
            }
        )

        manager.download(v4)
        for _ in 0..<10 where manager.downloadState(v4) == nil {
            await Task.yield()
        }
        manager.pause(v4)
        for _ in 0..<20 where manager.isDownloading(v4) {
            await Task.yield()
        }
        XCTAssertEqual(manager.downloadState(v4)?.isPaused, true)

        for v in [v4, v8] {
            let root = manager.localDirectory(for: v)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data("stub".utf8).write(to: root.appending(component: "model.safetensors"))
        }
        manager.refreshInstalled()
        XCTAssertTrue(manager.isInstalled(v4))
        XCTAssertTrue(manager.isInstalled(v8))

        try await manager.eraseDownloadedData()
        XCTAssertTrue(manager.installed.isEmpty)
        XCTAssertEqual(manager.installedBytes, 0)
    }

    func testPauseResumeIgnoresStaleProgressAndInitializesMeter() async {
        let variant = LocalTTSModelCatalog.defaultVariant
        let base = tempBase!

        actor AttemptCounter {
            private var count = 0
            private var resumeSecond: CheckedContinuation<Void, Never>?
            private var released = false

            func nextAttempt() -> Int {
                count += 1
                return count
            }

            func waitForSecondContinuation() async {
                if released { return }
                await withCheckedContinuation { cont in
                    resumeSecond = cont
                }
            }

            func releaseSecond() {
                released = true
                resumeSecond?.resume()
                resumeSecond = nil
            }
        }

        let counter = AttemptCounter()
        let manager = LocalTTSModelManager(
            downloadBase: base,
            downloader: { _, _, _, progress in
                let attempt = await counter.nextAttempt()
                if attempt == 1 {
                    progress(0.1)
                    do {
                        try await Task.sleep(for: .seconds(10))
                    } catch {
                        progress(0.05)
                        throw URLError(.cancelled)
                    }
                } else {
                    progress(0.5)
                    await counter.waitForSecondContinuation()
                    let root = ModelDownloader(downloadBase: base).localURL(repoId: variant.huggingFaceRepo)
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                    try Data("weights".utf8).write(to: root.appending(component: "model.safetensors"))
                    progress(1.0)
                }
            },
            installProbe: { candidate, _ in
                let root = ModelDownloader(downloadBase: base).localURL(repoId: candidate.huggingFaceRepo)
                return FileManager.default.fileExists(atPath: root.appending(component: "model.safetensors").path)
            }
        )

        manager.download(variant)
        for _ in 0..<25 where manager.downloadState(variant)?.fraction ?? 0 < 0.1 {
            await Task.yield()
        }

        manager.pause(variant)
        for _ in 0..<25 where manager.downloadState(variant)?.isPaused != true {
            await Task.yield()
        }
        XCTAssertEqual(manager.downloadState(variant)?.isPaused, true)
        XCTAssertNil(manager.downloadState(variant)?.error)

        manager.download(variant)
        XCTAssertEqual(manager.downloadState(variant)?.fraction, 0.1)
        XCTAssertEqual(manager.downloadState(variant)?.isPaused, false)
        for _ in 0..<25 where manager.downloadState(variant)?.fraction ?? 0 < 0.5 {
            await Task.yield()
        }

        let midState = manager.downloadState(variant)
        XCTAssertEqual(midState?.meter.totalBytes, variant.approximateBytes)
        XCTAssertGreaterThanOrEqual(midState?.fraction ?? 0, 0.5)

        await counter.releaseSecond()
        for _ in 0..<25 where manager.isDownloading(variant) {
            await Task.yield()
        }

        XCTAssertTrue(manager.isInstalled(variant))
        XCTAssertNil(manager.downloadState(variant))
        XCTAssertGreaterThan(manager.installedBytes, 0)
    }

    func testAppContainerDeleteFallsBackAndReconcilesLocalMLXVoiceID() {
        let suite = "local-tts-container-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let cosy4 = LocalTTSModelCatalog.cosyVoice305B.variant(for: .int4)!
        let qwen4 = LocalTTSModelCatalog.qwen3TTS06B.variant(for: .int4)!

        let settings = AppSettings(defaults: defaults, fallbackDefaultModelID: "bonsai-8b", keychain: nil)
        settings.ttsEngineKind = .localMLX
        settings.localMLXModelVariantID = cosy4.id
        settings.localMLXVoiceID = "default_zh"

        let container = AppContainer(
            engine: MockLLMEngine(),
            downloadBase: tempBase.appending(component: "downloads"),
            downloader: { _, _, _, progress in progress(1) },
            settings: settings,
            conversationStore: ConversationStore(directory: tempBase.appending(component: "conversations")),
            installProbe: { _, _ in false },
            availableMemory: { .max },
            openAICredentials: EphemeralOpenAICredentialStore(),
            mcpDiscovery: MCPDiscoveryCache(defaults: defaults),
            voiceInstallProbe: { variant, base in
                let root = ModelDownloader(downloadBase: base).localURL(repoId: variant.huggingFaceRepo)
                return FileManager.default.fileExists(atPath: root.appending(component: "model.safetensors").path)
            }
        )

        for variant in [cosy4, qwen4] {
            let root = container.voiceModels.localDirectory(for: variant)
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try? Data("stub".utf8).write(to: root.appending(component: "model.safetensors"))
        }
        container.voiceModels.refreshInstalled()
        XCTAssertTrue(container.voiceModels.isInstalled(cosy4))
        XCTAssertTrue(container.voiceModels.isInstalled(qwen4))

        container.voiceModels.delete(cosy4)

        XCTAssertFalse(container.voiceModels.isInstalled(cosy4))
        XCTAssertEqual(container.settings.localMLXModelVariantID, qwen4.id)
        XCTAssertEqual(container.settings.localMLXVoiceID, "Vivian")
    }

    func testEnsureCamPlusPlusInstalledDownloadsOnceAndEraseCleansItUp() async throws {
        let base = tempBase!
        var downloadCalls: [(repo: String, globs: [String])] = []

        let manager = LocalTTSModelManager(
            downloadBase: base,
            downloader: { repo, _, globs, progress in
                downloadCalls.append((repo: repo, globs: globs))
                let root = ModelDownloader(downloadBase: base).localURL(repoId: repo)
                let modelDir = root.appending(component: LocalTTSModelCatalog.camPlusPlusModelDirectoryName)
                try FileManager.default.createDirectory(
                    at: modelDir.appending(component: "weights"),
                    withIntermediateDirectories: true
                )
                for file in LocalTTSModelCatalog.camPlusPlusRequiredFiles {
                    let target = root.appending(component: file)
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data("campp".utf8).write(to: target)
                }
                progress(1.0)
            },
            installProbe: { _, _ in false }
        )

        XCTAssertFalse(manager.isCamPlusPlusInstalled)

        let firstURL = await manager.ensureCamPlusPlusInstalled()
        XCTAssertEqual(firstURL, manager.camPlusPlusModelURL)
        XCTAssertTrue(manager.isCamPlusPlusInstalled)
        XCTAssertEqual(downloadCalls.count, 1)
        XCTAssertEqual(downloadCalls[0].repo, LocalTTSModelCatalog.camPlusPlusRepo)
        XCTAssertEqual(downloadCalls[0].globs, LocalTTSModelCatalog.camPlusPlusDownloadGlobs)
        XCTAssertGreaterThan(manager.installedBytes, 0)

        let secondURL = await manager.ensureCamPlusPlusInstalled()
        XCTAssertEqual(secondURL, firstURL)
        XCTAssertEqual(downloadCalls.count, 1)

        try await manager.eraseDownloadedData()
        XCTAssertFalse(manager.isCamPlusPlusInstalled)
        XCTAssertEqual(manager.installedBytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: manager.camPlusPlusRootDirectory.path))
    }

    func testResolvedCamPlusPlusTriggersNonBlockingBackgroundDownloadAndRespectsFailureCooldown() async {
        let base = tempBase!
        var downloadAttempts = 0
        var shouldFail = true

        let manager = LocalTTSModelManager(
            downloadBase: base,
            downloader: { repo, _, _, progress in
                downloadAttempts += 1
                if shouldFail {
                    throw URLError(.notConnectedToInternet)
                }
                let root = ModelDownloader(downloadBase: base).localURL(repoId: repo)
                for file in LocalTTSModelCatalog.camPlusPlusRequiredFiles {
                    let target = root.appending(component: file)
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data("campp".utf8).write(to: target)
                }
                progress(1.0)
            },
            installProbe: { _, _ in false }
        )

        // Returns nil immediately without blocking, and fires one background download attempt.
        let now = Date()
        XCTAssertNil(manager.resolvedCamPlusPlusModelURLTriggeringDownloadIfNeeded(now: now))
        for _ in 0..<20 where downloadAttempts < 1 {
            await Task.yield()
        }
        // Wait for Task completion and cooldown stamp.
        for _ in 0..<20 where manager.isCamPlusPlusInstalled {
            await Task.yield()
        }
        await Task.yield()
        XCTAssertEqual(downloadAttempts, 1)

        // Subsequent call within the 10-minute cooldown must not retry.
        XCTAssertNil(manager.resolvedCamPlusPlusModelURLTriggeringDownloadIfNeeded(now: now.addingTimeInterval(60)))
        for _ in 0..<10 {
            await Task.yield()
        }
        XCTAssertEqual(downloadAttempts, 1)

        // After cooldown elapses and network recovers, background download succeeds and next call returns URL.
        shouldFail = false
        XCTAssertNil(manager.resolvedCamPlusPlusModelURLTriggeringDownloadIfNeeded(now: now.addingTimeInterval(601)))
        for _ in 0..<30 where !manager.isCamPlusPlusInstalled {
            await Task.yield()
        }
        XCTAssertEqual(downloadAttempts, 2)
        XCTAssertEqual(
            manager.resolvedCamPlusPlusModelURLTriggeringDownloadIfNeeded(now: now.addingTimeInterval(602)),
            manager.camPlusPlusModelURL
        )
    }
}
