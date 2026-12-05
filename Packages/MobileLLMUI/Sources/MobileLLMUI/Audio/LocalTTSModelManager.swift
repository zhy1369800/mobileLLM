// SPDX-License-Identifier: MIT

import Foundation
import Observation
import AppRuntime
import LLMCore

/// Manages downloads, install checks, and deletions for curated local MLX voice models
/// (`LocalTTSModelCatalog`) independently of the chat LLM residency in `ModelManager`.
@MainActor
@Observable
public final class LocalTTSModelManager {
    public typealias InstallProbe = @Sendable (LocalTTSModelVariant, URL) -> Bool

    public let catalog: [LocalTTSModel] = LocalTTSModelCatalog.all
    public private(set) var installed: Set<String> = []
    public private(set) var installedBytes: Int64 = 0
    public private(set) var downloads: [String: VariantDownload] = [:]
    public private(set) var isErasingDownloadedData: Bool = false

    @ObservationIgnored public var onModelDeleted: ((_ variantID: String) -> Void)?

    private let downloadBase: URL
    private let downloader: ModelManager.Downloader
    private let installProbe: InstallProbe
    @ObservationIgnored private var downloadTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var downloadGenerations: [String: UInt64] = [:]
    @ObservationIgnored private var camPlusPlusDownloadTask: Task<URL?, Never>?
    @ObservationIgnored private var camPlusPlusLastFailureAt: Date?
    private let camPlusPlusRetryCooldown: TimeInterval = 600

    public init(
        downloadBase: URL,
        downloader: @escaping ModelManager.Downloader,
        installProbe: InstallProbe? = nil
    ) {
        self.downloadBase = downloadBase
        self.downloader = downloader
        self.installProbe = installProbe ?? { variant, base in
            ModelDownloader(downloadBase: base).isDownloaded(
                repoId: variant.huggingFaceRepo,
                revision: variant.revision
            )
        }
        refreshInstalled()
    }

    public var hasActiveDownloads: Bool {
        downloads.values.contains { !$0.isPaused && $0.error == nil }
    }

    public func localDirectory(for variant: LocalTTSModelVariant) -> URL {
        ModelDownloader(downloadBase: downloadBase).localURL(repoId: variant.huggingFaceRepo)
    }

    public func isInstalled(_ variant: LocalTTSModelVariant) -> Bool {
        installed.contains(variant.id)
    }

    public func isDownloading(_ variant: LocalTTSModelVariant) -> Bool {
        guard let state = downloads[variant.id] else { return false }
        return !state.isPaused && state.error == nil
    }

    public func downloadState(_ variant: LocalTTSModelVariant) -> VariantDownload? {
        downloads[variant.id]
    }

    public var camPlusPlusRootDirectory: URL {
        ModelDownloader(downloadBase: downloadBase).localURL(repoId: LocalTTSModelCatalog.camPlusPlusRepo)
    }

    public var camPlusPlusModelURL: URL {
        camPlusPlusRootDirectory.appending(component: LocalTTSModelCatalog.camPlusPlusModelDirectoryName)
    }

    public var isCamPlusPlusInstalled: Bool {
        ModelDownloader(downloadBase: downloadBase).isDownloaded(
            repoId: LocalTTSModelCatalog.camPlusPlusRepo,
            fileNames: LocalTTSModelCatalog.camPlusPlusRequiredFiles,
            revision: LocalTTSModelCatalog.camPlusPlusRevision
        )
    }

    public func refreshInstalled() {
        var next = Set<String>()
        var totalBytes: Int64 = 0
        for model in catalog {
            for variant in model.variants {
                if installProbe(variant, downloadBase) {
                    next.insert(variant.id)
                    totalBytes += Self.directorySize(at: localDirectory(for: variant))
                }
            }
        }
        if FileManager.default.fileExists(atPath: camPlusPlusRootDirectory.path) {
            totalBytes += Self.directorySize(at: camPlusPlusRootDirectory)
        }
        installed = next
        installedBytes = totalBytes
    }

    /// Non-blocking check for the 14 MB CAM++ CoreML speaker model.
    /// Returns the local `.mlmodelc` URL immediately when installed; otherwise fires at most one
    /// background download (subject to a 10-minute retry cooldown after failures) and returns `nil`
    /// so speech synthesis never blocks on network requests.
    public func resolvedCamPlusPlusModelURLTriggeringDownloadIfNeeded(now: Date = Date()) -> URL? {
        guard !isErasingDownloadedData else { return nil }
        if isCamPlusPlusInstalled {
            camPlusPlusLastFailureAt = nil
            return camPlusPlusModelURL
        }
        let cooldownElapsed = camPlusPlusLastFailureAt.map {
            now.timeIntervalSince($0) >= camPlusPlusRetryCooldown
        } ?? true
        if camPlusPlusDownloadTask == nil, cooldownElapsed {
            Task { @MainActor [weak self] in
                _ = await self?.ensureCamPlusPlusInstalled()
            }
        }
        return nil
    }

    /// Best-effort on-demand download for the 14 MB CAM++ CoreML speaker model used by CosyVoice3 cloning.
    /// Returns `nil` when offline or failed so synthesis can still fall back gracefully.
    public func ensureCamPlusPlusInstalled() async -> URL? {
        guard !isErasingDownloadedData else { return nil }
        if isCamPlusPlusInstalled {
            camPlusPlusLastFailureAt = nil
            return camPlusPlusModelURL
        }
        if let existingTask = camPlusPlusDownloadTask {
            return await existingTask.value
        }

        let repoId = LocalTTSModelCatalog.camPlusPlusRepo
        let revision = LocalTTSModelCatalog.camPlusPlusRevision
        let globs = LocalTTSModelCatalog.camPlusPlusDownloadGlobs

        let task = Task<URL?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            defer { self.camPlusPlusDownloadTask = nil }
            do {
                try await self.downloader(repoId, revision, globs) { _ in }
                guard !Task.isCancelled, !self.isErasingDownloadedData else { return nil }
                self.refreshInstalled()
                if self.isCamPlusPlusInstalled {
                    self.camPlusPlusLastFailureAt = nil
                    return self.camPlusPlusModelURL
                }
                self.camPlusPlusLastFailureAt = Date()
                return nil
            } catch {
                if !Task.isCancelled && !(error is CancellationError) && !self.isErasingDownloadedData {
                    self.camPlusPlusLastFailureAt = Date()
                }
                return nil
            }
        }
        camPlusPlusDownloadTask = task
        return await task.value
    }

    private func nextGeneration(for variantID: String) -> UInt64 {
        let next = (downloadGenerations[variantID] ?? 0) &+ 1
        downloadGenerations[variantID] = next
        return next
    }

    public func download(_ variant: LocalTTSModelVariant) {
        let variantID = variant.id
        guard !isErasingDownloadedData,
              !isDownloading(variant),
              downloadTasks[variantID] == nil else { return }

        let generation = nextGeneration(for: variantID)

        let repoId = variant.huggingFaceRepo
        let revision = variant.revision
        let approxBytes = variant.approximateBytes

        var initial = downloads[variantID] ?? VariantDownload()
        initial.isPaused = false
        initial.isPausing = false
        initial.error = nil
        initial.meter.start(total: approxBytes)
        downloads[variantID] = initial

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.downloadGenerations[variantID] == generation {
                    self.downloadTasks[variantID] = nil
                }
            }

            do {
                try await self.downloader(repoId, revision, []) { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.downloadGenerations[variantID] == generation,
                              var state = self.downloads[variantID],
                              !state.isPaused,
                              !state.isPausing,
                              state.error == nil else { return }
                        let clamped = min(max(fraction, 0), 1)
                        state.fraction = clamped
                        state.meter.update(fraction: clamped)
                        self.downloads[variantID] = state
                    }
                }
                guard self.downloadGenerations[variantID] == generation else { return }
                if Task.isCancelled {
                    if var state = self.downloads[variantID] {
                        state.isPausing = false
                        state.isPaused = true
                        state.error = nil
                        self.downloads[variantID] = state
                    }
                } else {
                    self.downloads[variantID] = nil
                    self.refreshInstalled()
                }
            } catch {
                guard self.downloadGenerations[variantID] == generation else { return }
                if var state = self.downloads[variantID] {
                    state.isPausing = false
                    if Task.isCancelled || error is CancellationError {
                        state.isPaused = true
                        state.error = nil
                    } else {
                        state.isPaused = false
                        state.error = error.localizedDescription
                    }
                    self.downloads[variantID] = state
                }
            }
        }
        downloadTasks[variantID] = task
    }

    public func pause(_ variant: LocalTTSModelVariant) {
        let variantID = variant.id
        guard let task = downloadTasks[variantID] else { return }
        if var state = downloads[variantID] {
            state.isPausing = true
            downloads[variantID] = state
        }
        task.cancel()
    }

    public func delete(_ variant: LocalTTSModelVariant) {
        let variantID = variant.id
        _ = nextGeneration(for: variantID)
        if let task = downloadTasks[variantID] {
            task.cancel()
            downloadTasks[variantID] = nil
        }
        downloads[variantID] = nil
        let root = localDirectory(for: variant)
        try? FileManager.default.removeItem(at: root)
        refreshInstalled()
        let hasCosyVoiceInstalled = LocalTTSModelCatalog.cosyVoice305B.variants.contains { isInstalled($0) }
        if !hasCosyVoiceInstalled, camPlusPlusDownloadTask == nil {
            try? FileManager.default.removeItem(at: camPlusPlusRootDirectory)
            camPlusPlusLastFailureAt = nil
            refreshInstalled()
        }
        onModelDeleted?(variantID)
    }

    public func eraseDownloadedData() async throws {
        isErasingDownloadedData = true
        defer { isErasingDownloadedData = false }

        for key in Array(downloadTasks.keys) {
            _ = nextGeneration(for: key)
        }
        let runningTasks = Array(downloadTasks.values)
        for task in runningTasks {
            task.cancel()
        }
        camPlusPlusDownloadTask?.cancel()
        for task in runningTasks {
            await task.value
        }
        if let camTask = camPlusPlusDownloadTask {
            _ = await camTask.value
        }
        camPlusPlusDownloadTask = nil
        camPlusPlusLastFailureAt = nil
        downloadTasks.removeAll()
        downloads.removeAll()

        var failures: [String] = []
        let fm = FileManager.default
        for model in catalog {
            for variant in model.variants {
                let root = localDirectory(for: variant)
                guard fm.fileExists(atPath: root.path) else { continue }
                do {
                    try fm.removeItem(at: root)
                } catch {
                    failures.append("\(model.displayName) (\(variant.quant.displayName)): \(error.localizedDescription)")
                }
            }
        }
        if fm.fileExists(atPath: camPlusPlusRootDirectory.path) {
            do {
                try fm.removeItem(at: camPlusPlusRootDirectory)
            } catch {
                failures.append("CAM++ Speaker Encoder: \(error.localizedDescription)")
            }
        }

        refreshInstalled()
        if !failures.isEmpty {
            throw ModelDataDeletionError(failures: failures)
        }
    }

    private static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return 0 }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values?.isRegularFile == true {
                total += Int64(values?.fileSize ?? 0)
            }
        }
        return total
    }
}
