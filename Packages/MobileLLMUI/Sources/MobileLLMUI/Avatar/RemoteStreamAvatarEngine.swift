// SPDX-License-Identifier: MIT

import AppUI
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Audio Resampling & PCM16 Encoding

/// Converts Float32 playback PCM buffers into 16 kHz mono signed 16-bit little-endian PCM
/// expected by real-time talking-head servers (such as Ditto).
public enum RemoteAvatarAudioEncoder: Sendable {
    public static let targetSampleRate: Double = 16_000

    /// Resamples mono Float32 samples to 16 kHz and quantizes to little-endian Int16 PCM bytes.
    public static func encodeMonoFloat32ToPCM16k(samples: [Float], sampleRate: Double) -> Data {
        guard !samples.isEmpty else { return Data() }
        let safeRate = (sampleRate.isFinite && sampleRate > 0) ? sampleRate : targetSampleRate

        if abs(safeRate - targetSampleRate) < 1.0 {
            var data = Data(capacity: samples.count * 2)
            for sample in samples {
                appendInt16(quantize(sample), to: &data)
            }
            return data
        }

        let ratio = safeRate / targetSampleRate
        let outputCount = max(1, Int(floor(Double(samples.count) / ratio)))
        var data = Data(capacity: outputCount * 2)
        let lastIndex = samples.count - 1

        for outIdx in 0..<outputCount {
            let srcPos = Double(outIdx) * ratio
            let idx0 = min(Int(srcPos), lastIndex)
            let idx1 = min(idx0 + 1, lastIndex)
            let frac = Float(srcPos - Double(idx0))
            let s0 = samples[idx0].isFinite ? samples[idx0] : 0
            let s1 = samples[idx1].isFinite ? samples[idx1] : 0
            let interpolated = s0 + (s1 - s0) * frac
            appendInt16(quantize(interpolated), to: &data)
        }
        return data
    }

    /// Extracts mono Float32 samples from an `AVAudioPCMBuffer` and encodes them as 16 kHz Int16 PCM.
    public static func encodeFloat32BufferToMonoPCM16k(_ buffer: AVAudioPCMBuffer) -> Data? {
        let frameLength = Int(buffer.frameLength)
        let channelCount = max(Int(buffer.format.channelCount), 1)
        guard frameLength > 0,
              buffer.format.commonFormat == .pcmFormatFloat32,
              let channels = buffer.floatChannelData
        else {
            return nil
        }

        var mono = [Float](repeating: 0, count: frameLength)
        let invChannels = 1.0 / Float(channelCount)

        if buffer.format.isInterleaved {
            let ptr = channels[0]
            for i in 0..<frameLength {
                var sum: Float = 0
                let base = i * channelCount
                for ch in 0..<channelCount {
                    let s = ptr[base + ch]
                    sum += s.isFinite ? s : 0
                }
                mono[i] = sum * invChannels
            }
        } else if channelCount == 1 {
            let ptr = channels[0]
            for i in 0..<frameLength {
                let s = ptr[i]
                mono[i] = s.isFinite ? s : 0
            }
        } else {
            for i in 0..<frameLength {
                var sum: Float = 0
                for ch in 0..<channelCount {
                    let s = channels[ch][i]
                    sum += s.isFinite ? s : 0
                }
                mono[i] = sum * invChannels
            }
        }

        return encodeMonoFloat32ToPCM16k(samples: mono, sampleRate: buffer.format.sampleRate)
    }

    @inline(__always)
    private static func quantize(_ sample: Float) -> Int16 {
        guard sample.isFinite else { return 0 }
        let clamped = min(max(sample, -1.0), 1.0)
        return Int16((clamped * 32_767.0).rounded())
    }

    @inline(__always)
    private static func appendInt16(_ value: Int16, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { bytes in
            data.append(bytes.bindMemory(to: UInt8.self))
        }
    }
}

// MARK: - Wire Protocol & Health Check

public enum RemoteAvatarHealthError: LocalizedError, Equatable, Sendable {
    case invalidURL
    case unauthorized(Int)
    case httpStatus(Int, String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "请输入有效的服务地址（例如 http://192.168.1.10:8765）。"
        case .unauthorized(let code):
            return "鉴权失败（HTTP \(code)），请检查 Bearer Token 是否正确。"
        case .httpStatus(let code, let body):
            if body.isEmpty {
                return "服务返回异常状态码 HTTP \(code)。"
            }
            return "HTTP \(code)：\(body)"
        }
    }
}

public struct RemoteAvatarClientMessage: Codable, Equatable, Sendable {
    public let type: String
    public let modelID: String?
    public let fps: Int?
    public let sampleRate: Int?
    public let portraitJPEGBase64: String?
    public let state: String?
    public let name: String?
    public let intensity: Float?
    public let duration: Double?

    enum CodingKeys: String, CodingKey {
        case type
        case modelID = "model_id"
        case fps
        case sampleRate = "sample_rate"
        case portraitJPEGBase64 = "portrait_jpeg_base64"
        case state
        case name
        case intensity
        case duration
    }

    public static func hello(
        modelID: String,
        fps: Int,
        sampleRate: Int = 16_000,
        portraitJPEGBase64: String?
    ) -> RemoteAvatarClientMessage {
        RemoteAvatarClientMessage(
            type: "hello",
            modelID: modelID,
            fps: fps,
            sampleRate: sampleRate,
            portraitJPEGBase64: portraitJPEGBase64,
            state: nil,
            name: nil,
            intensity: nil,
            duration: nil
        )
    }

    public static func state(_ voiceState: VoiceChatState) -> RemoteAvatarClientMessage {
        let label: String
        switch voiceState {
        case .listening:
            label = "listening"
        case .thinking:
            label = "thinking"
        case .speaking:
            label = "speaking"
        case .idle, .denied, .unavailable:
            label = "idle"
        }
        return RemoteAvatarClientMessage(
            type: "state",
            modelID: nil,
            fps: nil,
            sampleRate: nil,
            portraitJPEGBase64: nil,
            state: label,
            name: nil,
            intensity: nil,
            duration: nil
        )
    }

    public static func expression(_ request: AvatarExpressionRequest) -> RemoteAvatarClientMessage {
        RemoteAvatarClientMessage(
            type: "expression",
            modelID: nil,
            fps: nil,
            sampleRate: nil,
            portraitJPEGBase64: nil,
            state: nil,
            name: request.expression.rawValue,
            intensity: request.intensity,
            duration: request.duration
        )
    }

    public static func interrupt() -> RemoteAvatarClientMessage {
        RemoteAvatarClientMessage(
            type: "interrupt",
            modelID: nil,
            fps: nil,
            sampleRate: nil,
            portraitJPEGBase64: nil,
            state: nil,
            name: nil,
            intensity: nil,
            duration: nil
        )
    }
}

public struct RemoteAvatarServerMessage: Codable, Equatable, Sendable {
    public let type: String
    public let backend: String?
    public let message: String?
    public let mode: String?
    public let status: String?
}

public enum RemoteAvatarProtocol: Sendable {
    public static func authorizationHeader(apiKey: String) -> String? {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return "Bearer \(trimmed)"
    }

    /// Normalizes a user-configured HTTP/WS base URL into the WebSocket stream endpoint (`/ws/avatar`).
    public static func websocketURL(from rawBaseURL: String) -> URL? {
        let trimmed = rawBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed) else {
            return nil
        }
        guard let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty
        else {
            return nil
        }

        switch scheme {
        case "http":
            components.scheme = "ws"
        case "https":
            components.scheme = "wss"
        case "ws", "wss":
            components.scheme = scheme
        default:
            return nil
        }

        if components.path.isEmpty || components.path == "/" {
            components.path = "/ws/avatar"
        }
        return components.url
    }

    /// Derives the HTTP `/health` endpoint from a user-configured base URL or WebSocket endpoint.
    public static func healthURL(from rawBaseURL: String) -> URL? {
        let trimmed = rawBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed) else {
            return nil
        }
        guard let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty
        else {
            return nil
        }

        switch scheme {
        case "ws":
            components.scheme = "http"
        case "wss":
            components.scheme = "https"
        case "http", "https":
            components.scheme = scheme
        default:
            return nil
        }

        var path = components.path
        if path.hasSuffix("/ws/avatar") {
            path = String(path.dropLast("/ws/avatar".count))
        }
        while path.hasSuffix("/") {
            path.removeLast()
        }
        components.path = path.isEmpty ? "/health" : "\(path)/health"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    /// Checks `/health` with optional Bearer authentication.
    public static func checkHealth(
        baseURL: String,
        apiKey: String,
        session: URLSession = .shared
    ) async -> Result<String, Error> {
        guard let url = healthURL(from: baseURL) else {
            return .failure(RemoteAvatarHealthError.invalidURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 8
        if let auth = authorizationHeader(apiKey: apiKey) {
            request.setValue(auth, forHTTPHeaderField: "Authorization")
        }

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .success("已连接")
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                return .failure(RemoteAvatarHealthError.unauthorized(http.statusCode))
            }
            guard (200..<300).contains(http.statusCode) else {
                let body = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return .failure(RemoteAvatarHealthError.httpStatus(http.statusCode, String(body.prefix(120))))
            }
            if let decoded = try? JSONDecoder().decode(RemoteAvatarServerMessage.self, from: data) {
                let detail = decoded.mode ?? decoded.backend ?? decoded.status ?? "ok"
                return .success("已连接 · \(detail)")
            }
            return .success("已连接 (HTTP \(http.statusCode))")
        } catch {
            return .failure(error)
        }
    }
}

// MARK: - Thread-safe WebSocket Transport Box

private final class RemoteSocketTransportBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionWebSocketTask?
    private var isReady: Bool = false
    private var inFlightAudioFrames: Int = 0
    private let maxInFlightAudioFrames = 8

    var isConnectedAndReady: Bool {
        lock.lock()
        let active = (task != nil && isReady)
        lock.unlock()
        return active
    }

    func attach(_ newTask: URLSessionWebSocketTask) {
        lock.lock()
        let previous = task
        task = newTask
        isReady = false
        inFlightAudioFrames = 0
        lock.unlock()
        previous?.cancel(with: .goingAway, reason: nil)
    }

    func markReady(for target: URLSessionWebSocketTask) {
        lock.lock()
        if task === target {
            isReady = true
        }
        lock.unlock()
    }

    func detachIfMatches(_ target: URLSessionWebSocketTask) {
        lock.lock()
        if task === target {
            task = nil
            isReady = false
            inFlightAudioFrames = 0
        }
        lock.unlock()
    }

    func detachAll() {
        lock.lock()
        let previous = task
        task = nil
        isReady = false
        inFlightAudioFrames = 0
        lock.unlock()
        previous?.cancel(with: .normalClosure, reason: nil)
    }

    func sendText(_ jsonString: String) {
        lock.lock()
        let active = task
        lock.unlock()
        guard let active else { return }
        active.send(.string(jsonString)) { _ in }
    }

    func sendAudioData(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        guard let active = task, isReady, inFlightAudioFrames < maxInFlightAudioFrames else {
            lock.unlock()
            return
        }
        inFlightAudioFrames += 1
        lock.unlock()

        active.send(.data(data)) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            if self.inFlightAudioFrames > 0 {
                self.inFlightAudioFrames -= 1
            }
            self.lock.unlock()
        }
    }
}

// MARK: - Client & AvatarEngine

@MainActor
@Observable
public final class RemoteStreamAvatarClient {
    public enum ConnectionState: Equatable {
        case idle
        case connecting
        case connected(backend: String?)
        case error(String)

        public var statusLabel: String {
            switch self {
            case .idle:
                return "未连接"
            case .connecting:
                return "正在连接远端数字人…"
            case .connected(let backend):
                if let backend, !backend.isEmpty {
                    return "已连接 · \(backend)"
                }
                return "已连接远端数字人"
            case .error(let reason):
                return reason
            }
        }
    }

    public private(set) var connectionState: ConnectionState = .idle
    public private(set) var currentFrame: CGImage?
    public private(set) var fallbackPortrait: CGImage?

    @ObservationIgnored private let transport = RemoteSocketTransportBox()
    @ObservationIgnored private let urlSession: URLSession
    @ObservationIgnored private var activeTask: URLSessionWebSocketTask?
    @ObservationIgnored private var receiveTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var connectionGeneration: UInt64 = 0
    @ObservationIgnored private var reconnectAttempt: Int = 0

    @ObservationIgnored private var configuredEndpointKey: String?
    @ObservationIgnored private var lastSentVoiceState: VoiceChatState?
    @ObservationIgnored private var lastSentExpressionIssuedAt: TimeInterval?
    @ObservationIgnored private var cachedPortraitURL: URL?
    @ObservationIgnored private var cachedPortraitBase64: String?
    @ObservationIgnored private var portraitLoadTask: Task<Void, Never>?
    @ObservationIgnored private var portraitLoadGeneration: UInt64 = 0
    @ObservationIgnored private var pendingSyncContext: PendingSyncContext?

    private struct PendingSyncContext {
        let baseURL: String
        let modelID: String
        let apiKey: String
        let portraitURL: URL?
        let voiceState: VoiceChatState
        let preferredFPS: Int
        let isPaused: Bool
        let expression: AvatarExpressionRequest?
    }

    public init(urlSession: URLSession = .shared) {
        self.urlSession = urlSession
    }

    /// Whether the remote stream WebSocket is currently connected and ready for audio frames.
    public nonisolated var isStreamingConnected: Bool {
        transport.isConnectedAndReady
    }

    /// Sends 16 kHz mono Int16 PCM audio from `EnginePlaybackController` without hopping onto MainActor.
    public nonisolated func enqueuePCM16k(_ data: Data) {
        transport.sendAudioData(data)
    }

    /// Notifies the remote server to clear queued audio & snap mouth closed immediately on barge-in.
    public nonisolated func notifyPlaybackStopped() {
        if let json = Self.encodeJSONString(.interrupt()) {
            transport.sendText(json)
        }
    }

    public func syncContext(
        baseURL: String,
        modelID: String,
        apiKey: String,
        portraitURL: URL?,
        voiceState: VoiceChatState,
        preferredFPS: Int,
        isPaused: Bool,
        expression: AvatarExpressionRequest?
    ) {
        let ctx = PendingSyncContext(
            baseURL: baseURL,
            modelID: modelID,
            apiKey: apiKey,
            portraitURL: portraitURL,
            voiceState: voiceState,
            preferredFPS: preferredFPS,
            isPaused: isPaused,
            expression: expression
        )

        if cachedPortraitURL != portraitURL {
            portraitLoadTask?.cancel()
            portraitLoadTask = nil
            cachedPortraitURL = portraitURL
            currentFrame = nil
            portraitLoadGeneration &+= 1

            if let portraitURL {
                if RemoteAvatarProtocol.websocketURL(from: baseURL) == nil {
                    disconnect(clearFrame: true, state: .idle)
                } else if isPaused {
                    disconnect(clearFrame: false, state: .idle)
                }
                pendingSyncContext = ctx
                let loadGen = portraitLoadGeneration
                portraitLoadTask = Task { @MainActor [weak self] in
                    let loaded = await Self.loadAndEncodePortrait(at: portraitURL)
                    guard !Task.isCancelled,
                          let self,
                          self.portraitLoadGeneration == loadGen
                    else { return }

                    self.fallbackPortrait = loaded.image
                    self.cachedPortraitBase64 = loaded.base64
                    self.portraitLoadTask = nil

                    if let pending = self.pendingSyncContext {
                        self.pendingSyncContext = nil
                        self.applySyncContext(pending)
                    }
                }
                return
            } else {
                fallbackPortrait = nil
                cachedPortraitBase64 = nil
                pendingSyncContext = nil
            }
        } else if portraitLoadTask != nil {
            pendingSyncContext = ctx
            if RemoteAvatarProtocol.websocketURL(from: baseURL) == nil {
                disconnect(clearFrame: true, state: .idle)
            } else if isPaused {
                disconnect(clearFrame: false, state: .idle)
            }
            return
        }

        pendingSyncContext = nil
        applySyncContext(ctx)
    }

    private func applySyncContext(_ ctx: PendingSyncContext) {
        guard let wsURL = RemoteAvatarProtocol.websocketURL(from: ctx.baseURL) else {
            disconnect(clearFrame: true, state: .idle)
            return
        }

        if ctx.isPaused {
            disconnect(clearFrame: false, state: .idle)
            return
        }

        let trimmedModel = ctx.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModel = trimmedModel.isEmpty ? "ditto-default" : trimmedModel
        let portraitMarker = ctx.portraitURL?.path ?? ""
        let endpointKey = "\(wsURL.absoluteString)|\(resolvedModel)|\(ctx.apiKey)|\(portraitMarker)"

        if configuredEndpointKey != endpointKey || activeTask == nil {
            if configuredEndpointKey != endpointKey {
                currentFrame = nil
            }
            configuredEndpointKey = endpointKey
            reconnectAttempt = 0
            connect(
                wsURL: wsURL,
                modelID: resolvedModel,
                apiKey: ctx.apiKey,
                fps: max(15, min(ctx.preferredFPS, 30)),
                voiceState: ctx.voiceState
            )
            return
        }

        if lastSentVoiceState != ctx.voiceState {
            lastSentVoiceState = ctx.voiceState
            sendMessage(.state(ctx.voiceState))
        }

        pollExpression(ctx.expression)
    }

    public func pollExpression(_ expression: AvatarExpressionRequest?) {
        guard activeTask != nil, let expression else { return }
        if lastSentExpressionIssuedAt != expression.issuedAt {
            lastSentExpressionIssuedAt = expression.issuedAt
            sendMessage(.expression(expression))
        }
    }

    public func disconnect(clearFrame: Bool, state: ConnectionState = .idle) {
        connectionGeneration &+= 1
        pendingSyncContext = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        activeTask = nil
        configuredEndpointKey = nil
        lastSentVoiceState = nil
        lastSentExpressionIssuedAt = nil
        transport.detachAll()
        if clearFrame {
            currentFrame = nil
        }
        connectionState = state
    }

    private func connect(
        wsURL: URL,
        modelID: String,
        apiKey: String,
        fps: Int,
        voiceState: VoiceChatState
    ) {
        connectionGeneration &+= 1
        let generation = connectionGeneration
        reconnectTask?.cancel()
        reconnectTask = nil
        receiveTask?.cancel()
        receiveTask = nil

        var request = URLRequest(url: wsURL)
        request.timeoutInterval = 10
        if let auth = RemoteAvatarProtocol.authorizationHeader(apiKey: apiKey) {
            request.setValue(auth, forHTTPHeaderField: "Authorization")
        }

        let wsTask = urlSession.webSocketTask(with: request)
        activeTask = wsTask
        transport.attach(wsTask)
        connectionState = .connecting
        wsTask.resume()

        let hello = RemoteAvatarClientMessage.hello(
            modelID: modelID,
            fps: fps,
            sampleRate: Int(RemoteAvatarAudioEncoder.targetSampleRate),
            portraitJPEGBase64: cachedPortraitBase64
        )
        sendMessage(hello)
        lastSentVoiceState = voiceState
        sendMessage(.state(voiceState))

        receiveTask = Task { [weak self] in
            await self?.runReceiveLoop(
                task: wsTask,
                generation: generation,
                wsURL: wsURL,
                modelID: modelID,
                apiKey: apiKey,
                fps: fps
            )
        }
    }

    private func runReceiveLoop(
        task: URLSessionWebSocketTask,
        generation: UInt64,
        wsURL: URL,
        modelID: String,
        apiKey: String,
        fps: Int
    ) async {
        while !Task.isCancelled && connectionGeneration == generation {
            do {
                let message = try await task.receive()
                guard connectionGeneration == generation else { return }
                reconnectAttempt = 0
                switch message {
                case .data(let frameBytes):
                    if let decoded = await Self.decodeCGImage(from: frameBytes) {
                        guard connectionGeneration == generation else { return }
                        currentFrame = decoded
                    }
                case .string(let text):
                    handleServerText(text, task: task)
                @unknown default:
                    break
                }
            } catch {
                guard connectionGeneration == generation else { return }
                transport.detachIfMatches(task)
                activeTask = nil

                let closeCode = task.closeCode
                if closeCode == URLSessionWebSocketTask.CloseCode(rawValue: 4401)
                    || closeCode == URLSessionWebSocketTask.CloseCode(rawValue: 4403)
                {
                    connectionState = .error("远端数字人鉴权失败，请检查 Bearer Token。")
                    return
                }

                connectionState = .error("连接已断开：\(error.localizedDescription)")
                scheduleReconnectIfEligible(
                    generation: generation,
                    wsURL: wsURL,
                    modelID: modelID,
                    apiKey: apiKey,
                    fps: fps
                )
                return
            }
        }
    }

    private func handleServerText(_ text: String, task: URLSessionWebSocketTask) {
        guard let data = text.data(using: .utf8),
              let msg = try? JSONDecoder().decode(RemoteAvatarServerMessage.self, from: data)
        else { return }

        switch msg.type {
        case "ready":
            transport.markReady(for: task)
            connectionState = .connected(backend: msg.backend)
        case "error":
            connectionState = .error(msg.message ?? "远端数字人服务返回错误。")
        default:
            break
        }
    }

    private func scheduleReconnectIfEligible(
        generation: UInt64,
        wsURL: URL,
        modelID: String,
        apiKey: String,
        fps: Int
    ) {
        guard reconnectAttempt < 3 else { return }
        reconnectAttempt += 1
        let delaySeconds = UInt64(1 << (reconnectAttempt - 1))

        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard !Task.isCancelled, let self, self.connectionGeneration == generation else { return }
            self.connect(
                wsURL: wsURL,
                modelID: modelID,
                apiKey: apiKey,
                fps: fps,
                voiceState: self.lastSentVoiceState ?? .idle
            )
        }
    }

    private func sendMessage(_ message: RemoteAvatarClientMessage) {
        guard let jsonString = Self.encodeJSONString(message) else { return }
        transport.sendText(jsonString)
    }

    private nonisolated static func encodeJSONString(_ message: RemoteAvatarClientMessage) -> String? {
        guard let data = try? JSONEncoder().encode(message) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private nonisolated static func loadAndEncodePortrait(at url: URL) async -> (image: CGImage?, base64: String?) {
        await Task.detached(priority: .userInitiated) {
            guard let rawData = try? Data(contentsOf: url),
                  let cgImage = decodeCGImageSync(from: rawData)
            else {
                return (nil, nil)
            }
            if let jpegData = encodeScaledJPEG(cgImage: cgImage, maxDimension: 1024) {
                return (cgImage, jpegData.base64EncodedString())
            }
            return (cgImage, rawData.base64EncodedString())
        }.value
    }

    private nonisolated static func decodeCGImage(from data: Data) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            decodeCGImageSync(from: data)
        }.value
    }

    private nonisolated static func decodeCGImageSync(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private nonisolated static func encodeScaledJPEG(cgImage: CGImage, maxDimension: Int) -> Data? {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        let longest = max(width, height)
        let targetImage: CGImage
        if longest > maxDimension {
            let scale = Double(maxDimension) / Double(longest)
            let newW = max(1, Int((Double(width) * scale).rounded()))
            let newH = max(1, Int((Double(height) * scale).rounded()))
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(
                data: nil,
                width: newW,
                height: newH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return nil
            }
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: newW, height: newH))
            guard let resized = ctx.makeImage() else { return nil }
            targetImage = resized
        } else {
            targetImage = cgImage
        }

        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.88]
        CGImageDestinationAddImage(dest, targetImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutableData as Data
    }
}

/// Pluggable remote streaming digital human engine using zero-dependency WebSocket + JPEG frame stream.
@MainActor
public final class RemoteStreamAvatarEngine: AvatarEngine {
    public let kind: AvatarEngineKind = .remoteStream
    public let displayName: String = AvatarEngineKind.remoteStream.displayName
    public let supportsExpressions: Bool = true
    public let supportsCustomUSDZ: Bool = false

    private let baseURLProvider: @MainActor () -> String
    private let apiKeyProvider: @MainActor () -> String
    private let client: RemoteStreamAvatarClient

    public init(
        baseURLProvider: @escaping @MainActor () -> String,
        apiKeyProvider: @escaping @MainActor () -> String = { "" },
        client: RemoteStreamAvatarClient? = nil
    ) {
        self.baseURLProvider = baseURLProvider
        self.apiKeyProvider = apiKeyProvider
        self.client = client ?? RemoteStreamAvatarClient()
    }

    public var isReady: Bool {
        RemoteAvatarProtocol.websocketURL(from: baseURLProvider()) != nil
    }

    public var unavailableReason: String? {
        isReady ? nil : "请在「数字人管理」中填写远端 Ditto 服务地址与鉴权 Token。"
    }

    /// Thread-safe check whether the remote WebSocket transport is currently active.
    public nonisolated var isStreamingConnected: Bool {
        client.isStreamingConnected
    }

    /// Thread-safe audio forwarding entry for `VoiceChatSession`.
    public nonisolated func enqueuePCM16k(_ data: Data) {
        client.enqueuePCM16k(data)
    }

    /// Thread-safe playback interruption forwarding entry for `VoiceChatSession`.
    public nonisolated func notifyPlaybackStopped() {
        client.notifyPlaybackStopped()
    }

    public func makeStageView(context: AvatarStageRenderContext) -> AnyView {
        AnyView(
            RemoteAvatarStageView(
                client: client,
                context: context,
                fallbackAPIKeyProvider: apiKeyProvider
            )
        )
    }
}

// MARK: - Stage View

private struct RemoteAvatarStageView: View {
    let client: RemoteStreamAvatarClient
    let context: AvatarStageRenderContext
    let fallbackAPIKeyProvider: @MainActor () -> String

    private var activeImage: CGImage? {
        client.currentFrame ?? client.fallbackPortrait
    }

    private var resolvedAPIKey: String {
        let fromContext = context.remoteAPIKeyProvider()
        return fromContext.isEmpty ? fallbackAPIKeyProvider() : fromContext
    }

    var body: some View {
        ZStack {
            if let cgImage = activeImage {
                Color.clear
                    .overlay(alignment: .top) {
                        Image(decorative: cgImage, scale: 1.0)
                            .resizable()
                            .scaledToFill()
                    }
                    .clipped()
            } else {
                VStack(spacing: Theme.Space.sm) {
                    Image(systemName: AvatarEngineKind.remoteStream.systemImage)
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(Theme.accent)
                    if RemoteAvatarProtocol.websocketURL(from: context.remoteBaseURL) == nil {
                        Text("远端 Ditto 未配置")
                            .font(.headline)
                            .foregroundStyle(Theme.textPrimary)
                        Text("请在数字人管理中填写 Ditto 服务地址、Token，并可导入一张人像底图。")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                            .multilineTextAlignment(.center)
                    } else {
                        switch client.connectionState {
                        case .connecting:
                            ProgressView()
                                .controlSize(.regular)
                            Text(client.connectionState.statusLabel)
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                                .multilineTextAlignment(.center)
                        case .error(let reason):
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.title3)
                                .foregroundStyle(Theme.fitAmber)
                            Text(reason)
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                                .multilineTextAlignment(.center)
                        case .idle, .connected:
                            Text("远端 Ditto 已就绪")
                                .font(.headline)
                                .foregroundStyle(Theme.textPrimary)
                            Text("点击开始语音通话，或在数字人管理中导入 AI 人像底图。")
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                                .multilineTextAlignment(.center)
                        }
                    }
                }
                .padding(Theme.Space.lg)
                .padding(.top, context.topSafeAreaInset)
            }

            if case .error(let reason) = client.connectionState, activeImage != nil {
                VStack {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(Theme.fitAmber)
                        Text(reason)
                            .font(.caption2)
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.top, context.topSafeAreaInset + Theme.Space.sm)
                    Spacer()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture {
            context.onTap()
        }
        .onAppear {
            syncClient()
        }
        .onChange(of: context.remoteBaseURL) { _, _ in syncClient() }
        .onChange(of: context.remoteModelID) { _, _ in syncClient() }
        .onChange(of: context.remoteCredentialRevision) { _, _ in syncClient() }
        .onChange(of: context.portraitURL) { _, _ in syncClient() }
        .onChange(of: context.voiceState) { _, _ in syncClient() }
        .onChange(of: context.isPaused) { _, _ in syncClient() }
        .onChange(of: context.preferredFPS) { _, _ in syncClient() }
        .task(id: context.isPaused) {
            guard !context.isPaused else { return }
            while !Task.isCancelled {
                client.pollExpression(context.expressionProvider())
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        .onDisappear {
            client.disconnect(clearFrame: false, state: .idle)
        }
    }

    private func syncClient() {
        client.syncContext(
            baseURL: context.remoteBaseURL,
            modelID: context.remoteModelID,
            apiKey: resolvedAPIKey,
            portraitURL: context.portraitURL,
            voiceState: context.voiceState,
            preferredFPS: context.preferredFPS,
            isPaused: context.isPaused,
            expression: context.expressionProvider()
        )
    }
}
