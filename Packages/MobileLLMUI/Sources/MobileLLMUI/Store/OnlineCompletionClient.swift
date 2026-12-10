// SPDX-License-Identifier: MIT

import Foundation
import LLMCore

/// Wire dialect of an OpenAI-compatible endpoint.
public enum OnlineWireDialect: Equatable, Sendable {
    case responses
    case chatCompletions
}

/// Failures the client itself decides on. Transport errors (`URLError`, cancellation) propagate unchanged
/// so callers can tell "the service is broken" from "the user stopped".
public enum OnlineCompletionError: Error, LocalizedError, Equatable {
    /// Base URL invalid or no model id configured. Never guess a model name.
    case invalidConfiguration
    /// The service answered with a non-2xx status.
    case badStatus(Int)
    /// The service answered with a non-2xx status and a summarized error body.
    case badStatusWithDetail(Int, String)
    /// 2xx, but no usable text in the body.
    case unusableResponse

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration:
            return "Invalid online service configuration."
        case .badStatus(let code):
            return "The online service returned HTTP \(code)."
        case .badStatusWithDetail(let code, let detail):
            return "The online service returned HTTP \(code): \(detail)"
        case .unusableResponse:
            return "The online service returned an unusable response."
        }
    }
}

/// Negotiated wire dialect per normalized base URL, so a gateway that only implements /chat/completions
/// is not probed on every call. Mirrors the agent runtime's provider cache.
public final class OnlineDialectCache: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: OnlineWireDialect] = [:]

    public init() {}

    public subscript(key: String) -> OnlineWireDialect? {
        get { lock.withLock { storage[key] } }
        set { lock.withLock { storage[key] = newValue } }
    }
}

/// One-shot, non-streaming completion against an OpenAI-compatible service: `/responses` first, falling
/// back once to `/chat/completions` on 404/405. Deliberately light — it never touches the agent runtime's
/// authorization pipeline; callers that need approval (web search) run it inside their own boundary.
public struct OnlineCompletionClient: Sendable {
    public struct Message: Sendable, Equatable {
        public let role: String
        public let content: String
        public let imageURL: String?
        public init(role: String, content: String, imageURL: String? = nil) {
            self.role = role
            self.content = content
            self.imageURL = imageURL
        }
    }

    /// Shared long-timeout session for large multimodal uploads (`vision_analysis`), avoiding the
    /// 60s request timeout of `URLSession.shared` while reusing connection pools without leaking sessions.
    public static let longTimeoutSession: URLSession = makeLongTimeoutSession()

    public static func makeLongTimeoutSession(
        requestTimeout: TimeInterval = 180,
        resourceTimeout: TimeInterval = 300
    ) -> URLSession {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        return URLSession(configuration: config)
    }

    private let session: URLSession
    private let dialects: OnlineDialectCache

    public init(session: URLSession = .shared, dialects: OnlineDialectCache = OnlineDialectCache()) {
        self.session = session
        self.dialects = dialects
    }

    /// Normalized base URL used as the dialect-cache key (the request itself keeps the user's casing).
    static func requestBase(for service: OnlineService) -> (raw: String, key: String)? {
        let rawBaseURL = service.baseURL.isEmpty ? OpenAIServiceConfiguration.defaultBaseURL : service.baseURL
        guard let base = URL(string: rawBaseURL), OpenAIServiceConfiguration.isValidBaseURL(base) else {
            return nil
        }
        let raw = base.absoluteString.hasSuffix("/")
            ? String(base.absoluteString.dropLast())
            : base.absoluteString
        return (raw, raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    static func resolvedEndpoint(base: String, dialect: OnlineWireDialect) -> URL? {
        let lower = base.lowercased()
        let target = dialect == .chatCompletions ? "/chat/completions" : "/responses"
        if lower.hasSuffix(target) {
            return URL(string: base)
        }
        if dialect == .chatCompletions, lower.hasSuffix("/responses") {
            let trimmed = String(base.dropLast("/responses".count))
            return URL(string: trimmed + target)
        }
        if dialect == .responses, lower.hasSuffix("/chat/completions") {
            let trimmed = String(base.dropLast("/chat/completions".count))
            return URL(string: trimmed + target)
        }
        return URL(string: base + target)
    }

    static func preferredInitialDialect(
        for base: (raw: String, key: String),
        cache: OnlineDialectCache
    ) -> OnlineWireDialect {
        if let cached = cache[base.key] {
            return cached
        }
        if base.key.hasSuffix("/chat/completions") {
            return .chatCompletions
        }
        let host = URL(string: base.raw)?.host?.lowercased() ?? ""
        if host == "api.deepseek.com" || host.hasSuffix(".deepseek.com") {
            return .chatCompletions
        }
        return .responses
    }

    public func complete(
        service: OnlineService,
        apiKey: String,
        messages: [Message],
        temperature: Double = 0.2,
        maxOutputTokens: Int = 512,
        includeNativeWebSearch: Bool = false,
        timeout: TimeInterval = 30
    ) async throws -> String {
        guard let base = Self.requestBase(for: service),
              let model = service.modelID, !model.isEmpty
        else { throw OnlineCompletionError.invalidConfiguration }

        let payload: [[String: Any]] = messages.map { msg in
            guard let img = msg.imageURL, !img.isEmpty else {
                return ["role": msg.role, "content": msg.content]
            }
            let partType = msg.role == "assistant" ? "output_text" : "input_text"
            return ["role": msg.role, "content": [
                ["type": partType, "text": msg.content],
                ["type": "input_image", "image_url": img],
            ]]
        }
        let chatPayload: [[String: Any]] = messages.map { msg in
            guard let img = msg.imageURL, !img.isEmpty else {
                return ["role": msg.role, "content": msg.content]
            }
            return ["role": msg.role, "content": [
                ["type": "text", "text": msg.content],
                ["type": "image_url", "image_url": ["url": img]],
            ]]
        }

        func makeRequest(_ dialect: OnlineWireDialect) throws -> URLRequest {
            guard let url = Self.resolvedEndpoint(base: base.raw, dialect: dialect) else {
                throw OnlineCompletionError.invalidConfiguration
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !apiKey.isEmpty {
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
            request.timeoutInterval = timeout
            var body: [String: Any] = dialect == .responses
                ? ["model": model, "input": payload, "temperature": temperature,
                   "max_output_tokens": maxOutputTokens]
                : ["model": model, "messages": chatPayload, "temperature": temperature,
                   "max_tokens": maxOutputTokens]
            if includeNativeWebSearch {
                body["tools"] = [["type": "web_search"]]
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            return request
        }

        var current = Self.preferredInitialDialect(for: base, cache: dialects)
        var lastStatus: Int?
        var lastData: Data?
        for attempt in 0..<2 {
            let (data, response) = try await session.data(for: try makeRequest(current))
            if let http = response as? HTTPURLResponse {
                lastStatus = http.statusCode
                lastData = data
                if (200...299).contains(http.statusCode) {
                    if let text = Self.extractText(data, dialect: current) {
                        dialects[base.key] = current
                        return text
                    }
                    throw OnlineCompletionError.unusableResponse
                }
                if (http.statusCode == 404 || http.statusCode == 405),
                   current == .responses, attempt == 0 {
                    // One-dialect gateway: remember and retry once via the legacy endpoint.
                    dialects[base.key] = .chatCompletions
                    current = .chatCompletions
                    continue
                }
            }
            break
        }
        if let lastStatus {
            if lastStatus == 400, includeNativeWebSearch,
               let lastData, let body = String(data: lastData, encoding: .utf8),
               body.localizedCaseInsensitiveContains("web_search")
                || body.localizedCaseInsensitiveContains("tool")
            {
                let hint = "This service may not accept native web_search tool declarations; try turning off Native web search in Settings → Online models."
                let detail = Self.extractErrorSummary(from: body).map { "\($0) \(hint)" } ?? hint
                throw OnlineCompletionError.badStatusWithDetail(400, detail)
            }
            throw OnlineCompletionError.badStatus(lastStatus)
        }
        throw OnlineCompletionError.unusableResponse
    }

    /// Performs a cloud-backed web search query using the configured online service.
    public func webSearch(
        service: OnlineService,
        apiKey: String,
        query: String,
        timeout: TimeInterval = 30
    ) async throws -> String {
        let systemPrompt = """
            You are a real-time web search backend. Search the web for the user's query and return \
            concise factual findings with source URLs and dates when available. Do not speculate or \
            fabricate sources; if no reliable results are found, state that clearly.
            """
        let messages = [
            Message(role: "system", content: systemPrompt),
            Message(role: "user", content: query),
        ]
        return try await complete(
            service: service,
            apiKey: apiKey,
            messages: messages,
            temperature: 0.2,
            maxOutputTokens: 1024,
            includeNativeWebSearch: service.supportsNativeWebSearch,
            timeout: timeout
        )
    }

    public struct MultimodalAttachment: Sendable, Equatable {
        public let fileName: String
        public let mimeType: String
        public let data: Data
        public let fallbackText: String?

        public init(
            fileName: String,
            mimeType: String,
            data: Data,
            fallbackText: String? = nil
        ) {
            self.fileName = fileName
            self.mimeType = mimeType
            self.data = data
            self.fallbackText = fallbackText
        }
    }

    private static let inlineTextExtensions: Set<String> = [
        "txt", "md", "markdown", "csv", "tsv", "json", "yaml", "yml",
        "xml", "html", "htm", "css", "js", "ts", "tsx", "jsx",
        "py", "swift", "kt", "java", "c", "cpp", "h", "hpp",
        "rs", "go", "rb", "php", "sh", "sql", "log", "ini", "toml",
    ]

    /// Decodes plain-text / source-code attachments as full UTF-8 text (without local 32k truncation)
    /// so every OpenAI-compatible multimodal gateway can read them reliably without `input_file` rejections.
    /// PDFs, Office files, images, audio, video, and binary blobs return `nil` and keep raw multimodal upload.
    public static func inlineUTF8Text(for attachment: MultimodalAttachment) -> String? {
        guard !attachment.data.isEmpty else { return nil }
        let lowerMime = attachment.mimeType.lowercased()
        let ext = (attachment.fileName as NSString).pathExtension.lowercased()
        let isTextMime = lowerMime.hasPrefix("text/")
            || [
                "application/json",
                "application/xml",
                "application/javascript",
                "application/x-yaml",
                "application/yaml",
            ].contains(lowerMime)
        guard isTextMime || inlineTextExtensions.contains(ext) else { return nil }
        let hasUTF16BOM = attachment.data.starts(with: [0xFE, 0xFF]) || attachment.data.starts(with: [0xFF, 0xFE])
        if !hasUTF16BOM, attachment.data.prefix(4_096).contains(0x00) {
            return nil
        }
        return String(data: attachment.data, encoding: .utf8)
    }

    /// Sends one or more user-attached files/images along with an inspection prompt to a configured
    /// online multimodal service using `/responses` with automatic `/chat/completions` fallback.
    public func analyzeAttachments(
        service: OnlineService,
        apiKey: String,
        prompt: String,
        attachments: [MultimodalAttachment],
        temperature: Double = 0.2,
        maxOutputTokens: Int = 4096,
        timeout: TimeInterval = 180
    ) async throws -> String {
        guard let base = Self.requestBase(for: service),
              let model = service.modelID, !model.isEmpty
        else { throw OnlineCompletionError.invalidConfiguration }

        let systemPrompt = """
            You are a multimodal file and image analysis backend for a local assistant. \
            Thoroughly and accurately inspect the attached image(s) and/or file(s) and directly answer \
            the prompt. Preserve important text, numbers, tables, code, and visual details. \
            Do not fabricate content that is not present in the attachments.
            """

        var baseUserText = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackBlocks = attachments.compactMap { item -> String? in
            guard item.data.isEmpty,
                  let text = item.fallbackText?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty
            else { return nil }
            return "<file name=\"\(item.fileName)\">\n\(text)\n</file>"
        }
        if !fallbackBlocks.isEmpty {
            baseUserText = fallbackBlocks.joined(separator: "\n\n") + "\n\n" + baseUserText
        }

        func makeRequest(_ dialect: OnlineWireDialect) throws -> URLRequest {
            guard let url = Self.resolvedEndpoint(base: base.raw, dialect: dialect) else {
                throw OnlineCompletionError.invalidConfiguration
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !apiKey.isEmpty {
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
            request.timeoutInterval = timeout
            // Construct ONLY the active dialect inside autoreleasepool so base64/dataURL buffers and
            // Objective-C bridged dictionaries are released before waiting on the network response.
            request.httpBody = try autoreleasepool {
                var inlineTextBlocks: [String] = []
                var mediaParts: [[String: Any]] = []

                for attachment in attachments where !attachment.data.isEmpty {
                    autoreleasepool {
                        if let text = Self.inlineUTF8Text(for: attachment) {
                            inlineTextBlocks.append("<file name=\"\(attachment.fileName)\">\n\(text)\n</file>")
                            return
                        }
                        let lowerMime = attachment.mimeType.lowercased()
                        let base64 = attachment.data.base64EncodedString()
                        if lowerMime.hasPrefix("audio/") {
                            let format = Self.audioFormat(fileName: attachment.fileName, mimeType: lowerMime)
                            mediaParts.append([
                                "type": "input_audio",
                                "input_audio": [
                                    "data": base64,
                                    "format": format,
                                ],
                            ])
                            return
                        }
                        let dataURL = "data:\(attachment.mimeType);base64,\(base64)"
                        if lowerMime.hasPrefix("image/") {
                            if dialect == .responses {
                                mediaParts.append([
                                    "type": "input_image",
                                    "image_url": dataURL,
                                ])
                            } else {
                                mediaParts.append([
                                    "type": "image_url",
                                    "image_url": ["url": dataURL],
                                ])
                            }
                        } else if dialect == .responses {
                            mediaParts.append([
                                "type": "input_file",
                                "filename": attachment.fileName,
                                "file_data": dataURL,
                            ])
                        } else {
                            mediaParts.append([
                                "type": "file",
                                "file": [
                                    "filename": attachment.fileName,
                                    "file_data": dataURL,
                                ],
                            ])
                        }
                    }
                }

                let combinedUserText = inlineTextBlocks.isEmpty
                    ? baseUserText
                    : inlineTextBlocks.joined(separator: "\n\n") + "\n\n" + baseUserText
                let textPartType = dialect == .responses ? "input_text" : "text"
                let parts: [[String: Any]] = [["type": textPartType, "text": combinedUserText]] + mediaParts
                let messages: [[String: Any]] = [
                    ["role": "system", "content": systemPrompt],
                    ["role": "user", "content": parts],
                ]
                let body: [String: Any] = dialect == .responses
                    ? ["model": model, "input": messages, "temperature": temperature,
                       "max_output_tokens": maxOutputTokens, "stream": true]
                    : ["model": model, "messages": messages, "temperature": temperature,
                       "max_tokens": maxOutputTokens, "stream": true]
                return try JSONSerialization.data(withJSONObject: body)
            }
            return request
        }

        var current = Self.preferredInitialDialect(for: base, cache: dialects)
        var lastStatus: Int?
        var lastErrorDetail: String?
        for attempt in 0..<2 {
            let (bytes, response) = try await session.bytes(for: try makeRequest(current))
            if let http = response as? HTTPURLResponse {
                lastStatus = http.statusCode
                if (200...299).contains(http.statusCode) {
                    let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
                    let text: String?
                    if contentType.contains("text/event-stream") {
                        text = try await Self.readSSEStream(bytes: bytes, dialect: current)
                    } else {
                        text = try await Self.readJSONOrSSEFallback(bytes: bytes, dialect: current)
                    }
                    if let text, !text.isEmpty {
                        dialects[base.key] = current
                        return text
                    }
                    throw OnlineCompletionError.unusableResponse
                }
                if (http.statusCode == 404 || http.statusCode == 405 || http.statusCode == 501),
                   current == .responses, attempt == 0 {
                    dialects[base.key] = .chatCompletions
                    current = .chatCompletions
                    continue
                }
                lastErrorDetail = await Self.readErrorDetail(bytes: bytes)
            }
            break
        }
        if let lastStatus {
            if let lastErrorDetail, !lastErrorDetail.isEmpty {
                throw OnlineCompletionError.badStatusWithDetail(lastStatus, lastErrorDetail)
            }
            throw OnlineCompletionError.badStatus(lastStatus)
        }
        throw OnlineCompletionError.unusableResponse
    }

    private static let maximumResponseBytes = 4 * 1024 * 1024
    private static let maximumErrorResponseBytes = 8 * 1024

    static func isSSEDoneLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("data:") else { return false }
        return String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces) == "[DONE]"
    }

    private static func readSSEStream(
        bytes: URLSession.AsyncBytes,
        dialect: OnlineWireDialect
    ) async throws -> String? {
        var accumulated = ""
        var completedFallback: String?
        var totalBytes = 0
        for try await line in bytes.lines {
            try Task.checkCancellation()
            if isSSEDoneLine(line) { break }
            totalBytes += line.utf8.count + 1
            if totalBytes > maximumResponseBytes { break }
            guard let payload = sseDataPayload(from: line) else { continue }
            if let delta = extractStreamDelta(fromSSEData: payload, dialect: dialect) {
                accumulated += delta
                if accumulated.utf8.count > maximumResponseBytes { break }
            } else if dialect == .responses,
                      let completed = extractCompletedResponsesText(fromSSEData: payload) {
                completedFallback = completed
            }
        }
        let result = accumulated.isEmpty ? completedFallback : accumulated
        return result?.isEmpty == false ? result : nil
    }

    private static func readJSONOrSSEFallback(
        bytes: URLSession.AsyncBytes,
        dialect: OnlineWireDialect
    ) async throws -> String? {
        var lines: [String] = []
        var totalBytes = 0
        var sawSSEData = false
        for try await line in bytes.lines {
            try Task.checkCancellation()
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("data:") {
                sawSSEData = true
            }
            if sawSSEData && isSSEDoneLine(line) {
                break
            }
            totalBytes += line.utf8.count + 1
            if totalBytes > maximumResponseBytes { break }
            lines.append(line)
        }
        let joined = lines.joined(separator: "\n")
        if let jsonText = extractText(Data(joined.utf8), dialect: dialect), !jsonText.isEmpty {
            return jsonText
        }
        if joined.contains("data:") {
            var accumulated = ""
            var completedFallback: String?
            for line in lines {
                if isSSEDoneLine(line) { break }
                guard let payload = sseDataPayload(from: line) else { continue }
                if let delta = extractStreamDelta(fromSSEData: payload, dialect: dialect) {
                    accumulated += delta
                } else if dialect == .responses,
                          let completed = extractCompletedResponsesText(fromSSEData: payload) {
                    completedFallback = completed
                }
            }
            let result = accumulated.isEmpty ? completedFallback : accumulated
            return result?.isEmpty == false ? result : nil
        }
        return nil
    }

    private static func readErrorDetail(bytes: URLSession.AsyncBytes) async -> String? {
        var lines: [String] = []
        var totalBytes = 0
        do {
            for try await line in bytes.lines {
                try Task.checkCancellation()
                totalBytes += line.utf8.count + 1
                lines.append(line)
                if totalBytes >= maximumErrorResponseBytes { break }
            }
        } catch {
            // Never let reading an error body mask the HTTP status code.
        }
        guard !lines.isEmpty else { return nil }
        return extractErrorSummary(from: lines.joined(separator: "\n"))
    }

    static func extractErrorSummary(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "{}" else { return nil }

        var candidate = trimmed
        if let data = trimmed.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let errorObj = json["error"] as? [String: Any],
               let message = errorObj["message"] as? String {
                candidate = message
            } else if let errorString = json["error"] as? String {
                candidate = errorString
            } else if let message = json["message"] as? String {
                candidate = message
            } else if let detail = json["detail"] as? String {
                candidate = detail
            }
        }

        let collapsed = candidate
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty, collapsed != "{}" else { return nil }
        if collapsed.count > 300 {
            return String(collapsed.prefix(300)) + "..."
        }
        return collapsed
    }

    static func sseDataPayload(from line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("data:") else { return nil }
        let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        guard !payload.isEmpty, payload != "[DONE]" else { return nil }
        return payload
    }

    static func extractStreamDelta(fromSSEData payload: String, dialect: OnlineWireDialect) -> String? {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != "[DONE]",
              let data = trimmed.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        if dialect == .responses {
            if let type = json["type"] as? String {
                if type == "response.output_text.delta", let delta = json["delta"] as? String {
                    return delta
                }
                return nil
            }
            if let delta = json["delta"] as? String {
                return delta
            }
            return nil
        }

        guard let choices = json["choices"] as? [[String: Any]],
              let first = choices.first
        else { return nil }

        if let delta = first["delta"] as? [String: Any] {
            if let content = delta["content"] as? String {
                return content
            }
            if let parts = delta["content"] as? [[String: Any]] {
                let joined = parts.compactMap { $0["text"] as? String }.joined()
                return joined.isEmpty ? nil : joined
            }
        }
        if let message = first["message"] as? [String: Any] {
            if let content = message["content"] as? String {
                return content
            }
            if let parts = message["content"] as? [[String: Any]] {
                let joined = parts.compactMap { $0["text"] as? String }.joined()
                return joined.isEmpty ? nil : joined
            }
        }
        return nil
    }

    static func extractCompletedResponsesText(fromSSEData payload: String) -> String? {
        guard let data = payload.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["type"] as? String) == "response.completed",
              let responseObj = json["response"] as? [String: Any],
              let responseData = try? JSONSerialization.data(withJSONObject: responseObj)
        else { return nil }
        return extractText(responseData, dialect: .responses)
    }

    private static func audioFormat(fileName: String, mimeType: String) -> String {
        let ext = (fileName as NSString).pathExtension.lowercased()
        if !ext.isEmpty { return ext }
        switch mimeType.lowercased() {
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/wav", "audio/x-wav": return "wav"
        case "audio/mp4", "audio/m4a": return "m4a"
        case "audio/aac": return "aac"
        case "audio/flac": return "flac"
        case "audio/ogg": return "ogg"
        case "audio/opus": return "opus"
        default: return "mp3"
        }
    }

    static func extractText(_ data: Data, dialect: OnlineWireDialect) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if dialect == .responses {
            // Responses API: simplified top-level "output_text", or structured output[].content[].text.
            if let text = json["output_text"] as? String { return text }
            guard let output = json["output"] as? [[String: Any]] else { return nil }
            let messages = output.filter { ($0["type"] as? String) == "message" }
            guard !messages.isEmpty else { return nil }
            return messages
                .compactMap { $0["content"] as? [[String: Any]] }
                .flatMap { $0 }
                .compactMap { $0["text"] as? String }
                .joined()
        }
        guard let choices = json["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any] else { return nil }
        if let content = message["content"] as? String {
            return content
        }
        if let parts = message["content"] as? [[String: Any]] {
            let joined = parts.compactMap { $0["text"] as? String }.joined()
            return joined.isEmpty ? nil : joined
        }
        return nil
    }

    public enum GeneratedImagePayload: Sendable, Equatable {
        case base64(Data)
        case remoteURL(URL)
    }

    /// Generates an image via the configured online service using either OpenAI Images API
    /// (`/images/generations`) or the chat/responses completion endpoint.
    public func generateImage(
        service: OnlineService,
        apiKey: String,
        arguments: ImageGenerationArguments,
        cloudProtocol: ImageGenerationCloudProtocol,
        timeout: TimeInterval = 90
    ) async throws -> GeneratedImagePayload {
        switch cloudProtocol {
        case .imagesAPI:
            return try await generateViaImagesAPI(
                service: service,
                apiKey: apiKey,
                arguments: arguments,
                timeout: timeout
            )
        case .chatAPI:
            let resolvedImageURL = Self.resolveWireImageURL(arguments.imageURL)
            let prompt = "Generate an image for the following description and return the image:\n"
                + "\(arguments.prompt)\n"
                + "(Requested size: \(arguments.width)x\(arguments.height))"
            let reply = try await complete(
                service: service,
                apiKey: apiKey,
                messages: [Message(role: "user", content: prompt, imageURL: resolvedImageURL)],
                temperature: 0.7,
                maxOutputTokens: 4096,
                timeout: timeout
            )
            if let payload = Self.extractImagePayload(fromText: reply) {
                return payload
            }
            throw OnlineCompletionError.unusableResponse
        }
    }

    public static func resolveWireImageURL(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if raw.hasPrefix("mobilellm-image://") {
            let cleanName = String(raw.dropFirst("mobilellm-image://".count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let fileName = (cleanName as NSString).lastPathComponent
            if !fileName.isEmpty, fileName != ".", fileName != "..",
               let fileURL = MarkdownImageDiskStore.imagesDirectory?.appendingPathComponent(fileName),
               let data = try? Data(contentsOf: fileURL), !data.isEmpty {
                let ext = MarkdownImageDiskStore.extFor(data: data)
                let mime = ext == "jpg" ? "image/jpeg" : "image/\(ext)"
                return "data:\(mime);base64,\(data.base64EncodedString())"
            }
            return nil
        }
        return raw
    }

    private func generateViaImagesAPI(
        service: OnlineService,
        apiKey: String,
        arguments: ImageGenerationArguments,
        timeout: TimeInterval
    ) async throws -> GeneratedImagePayload {
        guard let base = Self.requestBase(for: service),
              let model = service.modelID, !model.isEmpty,
              let url = URL(string: base.raw + "/images/generations")
        else { throw OnlineCompletionError.invalidConfiguration }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.timeoutInterval = timeout
        var body: [String: Any] = [
            "model": model,
            "prompt": arguments.prompt,
            "size": "\(arguments.width)x\(arguments.height)",
            "n": 1,
        ]
        if let resolvedImageURL = Self.resolveWireImageURL(arguments.imageURL) {
            body["image_url"] = resolvedImageURL
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw OnlineCompletionError.unusableResponse
        }
        guard (200...299).contains(http.statusCode) else {
            throw OnlineCompletionError.badStatus(http.statusCode)
        }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let items = json["data"] as? [[String: Any]],
           let first = items.first {
            if let b64 = first["b64_json"] as? String,
               let decoded = Data(base64Encoded: b64), !decoded.isEmpty {
                return .base64(decoded)
            }
            if let urlStr = first["url"] as? String {
                if urlStr.hasPrefix("data:image/"),
                   let payload = Self.extractImagePayload(fromText: urlStr) {
                    return payload
                }
                if let remoteURL = URL(string: urlStr) {
                    return .remoteURL(remoteURL)
                }
            }
        }
        throw OnlineCompletionError.unusableResponse
    }

    /// Extracts base64 image data or an HTTP(S) image URL from markdown or raw model text.
    public static func extractImagePayload(fromText text: String) -> GeneratedImagePayload? {
        for item in MobileLLMUI.Message.extractedMarkdownImages(from: text) {
            switch item {
            case let .base64(data, _):
                return .base64(data)
            case let .remote(url):
                return .remoteURL(url)
            case .localImage:
                continue
            }
        }
        if let range = text.range(of: #"data:image\/[a-zA-Z0-9.+-]+;base64,[A-Za-z0-9+/=]+"#, options: .regularExpression) {
            let dataURI = String(text[range])
            if let comma = dataURI.firstIndex(of: ",") {
                let b64 = String(dataURI[dataURI.index(after: comma)...])
                if let data = Data(base64Encoded: b64), !data.isEmpty {
                    return .base64(data)
                }
            }
        }
        if let range = text.range(of: #"https?:\/\/[^\s\)\"'>]+"#, options: .regularExpression),
           let url = URL(string: String(text[range])) {
            return .remoteURL(url)
        }
        return nil
    }
}
