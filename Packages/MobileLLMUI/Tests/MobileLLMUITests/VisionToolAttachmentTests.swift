// SPDX-License-Identifier: MIT

import XCTest
import AppRuntime
@testable import MobileLLMUI
@testable import LLMCore

@MainActor
final class VisionToolAttachmentTests: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        suite = "VisionToolAttachmentTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        tempDir = FileManager.default.temporaryDirectory.appending(component: suite)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    func testVisionToolDefaultsOffAndMigratesExistingSnapshots() throws {
        let fresh = AppSettings(defaults: defaults)
        XCTAssertTrue(fresh.disabledBuiltInTools.contains(ToolID.visionAnalysis.rawValue))
        XCTAssertFalse(fresh.isVisionToolEnabled)
        XCTAssertFalse(fresh.hasConfiguredCloudVisionTool)
        XCTAssertNil(fresh.visionOnlineServiceID)

        // Simulate an upgraded snapshot that predates `vision_analysis` with empty disabledBuiltInTools.
        let legacySuite = "VisionLegacy-\(UUID().uuidString)"
        let legacyDefaults = UserDefaults(suiteName: legacySuite)!
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
        let legacyJSON = Data("""
        {"defaultModelID":"bonsai-8b","systemPrompt":"keep","systemPromptSeeded":true,
         "thinkingDefault":true,"thinkingDisplay":"autoCollapse","toolsEnabled":true,
         "disabledBuiltInTools":[],"temperature":0.7,"topP":0.95,"topK":20,
         "repetitionPenalty":1.05,"maxTokens":1024,"contextLength":8192,"kvBits":4,"appearance":"system"}
        """.utf8)
        legacyDefaults.set(legacyJSON, forKey: "mobileLLM.settings.v1")
        let migrated = AppSettings(defaults: legacyDefaults)
        XCTAssertTrue(
            migrated.disabledBuiltInTools.contains(ToolID.visionAnalysis.rawValue),
            "upgraded installs without visionToolDefaultApplied start with vision_analysis disabled"
        )

        // Explicitly enabling vision_analysis + selecting a service persists and clears on delete.
        migrated.disabledBuiltInTools.remove(ToolID.visionAnalysis.rawValue)
        let service = OnlineService(
            id: "vision-svc",
            name: "GPT-4o",
            baseURL: "https://api.openai.com/v1",
            modelID: "gpt-4o"
        )
        migrated.upsertOnlineService(service)
        migrated.visionOnlineServiceID = service.id

        let reloaded = AppSettings(defaults: legacyDefaults)
        XCTAssertFalse(reloaded.disabledBuiltInTools.contains(ToolID.visionAnalysis.rawValue))
        XCTAssertTrue(reloaded.isVisionToolEnabled)
        XCTAssertTrue(reloaded.hasConfiguredCloudVisionTool)
        XCTAssertEqual(reloaded.visionOnlineServiceID, "vision-svc")

        reloaded.removeOnlineService(id: "vision-svc")
        XCTAssertNil(reloaded.visionOnlineServiceID)
        XCTAssertFalse(reloaded.hasConfiguredCloudVisionTool)
    }

    func testChatStoreUploadFileAndVisionToolStateMatrix() {
        let settings = AppSettings(defaults: defaults)
        let store = ConversationStore(directory: tempDir)
        let chat = ChatStore(
            engine: RecordingEngine(),
            store: store,
            settings: settings,
            activeModel: LoadedModel(
                model: LLMCatalog.bonsai8b,
                variant: LLMCatalog.bonsai8b.defaultVariantValue
            )
        )

        // 1. Default: toolsEnabled = false, vision_analysis disabled -> Upload File hidden.
        settings.toolsEnabled = false
        XCTAssertFalse(chat.canShowUploadFile)
        XCTAssertFalse(chat.usesCloudVisionToolForAttachments)

        // 2. Tools master switch ON, vision_analysis still OFF -> Upload File hidden.
        settings.toolsEnabled = true
        XCTAssertFalse(chat.canShowUploadFile)

        // 3. Vision tool ON, Tools master switch OFF -> Upload File hidden.
        settings.disabledBuiltInTools.remove(ToolID.visionAnalysis.rawValue)
        settings.toolsEnabled = false
        XCTAssertFalse(chat.canShowUploadFile)

        // 4. Tools ON + vision_analysis ON, NO cloud service -> Upload File shown, on-device mode.
        settings.toolsEnabled = true
        XCTAssertTrue(chat.canShowUploadFile)
        XCTAssertFalse(chat.usesCloudVisionToolForAttachments)

        // 5. Tools ON + vision_analysis ON + cloud service selected -> Upload File shown, cloud tool mode.
        let visionSvc = OnlineService(
            id: "cloud-vision",
            name: "Cloud Vision",
            baseURL: "https://api.openai.com/v1",
            modelID: "gpt-4o",
            isEnabled: false,
            supportsVision: true
        )
        settings.upsertOnlineService(visionSvc)
        settings.visionOnlineServiceID = visionSvc.id
        XCTAssertTrue(chat.canShowUploadFile)
        XCTAssertTrue(chat.usesCloudVisionToolForAttachments)

        // 6. Online main model with supportsVision == true bypasses vision_analysis tool.
        settings.setOnlineServiceEnabled(id: visionSvc.id, enabled: true)
        XCTAssertTrue(chat.isOnlineDirectVisionActive)
        XCTAssertTrue(chat.canShowUploadFile)
        XCTAssertFalse(chat.usesCloudVisionToolForAttachments)

        // Even if tools are disabled, an online model with supportsVision keeps Upload File visible.
        settings.toolsEnabled = false
        XCTAssertTrue(chat.canShowUploadFile)
    }

    func testStageRawFileForCloudVisionAcceptsArbitraryOfficeFile() throws {
        let docxURL = tempDir.appending(component: "quarterly.docx")
        let rawBytes = Data([0x50, 0x4B, 0x03, 0x04, 0x00, 0x01, 0x02, 0x03]) // ZIP/DOCX header with NUL byte
        try rawBytes.write(to: docxURL)

        let staged = try DocumentTextExtractor.stageRawFileForCloudVision(from: docxURL)
        defer { try? FileManager.default.removeItem(at: staged.stagedFileURL) }

        XCTAssertEqual(staged.attachment.fileName, "quarterly.docx")
        XCTAssertEqual(staged.attachment.fileExtension, "docx")
        XCTAssertEqual(
            staged.attachment.mimeType,
            "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        )
        XCTAssertEqual(staged.attachment.resolvedMediaKind, .document)
        XCTAssertEqual(staged.attachment.routedViaVisionTool, true)
        XCTAssertEqual(staged.attachment.rawByteCount, rawBytes.count)
        XCTAssertEqual(staged.attachment.extractedText, "")
        XCTAssertEqual(try Data(contentsOf: staged.stagedFileURL), rawBytes)

        let emptyURL = tempDir.appending(component: "empty.docx")
        try Data().write(to: emptyURL)
        XCTAssertThrowsError(try DocumentTextExtractor.stageRawFileForCloudVision(from: emptyURL))
    }

    func testManifestModelInputTextAndAttachmentResolver() async throws {
        let store = ConversationStore(directory: tempDir)
        let imageRef = ImageRef()
        let imageBytes = makeTestImageData(width: 64, height: 64)
        try await store.writeAttachment(imageBytes, id: imageRef.id)

        let docAttachment = FileAttachment(
            fileName: "slides.pptx",
            fileExtension: "pptx",
            extractedText: "",
            originalCharCount: 0,
            storedFileName: "stored-slides.pptx",
            rawByteCount: 128,
            mimeType: "application/vnd.openxmlformats-officedocument.presentationml.presentation",
            mediaKind: .document,
            routedViaVisionTool: true
        )
        let docBytes = Data("pptx-payload".utf8)
        try await store.writeAttachmentFile(docBytes, fileName: "stored-slides.pptx")

        let userMsg = Message(
            role: .user,
            answer: "Compare these two",
            attachments: [imageRef],
            fileAttachments: [docAttachment]
        )

        let delegatedPrompt = userMsg.modelInputText(delegateAttachmentsToVisionTool: true)
        XCTAssertTrue(delegatedPrompt.contains("<attached_file name=\"slides.pptx\""))
        XCTAssertTrue(delegatedPrompt.contains("<attached_image id=\"image_1\" />"))
        XCTAssertTrue(delegatedPrompt.contains("vision_analysis"))
        XCTAssertTrue(delegatedPrompt.contains("Compare these two"))

        // Resolve all attachments from latest message.
        let allResolved = try await VisionAttachmentResolver.resolve(
            messages: [userMsg],
            store: store,
            requestedAttachment: nil
        )
        XCTAssertEqual(allResolved.count, 2)
        XCTAssertEqual(allResolved.map(\.fileName), ["slides.pptx", "image_1.jpg"])

        // Resolve a single image by alias.
        let imageOnly = try await VisionAttachmentResolver.resolve(
            messages: [userMsg],
            store: store,
            requestedAttachment: "image_1"
        )
        XCTAssertEqual(imageOnly.count, 1)
        XCTAssertEqual(imageOnly[0].mimeType, "image/jpeg")
        XCTAssertEqual(imageOnly[0].data, imageBytes)

        // Missing attachment throws descriptive error.
        do {
            _ = try await VisionAttachmentResolver.resolve(
                messages: [userMsg],
                store: store,
                requestedAttachment: "missing.pdf"
            )
            XCTFail("Expected attachmentNotFound")
        } catch let error as VisionAttachmentResolver.ResolveError {
            guard case let .attachmentNotFound(requested, available) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(requested, "missing.pdf")
            XCTAssertEqual(available, ["slides.pptx", "image_1.jpg"])
        }
    }

    func testInlineUTF8TextExtractsFullTextAndSkipsBinaryMedia() {
        let largeCode = String(repeating: "print('hello')\n", count: 3_000) // > 32,000 chars
        let pyAttachment = OnlineCompletionClient.MultimodalAttachment(
            fileName: "script.py",
            mimeType: "text/x-python",
            data: Data(largeCode.utf8)
        )
        XCTAssertEqual(OnlineCompletionClient.inlineUTF8Text(for: pyAttachment), largeCode)

        let jsonAttachment = OnlineCompletionClient.MultimodalAttachment(
            fileName: "config.json",
            mimeType: "application/json",
            data: Data(#"{"key":"value"}"#.utf8)
        )
        XCTAssertEqual(OnlineCompletionClient.inlineUTF8Text(for: jsonAttachment), #"{"key":"value"}"#)

        let pdfAttachment = OnlineCompletionClient.MultimodalAttachment(
            fileName: "doc.pdf",
            mimeType: "application/pdf",
            data: Data("%PDF-1.7".utf8)
        )
        XCTAssertNil(OnlineCompletionClient.inlineUTF8Text(for: pdfAttachment))

        let docxAttachment = OnlineCompletionClient.MultimodalAttachment(
            fileName: "sheet.docx",
            mimeType: "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
            data: Data([0x50, 0x4B, 0x03, 0x04])
        )
        XCTAssertNil(OnlineCompletionClient.inlineUTF8Text(for: docxAttachment))

        let nulTextAttachment = OnlineCompletionClient.MultimodalAttachment(
            fileName: "weird.txt",
            mimeType: "text/plain",
            data: Data([0x41, 0x00, 0x42])
        )
        XCTAssertNil(OnlineCompletionClient.inlineUTF8Text(for: nulTextAttachment))
    }

    func testEndpointResolutionInitialDialectAndSSEParsing() async throws {
        XCTAssertEqual(
            OnlineCompletionClient.resolvedEndpoint(
                base: "https://gateway.example.com/v1",
                dialect: .responses
            )?.absoluteString,
            "https://gateway.example.com/v1/responses"
        )
        XCTAssertEqual(
            OnlineCompletionClient.resolvedEndpoint(
                base: "https://gateway.example.com/v1/chat/completions",
                dialect: .chatCompletions
            )?.absoluteString,
            "https://gateway.example.com/v1/chat/completions"
        )
        XCTAssertEqual(
            OnlineCompletionClient.resolvedEndpoint(
                base: "https://gateway.example.com/v1/responses",
                dialect: .chatCompletions
            )?.absoluteString,
            "https://gateway.example.com/v1/chat/completions"
        )

        let cache = OnlineDialectCache()
        XCTAssertEqual(
            OnlineCompletionClient.preferredInitialDialect(
                for: ("https://gateway.example.com/v1/chat/completions", "https://gateway.example.com/v1/chat/completions"),
                cache: cache
            ),
            .chatCompletions
        )
        XCTAssertEqual(
            OnlineCompletionClient.preferredInitialDialect(
                for: ("https://api.deepseek.com/v1", "https://api.deepseek.com/v1"),
                cache: cache
            ),
            .chatCompletions
        )
        XCTAssertEqual(
            OnlineCompletionClient.preferredInitialDialect(
                for: ("https://gateway.example.com/v1", "https://gateway.example.com/v1"),
                cache: cache
            ),
            .responses
        )

        XCTAssertEqual(
            OnlineCompletionClient.extractStreamDelta(
                fromSSEData: #"{"choices":[{"delta":{"content":"Video "}}]}"#,
                dialect: .chatCompletions
            ),
            "Video "
        )
        XCTAssertEqual(
            OnlineCompletionClient.extractStreamDelta(
                fromSSEData: #"{"type":"response.output_text.delta","delta":"summary"}"#,
                dialect: .responses
            ),
            "summary"
        )
        XCTAssertNil(OnlineCompletionClient.extractStreamDelta(fromSSEData: "[DONE]", dialect: .chatCompletions))
        XCTAssertEqual(
            OnlineCompletionClient.extractCompletedResponsesText(
                fromSSEData: #"{"type":"response.completed","response":{"output_text":"Done"}}"#
            ),
            "Done"
        )

        // End-to-end SSE streaming test for analyzeAttachments with /chat/completions baseURL.
        VisionSSEStubProtocol.reset()
        VisionSSEStubProtocol.respond = { _ in
            let sse = [
                #"data: {"choices":[{"delta":{"content":"A person "}}]}"#,
                #"data: {"choices":[{"delta":{"content":"riding a bike."}}]}"#,
                "data: [DONE]",
            ].joined(separator: "\n\n")
            return (200, "text/event-stream", sse)
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [VisionSSEStubProtocol.self]
        let client = OnlineCompletionClient(session: URLSession(configuration: config))
        let service = OnlineService(
            id: "sse-svc",
            name: "SSE Service",
            baseURL: "https://gateway.example.com/v1/chat/completions",
            modelID: "gemini-2.5-flash",
            supportsVision: true
        )
        let video = OnlineCompletionClient.MultimodalAttachment(
            fileName: "clip.mp4",
            mimeType: "video/mp4",
            data: Data([0x00, 0x00, 0x00, 0x18])
        )
        let result = try await client.analyzeAttachments(
            service: service,
            apiKey: "test-key",
            prompt: "What happens in this video?",
            attachments: [video]
        )
        XCTAssertEqual(result, "A person riding a bike.")
        XCTAssertEqual(VisionSSEStubProtocol.paths, ["/v1/chat/completions"])
    }

    func testAnalyzeAttachmentsStopsAtDoneAndPreservesErrorDetails() async throws {
        XCTAssertTrue(OnlineCompletionClient.isSSEDoneLine("data: [DONE]"))
        XCTAssertTrue(OnlineCompletionClient.isSSEDoneLine("data:[DONE]"))
        XCTAssertFalse(OnlineCompletionClient.isSSEDoneLine(#"data: {"choices":[]}"#))

        XCTAssertEqual(
            OnlineCompletionClient.extractErrorSummary(from: #"{"error":{"message":"Video exceeds 20MB limit"}}"#),
            "Video exceeds 20MB limit"
        )
        XCTAssertEqual(
            OnlineCompletionClient.extractErrorSummary(from: "  Gateway\n  overloaded  "),
            "Gateway overloaded"
        )
        XCTAssertNil(OnlineCompletionClient.extractErrorSummary(from: "{}"))
        XCTAssertNil(OnlineCompletionClient.extractErrorSummary(from: "   \n  "))

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [VisionSSEStubProtocol.self]
        let session = URLSession(configuration: config)
        let cache = OnlineDialectCache()
        let client = OnlineCompletionClient(session: session, dialects: cache)
        let service = OnlineService(
            id: "sse-err-svc",
            name: "SSE Err Service",
            baseURL: "https://gateway.example.com/v1",
            modelID: "gemini-2.5-flash",
            supportsVision: true
        )
        let video = OnlineCompletionClient.MultimodalAttachment(
            fileName: "clip.mp4",
            mimeType: "video/mp4",
            data: Data([0x00, 0x00, 0x00, 0x18])
        )

        // 1. SSE reading stops at `data: [DONE]` and ignores trailing chunks.
        VisionSSEStubProtocol.reset()
        VisionSSEStubProtocol.respond = { path in
            if path.hasSuffix("/responses") {
                return (501, "application/json", #"{"error":"Not implemented"}"#)
            }
            let sse = [
                #"data: {"choices":[{"delta":{"content":"First part."}}]}"#,
                "data: [DONE]",
                #"data: {"choices":[{"delta":{"content":" Trailing ignored."}}]}"#,
            ].joined(separator: "\n\n")
            return (200, "text/event-stream", sse)
        }
        let result = try await client.analyzeAttachments(
            service: service,
            apiKey: "test-key",
            prompt: "Summarize video",
            attachments: [video]
        )
        XCTAssertEqual(result, "First part.")
        XCTAssertEqual(VisionSSEStubProtocol.paths, ["/v1/responses", "/v1/chat/completions"])
        XCTAssertEqual(cache["https://gateway.example.com/v1"], .chatCompletions)

        // 2. Non-2xx JSON error detail is preserved via .badStatusWithDetail.
        VisionSSEStubProtocol.reset()
        VisionSSEStubProtocol.respond = { _ in
            (413, "application/json", #"{"error":{"message":"Video exceeds 20MB limit"}}"#)
        }
        do {
            _ = try await client.analyzeAttachments(
                service: service,
                apiKey: "test-key",
                prompt: "Summarize video",
                attachments: [video]
            )
            XCTFail("Expected badStatusWithDetail")
        } catch let error as OnlineCompletionError {
            XCTAssertEqual(error, .badStatusWithDetail(413, "Video exceeds 20MB limit"))
            XCTAssertTrue(error.localizedDescription.contains("413"))
            XCTAssertTrue(error.localizedDescription.contains("Video exceeds 20MB limit"))
        }

        // 3. Empty JSON `{}` falls back cleanly to .badStatus(500).
        VisionSSEStubProtocol.reset()
        VisionSSEStubProtocol.respond = { _ in (500, "application/json", "{}") }
        do {
            _ = try await client.analyzeAttachments(
                service: service,
                apiKey: "test-key",
                prompt: "Summarize video",
                attachments: [video]
            )
            XCTFail("Expected badStatus(500)")
        } catch let error as OnlineCompletionError {
            XCTAssertEqual(error, .badStatus(500))
        }
    }
}

private final class VisionSSEStubProtocol: URLProtocol {
    nonisolated(unsafe) static var respond: (String) -> (Int, String, String) = { _ in (500, "application/json", "") }
    nonisolated(unsafe) static var paths: [String] = []

    static func reset() {
        respond = { _ in (500, "application/json", "") }
        paths = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        Self.paths.append(path)
        let (status, contentType, body) = Self.respond(path)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Type": contentType]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
