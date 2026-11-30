// SPDX-License-Identifier: MIT

import Foundation
import UniformTypeIdentifiers
#if canImport(AVFoundation)
import AVFoundation
#endif
#if canImport(Speech)
import Speech
#endif

/// Extracts on-device transcripts and keyframes from user-selected audio and video files while
/// staging the raw media as an on-disk temporary file reference to minimize memory pressure.
public enum MediaAttachmentExtractor {
    public static let maximumRawMediaBytes: Int = DocumentTextExtractor.maximumRawPDFBytes
    public static let maxVideoKeyframes: Int = 3
    private static let transcriptionTimeoutSeconds: UInt64 = 25

    public struct ExtractedMedia: Sendable {
        public let attachment: FileAttachment
        public let stagedFileURL: URL
        public let derivedImages: [(id: UUID, data: Data)]

        public init(
            attachment: FileAttachment,
            stagedFileURL: URL,
            derivedImages: [(id: UUID, data: Data)] = []
        ) {
            self.attachment = attachment
            self.stagedFileURL = stagedFileURL
            self.derivedImages = derivedImages
        }
    }

    private static let audioMimeByExtension: [String: String] = [
        "mp3": "audio/mpeg",
        "wav": "audio/wav",
        "m4a": "audio/mp4",
        "aac": "audio/aac",
        "flac": "audio/flac",
        "ogg": "audio/ogg",
        "opus": "audio/opus",
        "caf": "audio/x-caf",
    ]

    private static let videoMimeByExtension: [String: String] = [
        "mp4": "video/mp4",
        "mov": "video/quicktime",
        "m4v": "video/x-m4v",
        "webm": "video/webm",
        "avi": "video/x-msvideo",
        "mkv": "video/x-matroska",
    ]

    public static func isAudioExtension(_ ext: String) -> Bool {
        audioMimeByExtension[ext.lowercased()] != nil
    }

    public static func isVideoExtension(_ ext: String) -> Bool {
        videoMimeByExtension[ext.lowercased()] != nil
    }

    public static func isMediaExtension(_ ext: String) -> Bool {
        isAudioExtension(ext) || isVideoExtension(ext)
    }

    public static func mimeType(forExtension ext: String) -> String? {
        let lower = ext.lowercased()
        return audioMimeByExtension[lower] ?? videoMimeByExtension[lower]
    }

    public static func extract(
        from url: URL,
        maxCharacters: Int,
        extractVideoKeyframes: Bool,
        localeIdentifier: String? = nil
    ) async throws -> ExtractedMedia {
        let fileName = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        let isAudio = isAudioExtension(ext)
        let isVideo = isVideoExtension(ext)
        guard isAudio || isVideo else {
            throw DocumentTextExtractor.ExtractionError.unsupportedBinary(fileName)
        }

        let id = UUID()
        let stagedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mobilellm-staged-\(id.uuidString).\(ext)")

        let rawByteCount = try stageMediaFile(from: url, to: stagedURL, fileName: fileName)
        do {
            try Task.checkCancellation()
            let durationSeconds = await loadDurationSeconds(from: stagedURL)
            try Task.checkCancellation()
            let speechResult = await transcribeSpeech(from: stagedURL, localeIdentifier: localeIdentifier)
            try Task.checkCancellation()

            var derivedImages: [(id: UUID, data: Data)] = []
            var keyframeTimestamps: [Double] = []
            if isVideo, extractVideoKeyframes {
                let extracted = await generateKeyframes(from: stagedURL, durationSeconds: durationSeconds)
                derivedImages = extracted.images
                keyframeTimestamps = extracted.timestamps
            }
            try Task.checkCancellation()

            let derivedRefs = derivedImages.map { ImageRef(id: $0.id) }
            let storedFileName = "\(id.uuidString).\(ext)"
            let mimeType = mimeType(forExtension: ext) ?? (isAudio ? "audio/mpeg" : "video/mp4")

            let summaryText = buildExtractedText(
                fileName: fileName,
                isAudio: isAudio,
                durationSeconds: durationSeconds,
                keyframeTimestamps: keyframeTimestamps,
                transcript: speechResult.text,
                timedOut: speechResult.timedOut,
                maxCharacters: maxCharacters
            )

            let attachment = FileAttachment(
                id: id,
                fileName: fileName,
                fileExtension: ext,
                extractedText: summaryText.text,
                originalCharCount: summaryText.originalCount,
                isTruncated: summaryText.isTruncated,
                retainedPercent: summaryText.retainedPercent,
                storedFileName: storedFileName,
                rawByteCount: rawByteCount,
                mimeType: mimeType,
                mediaKind: isAudio ? .audio : .video,
                derivedImageRefs: derivedRefs.isEmpty ? nil : derivedRefs
            )

            return ExtractedMedia(
                attachment: attachment,
                stagedFileURL: stagedURL,
                derivedImages: derivedImages
            )
        } catch {
            try? FileManager.default.removeItem(at: stagedURL)
            throw error
        }
    }

    private static func stageMediaFile(from sourceURL: URL, to stagedURL: URL, fileName: String) throws -> Int {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { sourceURL.stopAccessingSecurityScopedResource() }
        }

        if let size = (try? sourceURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            guard size > 0 else {
                throw DocumentTextExtractor.ExtractionError.emptyFile(fileName)
            }
            guard size <= maximumRawMediaBytes else {
                throw DocumentTextExtractor.ExtractionError.fileTooLarge(
                    fileName,
                    maxMB: maximumRawMediaBytes / (1024 * 1024)
                )
            }
        }

        try? FileManager.default.removeItem(at: stagedURL)
        do {
            try FileManager.default.copyItem(at: sourceURL, to: stagedURL)
        } catch {
            throw DocumentTextExtractor.ExtractionError.unreadableFile(fileName)
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: stagedURL.path)
        let copiedSize = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        guard copiedSize > 0 else {
            try? FileManager.default.removeItem(at: stagedURL)
            throw DocumentTextExtractor.ExtractionError.emptyFile(fileName)
        }
        guard copiedSize <= maximumRawMediaBytes else {
            try? FileManager.default.removeItem(at: stagedURL)
            throw DocumentTextExtractor.ExtractionError.fileTooLarge(
                fileName,
                maxMB: maximumRawMediaBytes / (1024 * 1024)
            )
        }
        return copiedSize
    }

    private static func buildExtractedText(
        fileName: String,
        isAudio: Bool,
        durationSeconds: Double?,
        keyframeTimestamps: [Double],
        transcript: String?,
        timedOut: Bool,
        maxCharacters: Int
    ) -> (text: String, originalCount: Int, isTruncated: Bool, retainedPercent: Int) {
        let kindLabel = isAudio ? "Audio" : "Video"
        let durationLabel = durationSeconds.map { formatDuration($0) }
        var header = "[\(kindLabel) file: \(fileName)"
        if let durationLabel {
            header += ", duration: \(durationLabel)"
        }
        header += "]"

        var metadataLines = [header]
        if !keyframeTimestamps.isEmpty {
            let stamps = keyframeTimestamps.map { formatDuration($0) }.joined(separator: ", ")
            metadataLines.append("Keyframes attached at: \(stamps)")
        }
        let metaBlock = metadataLines.joined(separator: "\n")

        let trimmedTranscript = transcript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let body: String
        if !trimmedTranscript.isEmpty {
            let sectionTitle = isAudio
                ? "Auto-transcript (reference only; prefer raw audio if attached)"
                : "Auto-transcript of audio track (reference only; prefer raw video if attached)"
            let suffix = timedOut
                ? "\n[... Transcript timed out at \(transcriptionTimeoutSeconds)s; partial transcript shown ...]"
                : ""
            body = "\(metaBlock)\n\(sectionTitle):\n\(trimmedTranscript)\(suffix)"
        } else {
            body = "\(metaBlock)\n(No spoken transcript detected.)"
        }

        let originalCount = body.count
        if originalCount <= maxCharacters {
            return (body, originalCount, false, 100)
        }
        let truncated = DocumentTextExtractor.truncateCleanly(body, maxCharacters: maxCharacters)
        let retainedPercent = max(1, min(99, Int((Double(truncated.count) / Double(originalCount) * 100).rounded())))
        let annotated = "\(truncated)\n\n[... Transcript too long (\(originalCount) chars). Truncated to first \(retainedPercent)% ...]"
        return (annotated, originalCount, true, retainedPercent)
    }

    private static func formatDuration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }

    private static func loadDurationSeconds(from url: URL) async -> Double? {
        #if canImport(AVFoundation)
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration) else { return nil }
        let secs = CMTimeGetSeconds(duration)
        return secs.isFinite && secs > 0 ? secs : nil
        #else
        return nil
        #endif
    }

    private static func generateKeyframes(
        from url: URL,
        durationSeconds: Double?
    ) async -> (images: [(id: UUID, data: Data)], timestamps: [Double]) {
        #if canImport(AVFoundation)
        guard let durationSeconds, durationSeconds > 0 else { return ([], []) }
        let asset = AVURLAsset(url: url)
        let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        guard !videoTracks.isEmpty else { return ([], []) }

        let fractions: [Double] = durationSeconds < 2.0 ? [0.5] : [0.15, 0.5, 0.85]
        let targetSeconds = fractions.prefix(maxVideoKeyframes).map { durationSeconds * $0 }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(
            width: ImageAttachment.defaultMaxLongEdge,
            height: ImageAttachment.defaultMaxLongEdge
        )
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)

        var frames: [(id: UUID, data: Data)] = []
        var timestamps: [Double] = []
        for secs in targetSeconds {
            if Task.isCancelled { break }
            let cmTime = CMTime(seconds: secs, preferredTimescale: 600)
            if let cgImage = try? await copyCGImage(generator: generator, at: cmTime),
               let jpegData = ImageAttachment.encodeJPEG(cgImage) {
                frames.append((id: UUID(), data: jpegData))
                timestamps.append(secs)
            }
        }
        return (frames, timestamps)
        #else
        return ([], [])
        #endif
    }

    #if canImport(AVFoundation)
    private static func copyCGImage(generator: AVAssetImageGenerator, at time: CMTime) async throws -> CGImage {
        try await withCheckedThrowingContinuation { continuation in
            generator.generateCGImageAsynchronously(for: time) { image, _, error in
                if let image {
                    continuation.resume(returning: image)
                } else {
                    continuation.resume(throwing: error ?? CancellationError())
                }
            }
        }
    }
    #endif

    private static func transcribeSpeech(
        from url: URL,
        localeIdentifier: String?
    ) async -> (text: String?, timedOut: Bool) {
        #if canImport(Speech)
        let status = await ensureSpeechAuthorization()
        guard status == .authorized else { return (nil, false) }
        let recognizer = localeIdentifier
            .flatMap { SFSpeechRecognizer(locale: Locale(identifier: $0)) }
            ?? SFSpeechRecognizer()
        guard let recognizer, recognizer.isAvailable else { return (nil, false) }

        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = true

        let shared = SharedTranscript()
        return await withTaskGroup(of: (text: String?, timedOut: Bool).self) { group in
            group.addTask {
                let text = await runSpeechRecognition(recognizer: recognizer, request: request, shared: shared)
                return (text, false)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: transcriptionTimeoutSeconds * 1_000_000_000)
                return (shared.current(), true)
            }
            let first = await group.next() ?? (nil, false)
            group.cancelAll()
            return first
        }
        #else
        return (nil, false)
        #endif
    }

    #if canImport(Speech)
    private final class SharedTranscript: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?

        func update(_ text: String) {
            lock.lock()
            value = text
            lock.unlock()
        }

        func current() -> String? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private static func ensureSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        if current != .notDetermined {
            return current
        }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    private static func runSpeechRecognition(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechURLRecognitionRequest,
        shared: SharedTranscript
    ) async -> String? {
        final class ResumeOnce: @unchecked Sendable {
            private let lock = NSLock()
            private var resumed = false
            private weak var task: SFSpeechRecognitionTask?

            func attach(task: SFSpeechRecognitionTask) {
                lock.lock()
                self.task = task
                lock.unlock()
            }

            func finish(_ value: String?, continuation: CheckedContinuation<String?, Never>) {
                lock.lock()
                let shouldResume = !resumed
                resumed = true
                lock.unlock()
                if shouldResume {
                    continuation.resume(returning: value)
                }
            }

            func cancel() {
                lock.lock()
                let currentTask = task
                lock.unlock()
                currentTask?.cancel()
            }
        }

        let guardState = ResumeOnce()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let task = recognizer.recognitionTask(with: request) { result, error in
                    if let result {
                        let text = result.bestTranscription.formattedString
                        if !text.isEmpty {
                            shared.update(text)
                        }
                        if result.isFinal {
                            guardState.finish(text, continuation: continuation)
                            return
                        }
                    }
                    if error != nil {
                        guardState.finish(shared.current(), continuation: continuation)
                    }
                }
                guardState.attach(task: task)
            }
        } onCancel: {
            guardState.cancel()
        }
    }
    #endif
}
