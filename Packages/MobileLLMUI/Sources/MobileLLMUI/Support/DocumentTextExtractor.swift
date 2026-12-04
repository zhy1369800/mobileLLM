// SPDX-License-Identifier: MIT

import Foundation
import UniformTypeIdentifiers
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(PDFKit)
import PDFKit
#endif
#if canImport(Vision)
import Vision
#endif

/// Extracts plain text on-device from TXT, Markdown, source code, and PDF files so both local
/// and cloud models can inspect attached documents without third-party parsers.
public enum DocumentTextExtractor {
    public enum ExtractionError: LocalizedError, Sendable {
        case unreadableFile(String)
        case unsupportedBinary(String)
        case emptyPDF(String)
        case emptyFile(String)
        case fileTooLarge(String, maxMB: Int)
        case pdfUnsupportedOnPlatform

        public var errorDescription: String? {
            switch self {
            case .unreadableFile(let name):
                return "Unable to read \"\(name)\"."
            case .unsupportedBinary(let name):
                return "\"\(name)\" appears to be a binary or unsupported file. Only TXT, Markdown, code, and PDF files are supported."
            case .emptyPDF(let name):
                return "No selectable text found in \"\(name)\" (it may be a scanned image PDF)."
            case .emptyFile(let name):
                return "\"\(name)\" is empty."
            case .fileTooLarge(let name, let maxMB):
                return "\"\(name)\" exceeds the \(maxMB) MB file size limit."
            case .pdfUnsupportedOnPlatform:
                return "PDF text extraction is unavailable on this platform."
            }
        }
    }

    public static let maximumRawPDFBytes: Int = 20 * 1024 * 1024
    public static let maximumCloudVisionRawBytes: Int = 50 * 1024 * 1024
    public static let maxPDFOCRPages: Int = 5
    private static let maxOCRPageLongEdge: CGFloat = 1536

    /// Broad content types presented when the cloud `vision_analysis` tool handles uploads directly.
    public static let cloudVisionSupportedContentTypes: [UTType] = [.item]

    /// Content types presented by the system file picker for TXT / MD / code / PDF / audio / video uploads.
    public static let supportedContentTypes: [UTType] = [
        .pdf,
        .plainText,
        .sourceCode,
        .json,
        .yaml,
        .xml,
        .html,
        .commaSeparatedText,
        .audio,
        .movie,
        .mpeg4Movie,
        .quickTimeMovie,
        .mp3,
        .wav,
        .mpeg4Audio,
    ]

    /// Conservative character cap derived from the active model's context window so a single file
    /// leaves room for conversation history, system prompt, and the model's reply.
    /// Online models allow a substantially higher ceiling (up to 200,000 chars) than local on-device models.
    public static func recommendedMaxCharacters(
        contextTokenCap: Int,
        isOnline: Bool = false
    ) -> Int {
        let safeTokenBudget = max(2_000, Int(Double(contextTokenCap) * 0.55))
        let estimatedChars = safeTokenBudget * 3
        let ceiling = isOnline ? 200_000 : 32_000
        return min(ceiling, max(6_000, estimatedChars))
    }

    public static func extract(from url: URL, maxCharacters: Int) throws -> FileAttachment {
        try extractWithRawData(from: url, maxCharacters: maxCharacters).attachment
    }

    /// Infers a standard MIME type from a file extension for cloud multimodal uploads.
    public static func inferMIMEType(forExtension ext: String) -> String {
        let lower = ext.lowercased()
        if let mediaMime = MediaAttachmentExtractor.mimeType(forExtension: lower) {
            return mediaMime
        }
        switch lower {
        case "pdf": return "application/pdf"
        case "doc": return "application/msword"
        case "docx": return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        case "xls": return "application/vnd.ms-excel"
        case "xlsx": return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case "ppt": return "application/vnd.ms-powerpoint"
        case "pptx": return "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        case "rtf": return "application/rtf"
        case "csv": return "text/csv"
        case "md", "markdown": return "text/markdown"
        case "txt", "log": return "text/plain"
        case "json": return "application/json"
        case "xml": return "application/xml"
        case "html", "htm": return "text/html"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        case "heif": return "image/heif"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        default:
            if !lower.isEmpty, let mime = UTType(filenameExtension: lower)?.preferredMIMEType {
                return mime
            }
            return "application/octet-stream"
        }
    }

    /// Stages any user-selected file up to `maximumCloudVisionRawBytes` as a raw temporary file for
    /// cloud `vision_analysis` without running on-device text truncation, PDF OCR, or speech transcription.
    public static func stageRawFileForCloudVision(
        from url: URL
    ) throws -> (attachment: FileAttachment, stagedFileURL: URL) {
        let fileName = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        let safeExt = ext.isEmpty ? "bin" : ext

        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }

        let id = UUID()
        let stagedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mobilellm-staged-\(id.uuidString).\(safeExt)")

        let maxMB = maximumCloudVisionRawBytes / (1024 * 1024)
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            guard size > 0 else {
                throw ExtractionError.emptyFile(fileName)
            }
            guard size <= maximumCloudVisionRawBytes else {
                throw ExtractionError.fileTooLarge(fileName, maxMB: maxMB)
            }
        }

        if FileManager.default.fileExists(atPath: stagedURL.path) {
            try? FileManager.default.removeItem(at: stagedURL)
        }
        do {
            try FileManager.default.copyItem(at: url, to: stagedURL)
        } catch {
            throw ExtractionError.unreadableFile(fileName)
        }

        let copiedSize = (try? stagedURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard copiedSize > 0 else {
            try? FileManager.default.removeItem(at: stagedURL)
            throw ExtractionError.emptyFile(fileName)
        }
        guard copiedSize <= maximumCloudVisionRawBytes else {
            try? FileManager.default.removeItem(at: stagedURL)
            throw ExtractionError.fileTooLarge(fileName, maxMB: maxMB)
        }

        let mediaKind: FileAttachment.MediaKind
        if MediaAttachmentExtractor.isAudioExtension(ext) {
            mediaKind = .audio
        } else if MediaAttachmentExtractor.isVideoExtension(ext) {
            mediaKind = .video
        } else if FileAttachment.isImageExtension(ext) {
            mediaKind = .image
        } else {
            mediaKind = .document
        }

        let attachment = FileAttachment(
            id: id,
            fileName: fileName,
            fileExtension: ext,
            extractedText: "",
            originalCharCount: 0,
            isTruncated: false,
            retainedPercent: 100,
            storedFileName: "\(id.uuidString).\(safeExt)",
            rawByteCount: copiedSize,
            mimeType: inferMIMEType(forExtension: ext),
            mediaKind: mediaKind,
            routedViaVisionTool: true
        )
        return (attachment, stagedURL)
    }

    public static func extractWithRawData(
        from url: URL,
        maxCharacters: Int
    ) throws -> (attachment: FileAttachment, rawPDFData: Data?) {
        let fileName = url.lastPathComponent
        let ext = url.pathExtension.lowercased()

        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }

        if ext == "pdf" {
            let rawData = try readBoundedData(from: url, fileName: fileName)
            let id = UUID()
            let storedFileName = "\(id.uuidString).pdf"
            let rawText = (try? extractPDFText(from: url, fileName: fileName)) ?? ""
            let attachment = buildPDFFileAttachment(
                id: id,
                fileName: fileName,
                ext: ext,
                rawText: rawText,
                storedFileName: storedFileName,
                rawByteCount: rawData.count,
                maxCharacters: maxCharacters
            )
            return (attachment, rawData)
        }

        let rawText = try extractPlainText(from: url, fileName: fileName)
        let normalized = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !normalized.isEmpty else {
            throw ExtractionError.emptyFile(fileName)
        }

        let originalCount = normalized.count
        guard originalCount > maxCharacters else {
            return (FileAttachment(
                fileName: fileName,
                fileExtension: ext,
                extractedText: normalized,
                originalCharCount: originalCount,
                isTruncated: false,
                retainedPercent: 100
            ), nil)
        }

        let truncated = truncateCleanly(normalized, maxCharacters: maxCharacters)
        let retainedPercent = max(1, min(99, Int((Double(truncated.count) / Double(originalCount) * 100).rounded())))
        let annotated = "\(truncated)\n\n[... File too long (\(originalCount) chars). Truncated to first \(retainedPercent)% ...]"
        return (FileAttachment(
            fileName: fileName,
            fileExtension: ext,
            extractedText: annotated,
            originalCharCount: originalCount,
            isTruncated: true,
            retainedPercent: retainedPercent
        ), nil)
    }

    /// Runs on-device Vision OCR on the leading pages of a scanned (textless) PDF without blocking
    /// the main actor, releasing each rendered page bitmap immediately via `autoreleasepool`.
    public static func applyPDFOCRFallback(
        to attachment: FileAttachment,
        rawPDFData: Data,
        maxCharacters: Int
    ) async -> FileAttachment {
        let ocrText = await Task.detached(priority: .userInitiated) {
            performPDFOCR(from: rawPDFData)
        }.value
        guard let ocrText, !ocrText.isEmpty else {
            return attachment
        }
        return buildPDFFileAttachment(
            id: attachment.id,
            fileName: attachment.fileName,
            ext: attachment.fileExtension,
            rawText: ocrText,
            storedFileName: attachment.storedFileName,
            rawByteCount: attachment.rawByteCount ?? rawPDFData.count,
            maxCharacters: maxCharacters
        )
    }

    private static func buildPDFFileAttachment(
        id: UUID,
        fileName: String,
        ext: String,
        rawText: String,
        storedFileName: String?,
        rawByteCount: Int,
        maxCharacters: Int
    ) -> FileAttachment {
        let normalized = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let originalCount = normalized.count
        if originalCount <= maxCharacters {
            return FileAttachment(
                id: id,
                fileName: fileName,
                fileExtension: ext,
                extractedText: normalized,
                originalCharCount: originalCount,
                isTruncated: false,
                retainedPercent: 100,
                storedFileName: storedFileName,
                rawByteCount: rawByteCount
            )
        }

        let truncated = truncateCleanly(normalized, maxCharacters: maxCharacters)
        let retainedPercent = max(1, min(99, Int((Double(truncated.count) / Double(originalCount) * 100).rounded())))
        let annotated = "\(truncated)\n\n[... File too long (\(originalCount) chars). Truncated to first \(retainedPercent)% ...]"
        return FileAttachment(
            id: id,
            fileName: fileName,
            fileExtension: ext,
            extractedText: annotated,
            originalCharCount: originalCount,
            isTruncated: true,
            retainedPercent: retainedPercent,
            storedFileName: storedFileName,
            rawByteCount: rawByteCount
        )
    }

    private static func performPDFOCR(from data: Data) -> String? {
        #if canImport(PDFKit) && canImport(Vision) && canImport(CoreGraphics)
        guard let document = PDFDocument(data: data), document.pageCount > 0 else {
            return nil
        }
        let totalPages = document.pageCount
        let pageLimit = min(totalPages, maxPDFOCRPages)
        var pageTexts: [String] = []

        for index in 0..<pageLimit {
            if Task.isCancelled { break }
            guard let page = document.page(at: index) else { continue }
            let recognized: String? = autoreleasepool {
                guard let cgImage = renderPDFPage(page, maxLongEdge: maxOCRPageLongEdge) else {
                    return nil
                }
                return recognizeText(in: cgImage)
            }
            if let recognized, !recognized.isEmpty {
                pageTexts.append("[Page \(index + 1)]\n\(recognized)")
            }
        }

        guard !pageTexts.isEmpty else { return nil }
        var joined = pageTexts.joined(separator: "\n\n")
        if totalPages > pageLimit {
            joined += "\n\n[... Scanned PDF: OCR applied to first \(pageLimit) of \(totalPages) pages ...]"
        }
        return joined
        #else
        return nil
        #endif
    }

    #if canImport(PDFKit) && canImport(CoreGraphics)
    private static func renderPDFPage(_ page: PDFPage, maxLongEdge: CGFloat) -> CGImage? {
        let bounds = page.bounds(for: .mediaBox)
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let longEdge = max(bounds.width, bounds.height)
        let scale = min(2.0, maxLongEdge / longEdge)
        let pixelWidth = max(1, Int((bounds.width * scale).rounded()))
        let pixelHeight = max(1, Int((bounds.height * scale).rounded()))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -bounds.origin.x, y: -bounds.origin.y)
        page.draw(with: .mediaBox, to: context)
        return context.makeImage()
    }
    #endif

    #if canImport(Vision) && canImport(CoreGraphics)
    private static func recognizeText(in image: CGImage) -> String? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        let lines = (request.results ?? []).compactMap { observation in
            observation.topCandidates(1).first?.string
        }
        let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }
    #endif

    private static func extractPDFText(from url: URL, fileName: String) throws -> String {
        #if canImport(PDFKit)
        guard let document = PDFDocument(url: url) else {
            throw ExtractionError.unreadableFile(fileName)
        }
        var pages: [String] = []
        pages.reserveCapacity(document.pageCount)
        for index in 0..<document.pageCount {
            if let pageText = document.page(at: index)?.string {
                let trimmed = pageText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    pages.append(trimmed)
                }
            }
        }
        let joined = pages.joined(separator: "\n\n")
        guard !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ExtractionError.emptyPDF(fileName)
        }
        return joined
        #else
        throw ExtractionError.pdfUnsupportedOnPlatform
        #endif
    }

    private static func readBoundedData(from url: URL, fileName: String) throws -> Data {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            guard size > 0 else {
                throw ExtractionError.emptyFile(fileName)
            }
            guard size <= maximumRawPDFBytes else {
                throw ExtractionError.fileTooLarge(fileName, maxMB: maximumRawPDFBytes / (1024 * 1024))
            }
        }
        let data: Data
        do {
            data = try Data(contentsOf: url, options: [.mappedIfSafe])
        } catch {
            throw ExtractionError.unreadableFile(fileName)
        }
        guard !data.isEmpty else {
            throw ExtractionError.emptyFile(fileName)
        }
        guard data.count <= maximumRawPDFBytes else {
            throw ExtractionError.fileTooLarge(fileName, maxMB: maximumRawPDFBytes / (1024 * 1024))
        }
        return data
    }

    private static func extractPlainText(from url: URL, fileName: String) throws -> String {
        let data = try readBoundedData(from: url, fileName: fileName)
        // Reject obvious binary files (e.g. executables, archives, images) by checking for NUL bytes
        // in the leading prefix unless it looks like UTF-16 BOM.
        let hasUTF16BOM = data.starts(with: [0xFE, 0xFF]) || data.starts(with: [0xFF, 0xFE])
        if !hasUTF16BOM, data.prefix(4_096).contains(0x00) {
            throw ExtractionError.unsupportedBinary(fileName)
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let utf16 = String(data: data, encoding: .utf16) {
            return utf16
        }
        if let latin1 = String(data: data, encoding: .isoLatin1) {
            return latin1
        }
        throw ExtractionError.unsupportedBinary(fileName)
    }

    static func truncateCleanly(_ text: String, maxCharacters: Int) -> String {
        guard text.count > maxCharacters else { return text }
        let limitIndex = text.index(text.startIndex, offsetBy: maxCharacters)
        let prefix = text[..<limitIndex]
        // Prefer breaking at a newline or space within the final 15% so lines/words aren't split mid-token.
        let minBreakOffset = Int(Double(maxCharacters) * 0.85)
        let minBreakIndex = text.index(text.startIndex, offsetBy: minBreakOffset)
        if let newlineIndex = prefix.lastIndex(of: "\n"), newlineIndex >= minBreakIndex {
            return String(prefix[..<newlineIndex])
        }
        if let spaceIndex = prefix.lastIndex(of: " "), spaceIndex >= minBreakIndex {
            return String(prefix[..<spaceIndex])
        }
        return String(prefix)
    }
}
