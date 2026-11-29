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
/// retaining the raw bytes for multimodal online APIs.
public enum MediaAttachmentExtractor {
    public static let maximumRawMediaBytes: Int = DocumentTextExtractor.maximumRawPDFBytes
    public static let maxVideoKeyframes: Int = 3
    private static let transcriptionTimeoutSeconds: UInt64 = 25

    public struct ExtractedMedia: Sendable {
        public let attachment: FileAttachment
        public let rawData: Data
        public let derivedImages: [(id: UUID, data: Data)]

        public init(
            attachment: FileAttachment,
            rawData: Data,
            derivedImages: [(id: UUID, data: Data)] = []
        ) {
            self.attachment = attachment
            self.rawData = rawData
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
        extractVideoKeyframes: Bool
    ) async throws -> ExtractedMedia {
        let fileName = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        let isAudio = isAudioExtension(ext)
        let isVideo = isVideoExtension(ext)
        guard isAudio || isVideo else {
            throw DocumentTextExtractor.ExtractionError.unsupportedBinary(fileName)
        }

        let accessed = url.startAccessingSecurityScopedResource()
        let rawData: Data
        do {
            defer {
                if accessed { url.stopAccessingSecurityScopedResource() }
            }
            do {
                rawData = try Data(contentsOf: url, options: [.mappedIfSafe])
            } catch {
                throw DocumentTextExtractor.ExtractionError.unreadableFile(fileName)
            }
        }

        guard !rawData.isEmpty else {
            throw DocumentTextExtractor.ExtractionError.emptyFile(fileName)
        }
        guard rawData.count <= maximumRawMediaBytes else {
            throw DocumentTextExtractor.ExtractionError.fileTooLarge(
                fileName,
                maxMB: maximumRawMediaBytes / (1024 * 1024)
            )
        }

        let id = UUID()
        let storedFileName = "\(id.uuidString).\(ext)"
        let mimeType = mimeType(forExtension: ext) ?? (isAudio ? "audio/mpeg" : "video/mp4")

        // Stage a temporary local copy so AVFoundation / Speech can read safely after security scope ends.
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mobilellm-media-\(id.uuidString).\(ext)")
        try? rawData.write(to: tempURL, options: [.atomic])
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let durationSeconds = await loadDurationSeconds(from: tempURL)
        let transcript = await transcribeSpeech(from: tempURL)

        var derivedImages: [(id: UUID, data: Data)] = []
        if isVideo, extractVideoKeyframes {
            derivedImages = await generateKeyframes(from: tempURL, durationSeconds: durationSeconds)
        }
        let derivedRefs = derivedImages.map { ImageRef(id: $0.id) }

        let summaryText = buildExtractedText(
            fileName: fileName,
            isAudio: isAudio,
            durationSeconds: durationSeconds,
            transcript: transcript,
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
            rawByteCount: rawData.count,
            mimeType: mimeType,
            mediaKind: isAudio ? .audio : .video,
            derivedImageRefs: derivedRefs.isEmpty ? nil : derivedRefs
        )

        return ExtractedMedia(
            attachment: attachment,
            rawData: rawData,
            derivedImages: derivedImages
        )
    }

    private static func buildExtractedText(
        fileName: String,
        isAudio: Bool,
        durationSeconds: Double?,
        transcript: String?,
        maxCharacters: Int
    ) -> (text: String, originalCount: Int, isTruncated: Bool, retainedPercent: Int) {
        let kindLabel = isAudio ? "Audio" : "Video"
        let durationLabel = durationSeconds.map { formatDuration($0) }
        var header = "[\(kindLabel) file: \(fileName)"
        if let durationLabel {
            header += ", duration: \(durationLabel)"
        }
        header += "]"

        let body: String
        if let transcript, !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let sectionTitle = isAudio ? "Transcript" : "Audio track transcript"
            body = "\(header)\n\(sectionTitle):\n\(transcript.trimmingCharacters(in: .whitespacesAndNewlines))"
        } else {
            body = "\(header)\n(No spoken transcript detected.)"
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
    ) async -> [(id: UUID, data: Data)] {
        #if canImport(AVFoundation)
        guard let durationSeconds, durationSeconds > 0 else { return [] }
        let asset = AVURLAsset(url: url)
        let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        guard !videoTracks.isEmpty else { return [] }

        let fractions: [Double] = durationSeconds < 2.0 ? [0.5] : [0.15, 0.5, 0.85]
        let times = fractions.prefix(maxVideoKeyframes).map { fraction in
            NSValue(time: CMTime(seconds: durationSeconds * fraction, preferredTimescale: 600))
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(
            width: ImageAttachment.defaultMaxLongEdge,
            height: ImageAttachment.defaultMaxLongEdge
        )
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)

        var frames: [(id: UUID, data: Data)] = []
        for value in times {
            let cmTime = value.timeValue
            if let cgImage = try? await copyCGImage(generator: generator, at: cmTime),
               let jpegData = ImageAttachment.encodeJPEG(cgImage) {
                frames.append((id: UUID(), data: jpegData))
            }
        }
        return frames
        #else
        return []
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

    private static func transcribeSpeech(from url: URL) async -> String? {
        #if canImport(Speech)
        let status = await ensureSpeechAuthorization()
        guard status == .authorized else { return nil }
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else { return nil }

        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = false

        return await withTaskGroup(of: String?.self) { group in
            group.addTask {
                await runSpeechRecognition(recognizer: recognizer, request: request)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: transcriptionTimeoutSeconds * 1_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        #else
        return nil
        #endif
    }

    #if canImport(Speech)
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
        request: SFSpeechURLRecognitionRequest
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
                    if let result, result.isFinal {
                        guardState.finish(result.bestTranscription.formattedString, continuation: continuation)
                    } else if error != nil {
                        guardState.finish(result?.bestTranscription.formattedString, continuation: continuation)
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
