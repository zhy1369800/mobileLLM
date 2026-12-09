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

    @inline(__always)
    private static func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { bytes in
            data.append(bytes.bindMemory(to: UInt8.self))
        }
    }

    @inline(__always)
    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { bytes in
            data.append(bytes.bindMemory(to: UInt8.self))
        }
    }

    @inline(__always)
    private static func readUInt16LE(_ data: Data, offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    @inline(__always)
    private static func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    /// Downsamples oversized WAV payloads (e.g. 24kHz-48kHz stereo/mono local TTS WAV) to
    /// 16 kHz mono 16-bit PCM WAV before uploading over mobile tunnels to Ditto.
    /// Passes through non-WAV formats (such as MP3) and already-compact 16 kHz mono WAV untouched.
    public static func compactWAVForUploadIfNeeded(_ data: Data, format: String) -> Data {
        guard format.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "wav",
              data.count >= 44 else {
            return data
        }
        let base = data.startIndex
        guard String(data: data[base..<(base + 4)], encoding: .ascii) == "RIFF",
              String(data: data[(base + 8)..<(base + 12)], encoding: .ascii) == "WAVE" else {
            return data
        }

        var audioFormat: UInt16 = 0
        var channels: Int = 0
        var sampleRate: Int = 0
        var bitsPerSample: Int = 0
        var hasFmt = false
        var pcmRange: Range<Data.Index>?

        var offset = base + 12
        let end = data.endIndex
        while offset + 8 <= end {
            let chunkID = String(data: data[offset..<(offset + 4)], encoding: .ascii)
            let chunkSize = Int(readUInt32LE(data, offset: offset + 4))
            let chunkDataStart = offset + 8
            guard chunkSize >= 0, chunkDataStart <= end, chunkSize <= end - chunkDataStart else {
                break
            }
            let chunkDataEnd = chunkDataStart + chunkSize

            if chunkID == "fmt ", chunkSize >= 16 {
                audioFormat = readUInt16LE(data, offset: chunkDataStart)
                channels = Int(readUInt16LE(data, offset: chunkDataStart + 2))
                sampleRate = Int(readUInt32LE(data, offset: chunkDataStart + 4))
                bitsPerSample = Int(readUInt16LE(data, offset: chunkDataStart + 14))
                hasFmt = true
            } else if chunkID == "data" {
                pcmRange = chunkDataStart..<chunkDataEnd
            }

            if hasFmt, pcmRange != nil {
                break
            }
            offset = chunkDataEnd + (chunkSize & 1)
        }

        guard hasFmt,
              let pcmRange,
              !pcmRange.isEmpty,
              channels > 0,
              sampleRate > 0 else {
            return data
        }

        if audioFormat == 1, bitsPerSample == 16, channels == 1, sampleRate <= Int(targetSampleRate) {
            return data
        }

        let monoSamples: [Float]
        let invChannels = 1.0 / Float(channels)
        if audioFormat == 1, bitsPerSample == 16 {
            let bytesPerFrame = channels * 2
            let frameCount = pcmRange.count / bytesPerFrame
            guard frameCount > 0 else { return data }
            var samples = [Float]()
            samples.reserveCapacity(frameCount)
            for frame in 0..<frameCount {
                let frameStart = pcmRange.lowerBound + frame * bytesPerFrame
                var sum: Float = 0
                for ch in 0..<channels {
                    let raw = Int16(bitPattern: readUInt16LE(data, offset: frameStart + ch * 2))
                    sum += Float(raw) / 32_768.0
                }
                samples.append(sum * invChannels)
            }
            monoSamples = samples
        } else if audioFormat == 3, bitsPerSample == 32 {
            let bytesPerFrame = channels * 4
            let frameCount = pcmRange.count / bytesPerFrame
            guard frameCount > 0 else { return data }
            var samples = [Float]()
            samples.reserveCapacity(frameCount)
            for frame in 0..<frameCount {
                let frameStart = pcmRange.lowerBound + frame * bytesPerFrame
                var sum: Float = 0
                for ch in 0..<channels {
                    let bits = readUInt32LE(data, offset: frameStart + ch * 4)
                    let val = Float(bitPattern: bits)
                    sum += val.isFinite ? val : 0
                }
                samples.append(sum * invChannels)
            }
            monoSamples = samples
        } else {
            return data
        }

        let pcm16k = encodeMonoFloat32ToPCM16k(samples: monoSamples, sampleRate: Double(sampleRate))
        guard !pcm16k.isEmpty, pcm16k.count <= Int(UInt32.max) - 36 else {
            return data
        }

        var wav = Data(capacity: 44 + pcm16k.count)
        wav.append(contentsOf: "RIFF".utf8)
        appendUInt32LE(UInt32(36 + pcm16k.count), to: &wav)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        appendUInt32LE(16, to: &wav)
        appendUInt16LE(1, to: &wav)
        appendUInt16LE(1, to: &wav)
        appendUInt32LE(UInt32(targetSampleRate), to: &wav)
        appendUInt32LE(UInt32(targetSampleRate) * 2, to: &wav)
        appendUInt16LE(2, to: &wav)
        appendUInt16LE(16, to: &wav)
        wav.append(contentsOf: "data".utf8)
        appendUInt32LE(UInt32(pcm16k.count), to: &wav)
        wav.append(pcm16k)
        return wav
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

public struct RemoteAvatarClipFrameHeader: Codable, Equatable, Sendable {
    public let clipID: String
    public let idx: Int
    public let fps: Double

    enum CodingKeys: String, CodingKey {
        case clipID = "clip_id"
        case idx
        case fps
    }
}

public struct RemoteAvatarServerMessage: Codable, Equatable, Sendable {
    public let type: String
    public let backend: String?
    public let message: String?
    public let mode: String?
    public let status: String?
    public let clipID: String?
    public let totalFrames: Int?
    public let fps: Double?
    public let cancelled: Bool?

    enum CodingKeys: String, CodingKey {
        case type
        case backend
        case message
        case mode
        case status
        case clipID = "clip_id"
        case totalFrames = "total_frames"
        case fps
        case cancelled
    }
}

public enum RemoteAvatarProtocol: Sendable {
    public static let clipAudioMagic = Data("MLCA".utf8)
    public static let clipFrameMagic = Data("MLCF".utf8)

    private struct ClipAudioPacketHeader: Codable {
        let clipID: String
        let format: String

        enum CodingKeys: String, CodingKey {
            case clipID = "clip_id"
            case format
        }
    }

    /// Deterministic lightweight identifier so prefetched and played TTS data share one clip ID.
    public static func clipIdentifier(for audioData: Data) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        let prime: UInt64 = 1_099_511_628_211
        for byte in audioData {
            hash ^= UInt64(byte)
            hash &*= prime
        }
        return "clip_\(audioData.count)_\(String(hash, radix: 16))"
    }

    /// Sniffs encoded TTS audio format from container magic headers.
    public static func audioFormatExtension(for data: Data) -> String {
        let header = [UInt8](data.prefix(12))
        if header.count >= 12,
           header.starts(with: [0x52, 0x49, 0x46, 0x46]), // "RIFF"
           header[8..<12].elementsEqual([0x57, 0x41, 0x56, 0x45]) // "WAVE"
        {
            return "wav"
        }
        if header.starts(with: [0x66, 0x4C, 0x61, 0x43]) { // "fLaC"
            return "flac"
        }
        if header.starts(with: [0x4F, 0x67, 0x67, 0x53]) { // "OggS"
            return "ogg"
        }
        if header.count >= 8, header[4..<8].elementsEqual([0x66, 0x74, 0x79, 0x70]) { // "ftyp"
            return "m4a"
        }
        return "mp3"
    }

    /// Packs a whole sentence TTS audio payload with `MLCA` magic + 2-byte header len + JSON + audio bytes.
    public static func encodeClipAudioPacket(clipID: String, format: String, audioData: Data) -> Data {
        let header = ClipAudioPacketHeader(clipID: clipID, format: format)
        let headerData = (try? JSONEncoder().encode(header)) ?? Data("{}".utf8)
        let clampedLen = UInt16(min(headerData.count, Int(UInt16.max)))
        var packet = Data(capacity: 6 + Int(clampedLen) + audioData.count)
        packet.append(clipAudioMagic)
        var bigLen = clampedLen.bigEndian
        withUnsafeBytes(of: &bigLen) { packet.append(contentsOf: $0) }
        packet.append(headerData.prefix(Int(clampedLen)))
        packet.append(audioData)
        return packet
    }

    /// Parses an `MLCF` clip frame packet; returns nil for legacy raw JPEG frames.
    public static func decodeClipFramePacket(_ data: Data) -> (header: RemoteAvatarClipFrameHeader, jpegData: Data)? {
        guard data.count >= 6, data.prefix(4) == clipFrameMagic else {
            return nil
        }
        let lenHi = UInt16(data[data.startIndex + 4])
        let lenLo = UInt16(data[data.startIndex + 5])
        let headerLen = Int((lenHi << 8) | lenLo)
        let headerStart = data.startIndex + 6
        let payloadStart = headerStart + headerLen
        guard headerLen > 0, payloadStart <= data.endIndex else {
            return nil
        }
        let headerSlice = data[headerStart..<payloadStart]
        guard let header = try? JSONDecoder().decode(RemoteAvatarClipFrameHeader.self, from: headerSlice) else {
            return nil
        }
        return (header, Data(data[payloadStart..<data.endIndex]))
    }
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

// MARK: - Thread-safe Clip Frame Store & Transport

/// Buffers server-rendered `(clip_id, idx, CGImage)` frames keyed by clip and resolves
/// audio-clock timestamps onto exact frames for 0 ms lip-sync playback.
public final class RemoteClipFrameStore: @unchecked Sendable {
    private struct ClipBucket {
        var frames: [Int: CGImage] = [:]
        var fps: Double = 12.5
        var isComplete: Bool = false
        var isCancelled: Bool = false
        var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    }

    private let lock = NSLock()
    private var buckets: [String: ClipBucket] = [:]
    private var clipOrder: [String] = []
    private let maxRetainedClips = 4

    public init() {}

    /// Registers a clip ID on first submission; returns false if already queued/buffered.
    @discardableResult
    public func registerIfNeeded(clipID: String) -> Bool {
        var evictedWaiters: [CheckedContinuation<Bool, Never>] = []
        lock.lock()
        if buckets[clipID] != nil {
            lock.unlock()
            return false
        }
        buckets[clipID] = ClipBucket()
        clipOrder.append(clipID)
        while clipOrder.count > maxRetainedClips {
            let staleID = clipOrder.removeFirst()
            if let removed = buckets.removeValue(forKey: staleID) {
                evictedWaiters.append(contentsOf: removed.waiters.values)
            }
        }
        lock.unlock()

        for waiter in evictedWaiters {
            waiter.resume(returning: false)
        }
        return true
    }

    private static func isBucketReadyToPlay(_ bucket: ClipBucket) -> Bool {
        if bucket.isCancelled { return false }
        if bucket.isComplete { return !bucket.frames.isEmpty }
        let effectiveFPS = bucket.fps > 0 ? bucket.fps : 12.5
        let prebufferCount = max(5, Int(ceil(effectiveFPS * 0.8)))
        return bucket.frames[0] != nil && bucket.frames.count >= prebufferCount
    }

    public func storeFrame(clipID: String, index: Int, fps: Double, image: CGImage) {
        var waitersToResume: [CheckedContinuation<Bool, Never>] = []
        lock.lock()
        if buckets[clipID] == nil {
            buckets[clipID] = ClipBucket()
            clipOrder.append(clipID)
        }
        if fps > 0 {
            buckets[clipID]?.fps = fps
        }
        buckets[clipID]?.frames[index] = image
        if let bucket = buckets[clipID],
           Self.isBucketReadyToPlay(bucket),
           !bucket.waiters.isEmpty
        {
            waitersToResume = Array(bucket.waiters.values)
            buckets[clipID]?.waiters.removeAll(keepingCapacity: false)
        }
        lock.unlock()

        for waiter in waitersToResume {
            waiter.resume(returning: true)
        }
    }

    public func markComplete(clipID: String, totalFrames: Int?, fps: Double?, cancelled: Bool) {
        var waitersToResume: [CheckedContinuation<Bool, Never>] = []
        var ready = false
        lock.lock()
        if buckets[clipID] == nil {
            buckets[clipID] = ClipBucket()
            clipOrder.append(clipID)
        }
        if let fps, fps > 0 {
            buckets[clipID]?.fps = fps
        }
        buckets[clipID]?.isComplete = true
        buckets[clipID]?.isCancelled = cancelled
        if let bucket = buckets[clipID] {
            let hasFrames = !bucket.frames.isEmpty && (totalFrames ?? bucket.frames.count) > 0
            ready = !cancelled && hasFrames
            waitersToResume = Array(bucket.waiters.values)
            buckets[clipID]?.waiters.removeAll(keepingCapacity: false)
        }
        lock.unlock()

        for waiter in waitersToResume {
            waiter.resume(returning: ready)
        }
    }

    public func waitUntilReady(clipID: String, timeoutSeconds: Double = 10.0) async -> Bool {
        lock.lock()
        if let bucket = buckets[clipID] {
            if bucket.isCancelled {
                lock.unlock()
                return false
            }
            if Self.isBucketReadyToPlay(bucket) {
                lock.unlock()
                return true
            }
            if bucket.isComplete {
                lock.unlock()
                return false
            }
        }
        lock.unlock()

        let waiterID = UUID()
        let clampedTimeout = max(0.2, timeoutSeconds)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(returning: false)
                    return
                }
                if let bucket = buckets[clipID] {
                    if bucket.isCancelled {
                        lock.unlock()
                        continuation.resume(returning: false)
                        return
                    }
                    if Self.isBucketReadyToPlay(bucket) {
                        lock.unlock()
                        continuation.resume(returning: true)
                        return
                    }
                    if bucket.isComplete {
                        lock.unlock()
                        continuation.resume(returning: false)
                        return
                    }
                    buckets[clipID]?.waiters[waiterID] = continuation
                    lock.unlock()
                } else {
                    lock.unlock()
                    continuation.resume(returning: false)
                    return
                }

                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + clampedTimeout) { [weak self] in
                    self?.resolveWaiter(clipID: clipID, waiterID: waiterID, result: false)
                }
            }
        } onCancel: { [weak self] in
            self?.resolveWaiter(clipID: clipID, waiterID: waiterID, result: false)
        }
    }

    private func resolveWaiter(clipID: String, waiterID: UUID, result: Bool) {
        lock.lock()
        let waiter = buckets[clipID]?.waiters.removeValue(forKey: waiterID)
        lock.unlock()
        waiter?.resume(returning: result)
    }

    public func frameSelection(
        for clipID: String,
        elapsedSeconds: Double,
        leadSeconds: Double = 0.0
    ) -> (index: Int, image: CGImage)? {
        lock.lock()
        defer { lock.unlock() }
        guard let bucket = buckets[clipID], !bucket.frames.isEmpty else {
            return nil
        }
        let effectiveFPS = bucket.fps > 0 ? bucket.fps : 12.5
        let clampedElapsed = max(0.0, elapsedSeconds + leadSeconds)
        let targetIndex = max(0, Int(floor(clampedElapsed * effectiveFPS)))
        if let exact = bucket.frames[targetIndex] {
            return (targetIndex, exact)
        }
        if let fallbackIdx = bucket.frames.keys.filter({ $0 <= targetIndex }).max(),
           let img = bucket.frames[fallbackIdx]
        {
            return (fallbackIdx, img)
        }
        if let firstIdx = bucket.frames.keys.min(),
           let img = bucket.frames[firstIdx]
        {
            return (firstIdx, img)
        }
        return nil
    }

    public func frame(for clipID: String, elapsedSeconds: Double) -> CGImage? {
        frameSelection(for: clipID, elapsedSeconds: elapsedSeconds)?.image
    }

    public func remove(clipID: String) {
        var waitersToResume: [CheckedContinuation<Bool, Never>] = []
        lock.lock()
        if let removed = buckets.removeValue(forKey: clipID) {
            waitersToResume = Array(removed.waiters.values)
        }
        clipOrder.removeAll { $0 == clipID }
        lock.unlock()

        for waiter in waitersToResume {
            waiter.resume(returning: false)
        }
    }

    /// Pops and returns up to `maxCount` trailing frames after `frameIndex` (sorted ascending)
    /// so playback completion can smoothly animate the server's closing-mouth tail frames.
    public func popTailFrames(clipID: String, after frameIndex: Int?, maxCount: Int = 3) -> [CGImage] {
        guard maxCount > 0 else {
            remove(clipID: clipID)
            return []
        }
        var waitersToResume: [CheckedContinuation<Bool, Never>] = []
        var removedBucket: Bucket?
        lock.lock()
        removedBucket = buckets.removeValue(forKey: clipID)
        if let removedBucket {
            waitersToResume = Array(removedBucket.waiters.values)
        }
        clipOrder.removeAll { $0 == clipID }
        lock.unlock()

        for waiter in waitersToResume {
            waiter.resume(returning: false)
        }

        guard let bucket = removedBucket, !bucket.isCancelled else {
            return []
        }
        let cutoff = frameIndex ?? -1
        let sortedKeys = bucket.frames.keys.filter { $0 > cutoff }.sorted()
        guard !sortedKeys.isEmpty else { return [] }
        return sortedKeys.suffix(maxCount).compactMap { bucket.frames[$0] }
    }

    public func clearAll() {
        var waitersToResume: [CheckedContinuation<Bool, Never>] = []
        lock.lock()
        for bucket in buckets.values {
            waitersToResume.append(contentsOf: bucket.waiters.values)
        }
        buckets.removeAll(keepingCapacity: false)
        clipOrder.removeAll(keepingCapacity: false)
        lock.unlock()

        for waiter in waitersToResume {
            waiter.resume(returning: false)
        }
    }
}

private final class PresentedClipStateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var clipID: String?
    private var frameIndex: Int?
    private var token: UInt64 = 0

    var currentToken: UInt64 {
        lock.lock()
        let current = token
        lock.unlock()
        return current
    }

    func updateIfChanged(clipID: String, frameIndex: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if self.clipID == clipID && self.frameIndex == frameIndex {
            return false
        }
        self.clipID = clipID
        self.frameIndex = frameIndex
        self.token &+= 1
        return true
    }

    func clearIfMatches(clipID: String) {
        lock.lock()
        if self.clipID == clipID {
            self.clipID = nil
            self.frameIndex = nil
        }
        lock.unlock()
    }

    func takeStateIfMatches(clipID: String) -> (frameIndex: Int?, token: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        let current = token
        guard self.clipID == clipID else { return (nil, current) }
        let idx = self.frameIndex
        self.clipID = nil
        self.frameIndex = nil
        return (idx, current)
    }

    func reset() {
        lock.lock()
        clipID = nil
        frameIndex = nil
        token &+= 1
        lock.unlock()
    }
}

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

    func sendClipPacket(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        lock.lock()
        guard let active = task, isReady else {
            lock.unlock()
            return false
        }
        lock.unlock()
        active.send(.data(data)) { _ in }
        return true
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
    public private(set) var liveFrameOpacity: Double = 0.0
    public private(set) var fallbackPortrait: CGImage?

    @ObservationIgnored private let transport = RemoteSocketTransportBox()
    @ObservationIgnored private let clipStore = RemoteClipFrameStore()
    @ObservationIgnored private let presentedClipStateBox = PresentedClipStateBox()
    @ObservationIgnored private let urlSession: URLSession
    @ObservationIgnored private var activeTask: URLSessionWebSocketTask?
    @ObservationIgnored private var receiveTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var idleResetTask: Task<Void, Never>?
    @ObservationIgnored private var clipTailTask: Task<Void, Never>?
    @ObservationIgnored private var isPlayingClosingTailFrames: Bool = false
    @ObservationIgnored private var liveFrameGeneration: UInt64 = 0
    @ObservationIgnored private var connectionGeneration: UInt64 = 0
    @ObservationIgnored private var reconnectAttempt: Int = 0
    @ObservationIgnored private var reconnectExhausted: Bool = false
    @ObservationIgnored private var expressionPreviewDeadline: TimeInterval = 0

    nonisolated static func shouldDisplayUnframedLiveFrame(
        voiceState: VoiceChatState?,
        hasLocalIdleVisual: Bool,
        isWithinExpressionPreview: Bool
    ) -> Bool {
        if !hasLocalIdleVisual { return true }
        if voiceState == .speaking { return true }
        if isWithinExpressionPreview { return true }
        return false
    }

    enum SyncConnectionAction: Equatable {
        case connectNewEndpoint
        case waitForScheduledReconnect
        case stayDisconnected
        case continueActiveConnection
    }

    nonisolated static func resolveSyncAction(
        endpointChanged: Bool,
        hasActiveTask: Bool,
        hasScheduledReconnect: Bool,
        reconnectExhausted: Bool
    ) -> SyncConnectionAction {
        if endpointChanged {
            return .connectNewEndpoint
        }
        if hasActiveTask {
            return .continueActiveConnection
        }
        if hasScheduledReconnect {
            return .waitForScheduledReconnect
        }
        if reconnectExhausted {
            return .stayDisconnected
        }
        return .connectNewEndpoint
    }

    @ObservationIgnored private var configuredEndpointKey: String?
    @ObservationIgnored private var lastSentVoiceState: VoiceChatState?
    @ObservationIgnored private var lastSentExpressionIssuedAt: TimeInterval?
    @ObservationIgnored private var cachedPortraitURL: URL?
    @ObservationIgnored private var cachedPortraitBase64: String?
    @ObservationIgnored private var portraitLoadTask: Task<Void, Never>?
    @ObservationIgnored private var portraitLoadGeneration: UInt64 = 0
    @ObservationIgnored private var pendingSyncContext: PendingSyncContext?
    @ObservationIgnored private var hasIdleVideoLayer: Bool = false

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
        clipStore.clearAll()
        presentedClipStateBox.reset()
        if let json = Self.encodeJSONString(.interrupt()) {
            transport.sendText(json)
        }
        Task { @MainActor [weak self] in
            self?.cancelClosingTailPlayback()
        }
    }

    /// Uploads a prefetched TTS audio clip to the remote renderer ahead of playback.
    public nonisolated func prewarmClip(clipID: String, audioData: Data, format: String) {
        guard transport.isConnectedAndReady, !audioData.isEmpty else { return }
        guard clipStore.registerIfNeeded(clipID: clipID) else { return }
        let uploadPayload = RemoteAvatarAudioEncoder.compactWAVForUploadIfNeeded(audioData, format: format)
        let packet = RemoteAvatarProtocol.encodeClipAudioPacket(
            clipID: clipID,
            format: format,
            audioData: uploadPayload
        )
        if !transport.sendClipPacket(packet) {
            clipStore.remove(clipID: clipID)
        }
    }

    /// Ensures the clip audio has been uploaded and waits for its prebuffer or complete batch.
    public nonisolated func prepareClip(
        clipID: String,
        audioData: Data,
        format: String,
        timeoutSeconds: Double = 10.0
    ) async -> Bool {
        guard transport.isConnectedAndReady, !audioData.isEmpty else { return false }
        prewarmClip(clipID: clipID, audioData: audioData, format: format)
        return await clipStore.waitUntilReady(clipID: clipID, timeoutSeconds: timeoutSeconds)
    }

    /// Updates the stage image to the exact frame matching elapsed speaker playback time.
    public nonisolated func presentClipFrame(clipID: String, elapsedSeconds: Double) {
        guard let selection = clipStore.frameSelection(
            for: clipID,
            elapsedSeconds: elapsedSeconds,
            leadSeconds: 0.10
        ) else {
            return
        }
        guard presentedClipStateBox.updateIfChanged(clipID: clipID, frameIndex: selection.index) else {
            return
        }
        let image = selection.image
        Task { @MainActor [weak self] in
            guard let self, self.transport.isConnectedAndReady else { return }
            self.displayLiveFrame(image)
        }
    }

    /// Releases cached frames once clip playback completes, animating any trailing closing-mouth frames
    /// and fading back to the idle loop if the next sentence does not arrive promptly.
    public nonisolated func finishClip(clipID: String) {
        let state = presentedClipStateBox.takeStateIfMatches(clipID: clipID)
        let tailFrames = clipStore.popTailFrames(clipID: clipID, after: state.frameIndex, maxCount: 3)
        Task { @MainActor [weak self] in
            self?.handleClipFinished(tailFrames: tailFrames, expectedToken: state.token)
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
        expression: AvatarExpressionRequest?,
        hasIdleVideo: Bool = false
    ) {
        hasIdleVideoLayer = hasIdleVideo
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
            clearLiveFrameImmediately()
            portraitLoadGeneration &+= 1

            if let portraitURL {
                if RemoteAvatarProtocol.websocketURL(from: baseURL) == nil {
                    disconnect(clearFrame: true, state: .idle)
                } else if isPaused {
                    disconnect(clearFrame: true, state: .idle)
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
                disconnect(clearFrame: true, state: .idle)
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
            disconnect(clearFrame: true, state: .idle)
            return
        }

        let trimmedModel = ctx.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModel = trimmedModel.isEmpty ? "ditto-default" : trimmedModel
        let portraitMarker = ctx.portraitURL?.path ?? ""
        let endpointKey = "\(wsURL.absoluteString)|\(resolvedModel)|\(ctx.apiKey)|\(portraitMarker)"

        let endpointChanged = configuredEndpointKey != endpointKey
        switch Self.resolveSyncAction(
            endpointChanged: endpointChanged,
            hasActiveTask: activeTask != nil,
            hasScheduledReconnect: reconnectTask != nil,
            reconnectExhausted: reconnectExhausted
        ) {
        case .connectNewEndpoint:
            if endpointChanged {
                clearLiveFrameImmediately()
            }
            configuredEndpointKey = endpointKey
            reconnectAttempt = 0
            reconnectExhausted = false
            connect(
                wsURL: wsURL,
                modelID: resolvedModel,
                apiKey: ctx.apiKey,
                fps: max(15, min(ctx.preferredFPS, 30)),
                voiceState: ctx.voiceState
            )
            return
        case .waitForScheduledReconnect:
            lastSentVoiceState = ctx.voiceState
            return
        case .stayDisconnected:
            return
        case .continueActiveConnection:
            break
        }

        if ctx.voiceState == .speaking {
            idleResetTask?.cancel()
            idleResetTask = nil
        }

        if lastSentVoiceState != ctx.voiceState {
            let wasSpeaking = (lastSentVoiceState == .speaking)
            lastSentVoiceState = ctx.voiceState
            sendMessage(.state(ctx.voiceState))
            if wasSpeaking && ctx.voiceState != .speaking {
                scheduleIdlePortraitReset()
            }
        }

        pollExpression(ctx.expression)
    }

    private func displayLiveFrame(_ image: CGImage) {
        liveFrameGeneration &+= 1
        idleResetTask?.cancel()
        idleResetTask = nil
        clipTailTask?.cancel()
        clipTailTask = nil
        isPlayingClosingTailFrames = false
        currentFrame = image
        if liveFrameOpacity < 1.0 {
            withAnimation(.easeOut(duration: 0.14)) {
                liveFrameOpacity = 1.0
            }
        }
    }

    private func clearLiveFrameImmediately() {
        liveFrameGeneration &+= 1
        idleResetTask?.cancel()
        idleResetTask = nil
        clipTailTask?.cancel()
        clipTailTask = nil
        isPlayingClosingTailFrames = false
        liveFrameOpacity = 0.0
        currentFrame = nil
    }

    private func cancelClosingTailPlayback() {
        clipTailTask?.cancel()
        clipTailTask = nil
        isPlayingClosingTailFrames = false
    }

    private func handleClipFinished(tailFrames: [CGImage], expectedToken: UInt64) {
        guard presentedClipStateBox.currentToken == expectedToken else { return }
        idleResetTask?.cancel()
        idleResetTask = nil
        clipTailTask?.cancel()
        clipTailTask = nil
        isPlayingClosingTailFrames = !tailFrames.isEmpty

        let expectedGen = liveFrameGeneration
        clipTailTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isPlayingClosingTailFrames = false
                if self.liveFrameGeneration == expectedGen {
                    self.clipTailTask = nil
                }
            }

            if !tailFrames.isEmpty {
                for frame in tailFrames {
                    guard !Task.isCancelled,
                          self.liveFrameGeneration == expectedGen,
                          self.presentedClipStateBox.currentToken == expectedToken else { return }
                    self.currentFrame = frame
                    try? await Task.sleep(for: .milliseconds(80))
                }
                self.isPlayingClosingTailFrames = false
            }

            guard !Task.isCancelled,
                  self.liveFrameGeneration == expectedGen,
                  self.presentedClipStateBox.currentToken == expectedToken else { return }

            if self.lastSentVoiceState == .speaking {
                let tailElapsedMs = tailFrames.count * 80
                let remainingPauseMs = max(0, 220 - tailElapsedMs)
                if remainingPauseMs > 0 {
                    try? await Task.sleep(for: .milliseconds(remainingPauseMs))
                }
                guard !Task.isCancelled,
                      self.liveFrameGeneration == expectedGen,
                      self.presentedClipStateBox.currentToken == expectedToken else { return }
            }

            guard self.fallbackPortrait != nil || self.hasIdleVideoLayer else { return }
            withAnimation(.easeInOut(duration: 0.28)) {
                self.liveFrameOpacity = 0.0
            }
        }
    }

    private func scheduleIdlePortraitReset(delayMilliseconds: Int = 120) {
        if isPlayingClosingTailFrames && delayMilliseconds > 0 {
            return
        }
        idleResetTask?.cancel()
        clipTailTask?.cancel()
        clipTailTask = nil
        isPlayingClosingTailFrames = false
        idleResetTask = Task { @MainActor [weak self] in
            if delayMilliseconds > 0 {
                try? await Task.sleep(for: .milliseconds(delayMilliseconds))
            }
            guard !Task.isCancelled, let self else { return }
            guard self.lastSentVoiceState != .speaking,
                  (self.fallbackPortrait != nil || self.hasIdleVideoLayer) else { return }
            withAnimation(.easeInOut(duration: 0.28)) {
                self.liveFrameOpacity = 0.0
            }
        }
    }

    public func pollExpression(_ expression: AvatarExpressionRequest?) {
        guard activeTask != nil, let expression else { return }
        if lastSentExpressionIssuedAt != expression.issuedAt {
            lastSentExpressionIssuedAt = expression.issuedAt
            if expression.expression == .neutral {
                expressionPreviewDeadline = 0
            } else {
                expressionPreviewDeadline = ProcessInfo.processInfo.systemUptime + max(expression.duration, 2.5) + 1.5
            }
            sendMessage(.expression(expression))
        }
    }

    public func disconnect(clearFrame: Bool, state: ConnectionState = .idle) {
        connectionGeneration &+= 1
        pendingSyncContext = nil
        idleResetTask?.cancel()
        idleResetTask = nil
        clipTailTask?.cancel()
        clipTailTask = nil
        isPlayingClosingTailFrames = false
        expressionPreviewDeadline = 0
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAttempt = 0
        reconnectExhausted = false
        receiveTask?.cancel()
        receiveTask = nil
        activeTask = nil
        configuredEndpointKey = nil
        lastSentVoiceState = nil
        lastSentExpressionIssuedAt = nil
        transport.detachAll()
        clipStore.clearAll()
        presentedClipStateBox.reset()
        if clearFrame {
            clearLiveFrameImmediately()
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
        reconnectExhausted = false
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
                reconnectExhausted = false
                switch message {
                case .data(let frameBytes):
                    if let clipPacket = RemoteAvatarProtocol.decodeClipFramePacket(frameBytes) {
                        if let decoded = await Self.decodeCGImage(from: clipPacket.jpegData) {
                            guard connectionGeneration == generation else { return }
                            clipStore.storeFrame(
                                clipID: clipPacket.header.clipID,
                                index: clipPacket.header.idx,
                                fps: clipPacket.header.fps,
                                image: decoded
                            )
                        }
                    } else if Self.shouldDisplayUnframedLiveFrame(
                        voiceState: lastSentVoiceState,
                        hasLocalIdleVisual: fallbackPortrait != nil || hasIdleVideoLayer,
                        isWithinExpressionPreview: ProcessInfo.processInfo.systemUptime <= expressionPreviewDeadline
                    ), let decoded = await Self.decodeCGImage(from: frameBytes) {
                        guard connectionGeneration == generation else { return }
                        displayLiveFrame(decoded)
                    }
                case .string(let text):
                    handleServerText(text, task: task)
                @unknown default:
                    break
                }
            } catch {
                guard connectionGeneration == generation else { return }
                transport.detachIfMatches(task)
                clipStore.clearAll()
                presentedClipStateBox.reset()
                activeTask = nil

                let closeCode = task.closeCode
                if closeCode == URLSessionWebSocketTask.CloseCode(rawValue: 4401)
                    || closeCode == URLSessionWebSocketTask.CloseCode(rawValue: 4403)
                {
                    reconnectExhausted = true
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
        case "clip_end":
            if let clipID = msg.clipID {
                clipStore.markComplete(
                    clipID: clipID,
                    totalFrames: msg.totalFrames,
                    fps: msg.fps,
                    cancelled: msg.cancelled ?? false
                )
            }
        case "idle_reset":
            expressionPreviewDeadline = 0
            if lastSentVoiceState != .speaking {
                scheduleIdlePortraitReset(delayMilliseconds: 0)
            }
        case "error":
            clipStore.clearAll()
            presentedClipStateBox.reset()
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
        guard reconnectAttempt < 3 else {
            reconnectTask = nil
            reconnectExhausted = true
            return
        }
        reconnectAttempt += 1
        let delaySeconds = UInt64(1 << (reconnectAttempt - 1))

        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard !Task.isCancelled, let self, self.connectionGeneration == generation else { return }
            self.reconnectTask = nil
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
                  let cgImage = decodeOrientedPortraitSync(from: rawData)
            else {
                return (nil, nil)
            }
            if let jpegData = encodeScaledJPEG(cgImage: cgImage, maxDimension: 1024) {
                return (cgImage, jpegData.base64EncodedString())
            }
            return (cgImage, rawData.base64EncodedString())
        }.value
    }

    nonisolated static func decodeOrientedPortraitSync(from data: Data, maxPixelSize: Int = 1536) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(256, maxPixelSize),
        ]
        if let oriented = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            return oriented
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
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

    /// Thread-safe prefetched TTS audio pre-rendering forwarding entry.
    public nonisolated func prewarmClip(clipID: String, audioData: Data, format: String) {
        client.prewarmClip(clipID: clipID, audioData: audioData, format: format)
    }

    /// Thread-safe clip frame preparation forwarding entry.
    public nonisolated func prepareClip(
        clipID: String,
        audioData: Data,
        format: String,
        timeoutSeconds: Double = 10.0
    ) async -> Bool {
        await client.prepareClip(
            clipID: clipID,
            audioData: audioData,
            format: format,
            timeoutSeconds: timeoutSeconds
        )
    }

    /// Thread-safe audio-clock frame presentation entry.
    public nonisolated func presentClipFrame(clipID: String, elapsedSeconds: Double) {
        client.presentClipFrame(clipID: clipID, elapsedSeconds: elapsedSeconds)
    }

    /// Thread-safe clip cleanup entry.
    public nonisolated func finishClip(clipID: String) {
        client.finishClip(clipID: clipID)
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

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visibleErrorBanner: String?
    @State private var lastShownErrorReason: String?
    @State private var errorBannerHideTask: Task<Void, Never>?

    private var hasVisualPortrait: Bool {
        client.fallbackPortrait != nil || context.idleVideoURL != nil || client.currentFrame != nil
    }

    private var fallbackAspectRatio: CGFloat? {
        guard let fallback = client.fallbackPortrait, fallback.height > 0 else { return nil }
        return CGFloat(fallback.width) / CGFloat(fallback.height)
    }

    private var resolvedAPIKey: String {
        let fromContext = context.remoteAPIKeyProvider()
        return fromContext.isEmpty ? fallbackAPIKeyProvider() : fromContext
    }

    @ViewBuilder
    private func stageImageLayer(_ image: CGImage) -> some View {
        Color.clear
            .overlay(alignment: .top) {
                Image(decorative: image, scale: 1.0)
                    .resizable()
                    .scaledToFill()
            }
            .clipped()
    }

    var body: some View {
        ZStack {
            if hasVisualPortrait {
                ZStack {
                    if let fallback = client.fallbackPortrait {
                        stageImageLayer(fallback)
                    }
                    if let idleVideoURL = context.idleVideoURL {
                        LoopingMutedVideoView(
                            url: idleVideoURL,
                            isPlaying: context.isIdleVideoPlaybackAllowed,
                            alignment: .top,
                            preferredAspectRatio: fallbackAspectRatio
                        )
                        .opacity((context.isIdleVideoPlaybackAllowed || client.fallbackPortrait == nil) ? 1 : 0)
                        .allowsHitTesting(false)
                    }
                    if let live = client.currentFrame {
                        stageImageLayer(live)
                            .opacity(client.liveFrameOpacity)
                    }
                }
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

            if let reason = visibleErrorBanner, hasVisualPortrait {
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
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture {
            context.onTap()
        }
        .onAppear {
            syncClient()
            syncErrorBanner(for: client.connectionState)
        }
        .onChange(of: client.connectionState) { _, newState in
            syncErrorBanner(for: newState)
        }
        .onChange(of: context.remoteBaseURL) { _, _ in
            lastShownErrorReason = nil
            syncClient()
        }
        .onChange(of: context.remoteModelID) { _, _ in
            lastShownErrorReason = nil
            syncClient()
        }
        .onChange(of: context.remoteCredentialRevision) { _, _ in
            lastShownErrorReason = nil
            syncClient()
        }
        .onChange(of: context.portraitURL) { _, _ in syncClient() }
        .onChange(of: context.idleVideoURL) { _, _ in syncClient() }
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
            errorBannerHideTask?.cancel()
            errorBannerHideTask = nil
            visibleErrorBanner = nil
            lastShownErrorReason = nil
            client.disconnect(clearFrame: true, state: .idle)
        }
    }

    private func syncErrorBanner(for state: RemoteStreamAvatarClient.ConnectionState) {
        switch state {
        case .idle, .connected:
            errorBannerHideTask?.cancel()
            errorBannerHideTask = nil
            lastShownErrorReason = nil
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                visibleErrorBanner = nil
            }
        case .connecting:
            break
        case .error(let reason):
            guard lastShownErrorReason != reason else { return }
            lastShownErrorReason = reason
            errorBannerHideTask?.cancel()
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                visibleErrorBanner = reason
            }
            errorBannerHideTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(4.5))
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                    visibleErrorBanner = nil
                }
            }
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
            expression: context.expressionProvider(),
            hasIdleVideo: context.idleVideoURL != nil
        )
    }
}
