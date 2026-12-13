// SPDX-License-Identifier: MIT

import AVFoundation
import Foundation

/// Thread-safe streaming PCM player built on `AVAudioEngine` + `AVAudioPlayerNode` + `AVAudioUnitTimePitch`.
/// Plays incremental mono Float32 chunks produced by streaming local TTS backends without writing temporary
/// WAV files, while preserving pitch-corrected speech rate control.
internal final class LocalStreamingPCMPlayer: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var timePitch: AVAudioUnitTimePitch?
    private var configuredSampleRate: Int = 0
    private var configuredRate: Float = 1.0
    private var generation: UInt64 = 0
    private var pendingBuffers: Int = 0
    private var prebufferTargetFrames: Int = 0
    private var prebufferedFrames: Int = 0
    private var playbackStarted: Bool = false
    private var playbackFailed = false
    private var drainContinuation: CheckedContinuation<Void, Error>?

    deinit {
        lock.lock()
        let node = playerNode
        let audioEngine = engine
        let cont = drainContinuation
        playerNode = nil
        engine = nil
        timePitch = nil
        drainContinuation = nil
        pendingBuffers = 0
        prebufferTargetFrames = 0
        prebufferedFrames = 0
        playbackStarted = false
        lock.unlock()

        node?.stop()
        audioEngine?.stop()
        cont?.resume(throwing: CancellationError())
    }

    internal static func clampedRate(_ rate: Double) -> Float {
        guard rate.isFinite else { return 1.0 }
        let clamped = min(
            max(rate, LocalTTSAudioTimeStretcher.minRate),
            LocalTTSAudioTimeStretcher.maxRate
        )
        return Float(clamped)
    }

    internal static func makeMonoFloatBuffer(samples: [Float], sampleRate: Int) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty, sampleRate > 0 else { return nil }
        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: Double(sampleRate),
            channels: 1
        ) else {
            return nil
        }
        let frameCount = AVAudioFrameCount(samples.count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let channel = buffer.floatChannelData?[0] else {
            return nil
        }
        buffer.frameLength = frameCount
        for index in samples.indices {
            let value = samples[index]
            if value.isFinite {
                channel[index] = min(max(value, -1.0), 1.0)
            } else {
                channel[index] = 0
            }
        }
        return buffer
    }

    /// Resets any prior playback session, ensures the audio graph is configured for `sampleRate` and `rate`
    /// without starting the render thread until the first chunk arrives (or the optional prebuffer fills),
    /// and returns the generation token that callers must pass to `enqueue` and `drain`.
    internal func prepare(sampleRate: Int, rate: Double, prebufferSeconds: Double = 0) throws -> UInt64 {
        guard sampleRate > 0 else {
            throw LocalMLXTTSError.audioPlaybackFailed
        }
        let targetRate = Self.clampedRate(rate)
        let targetPrebufferFrames = prebufferSeconds > 0
            ? Int((Double(sampleRate) * prebufferSeconds).rounded())
            : 0

        lock.lock()
        generation &+= 1
        let expectedGeneration = generation
        pendingBuffers = 0
        prebufferTargetFrames = targetPrebufferFrames
        prebufferedFrames = 0
        playbackStarted = false
        playbackFailed = false
        configuredRate = targetRate
        let prevCont = drainContinuation
        drainContinuation = nil
        let existingNode = playerNode
        let existingEngine = engine
        let needsRebuild = existingEngine == nil || existingNode == nil || configuredSampleRate != sampleRate
        if needsRebuild {
            playerNode = nil
            engine = nil
            timePitch = nil
            configuredSampleRate = 0
        }
        lock.unlock()

        prevCont?.resume(throwing: CancellationError())
        existingNode?.stop()
        if needsRebuild {
            existingEngine?.stop()
        }

        if needsRebuild {
            let graph = try Self.buildGraph(sampleRate: sampleRate, rate: targetRate)
            graph.engine.prepare()
            lock.lock()
            guard generation == expectedGeneration else {
                lock.unlock()
                graph.playerNode.stop()
                graph.engine.stop()
                throw CancellationError()
            }
            engine = graph.engine
            playerNode = graph.playerNode
            timePitch = graph.timePitch
            configuredSampleRate = sampleRate
            lock.unlock()
        } else {
            lock.lock()
            guard generation == expectedGeneration,
                  let activeEngine = engine,
                  let activeTimePitch = timePitch else {
                lock.unlock()
                throw CancellationError()
            }
            Self.applyRate(targetRate, to: activeTimePitch)
            if !activeEngine.isRunning {
                activeEngine.prepare()
            }
            lock.unlock()
        }

        return expectedGeneration
    }

    /// Schedules a synthesized Float32 PCM chunk for immediate playback if `expectedGeneration` is still active.
    /// Returns `true` when the chunk was successfully scheduled on the active audio engine.
    @discardableResult
    internal func enqueue(samples: [Float], sampleRate: Int, generation expectedGeneration: UInt64) -> Bool {
        guard let buffer = Self.makeMonoFloatBuffer(samples: samples, sampleRate: sampleRate) else {
            return false
        }

        lock.lock()
        guard generation == expectedGeneration else {
            lock.unlock()
            return false
        }

        if engine == nil || playerNode == nil || (configuredSampleRate != sampleRate && pendingBuffers == 0) {
            let oldNode = playerNode
            let oldEngine = engine
            let activeRate = configuredRate
            playerNode = nil
            engine = nil
            timePitch = nil
            configuredSampleRate = 0
            lock.unlock()

            oldNode?.stop()
            oldEngine?.stop()

            guard let rebuilt = try? Self.buildGraph(sampleRate: sampleRate, rate: activeRate) else {
                lock.lock()
                if generation == expectedGeneration {
                    playbackFailed = true
                }
                lock.unlock()
                return false
            }

            lock.lock()
            guard generation == expectedGeneration else {
                lock.unlock()
                rebuilt.playerNode.stop()
                rebuilt.engine.stop()
                return false
            }
            engine = rebuilt.engine
            playerNode = rebuilt.playerNode
            timePitch = rebuilt.timePitch
            configuredSampleRate = sampleRate
        }

        guard let activeEngine = engine,
              let activeNode = playerNode,
              configuredSampleRate == sampleRate else {
            lock.unlock()
            return false
        }

        let didColdStart = !activeEngine.isRunning
        if didColdStart {
            do {
                try activeEngine.start()
            } catch {
                playbackFailed = true
                lock.unlock()
                return false
            }
        }

        if didColdStart,
           let leadSilence = Self.makeMonoFloatBuffer(
               samples: [Float](repeating: 0, count: max(1, sampleRate / 22)),
               sampleRate: sampleRate
           ) {
            pendingBuffers += 1
            activeNode.scheduleBuffer(leadSilence, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                self?.handleBufferCompleted(generation: expectedGeneration)
            }
        }

        pendingBuffers += 1
        activeNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            self?.handleBufferCompleted(generation: expectedGeneration)
        }
        if !playbackStarted {
            prebufferedFrames += Int(buffer.frameLength)
            if prebufferTargetFrames == 0 || prebufferedFrames >= prebufferTargetFrames {
                playbackStarted = true
                activeNode.play()
            }
        } else if !activeNode.isPlaying {
            activeNode.play()
        }
        lock.unlock()
        return true
    }

    /// Suspends until every enqueued chunk for `expectedGeneration` finishes playing, or throws `CancellationError`.
    internal func drain(generation expectedGeneration: UInt64) async throws {
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                guard generation == expectedGeneration else {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if playbackFailed {
                    lock.unlock()
                    continuation.resume(throwing: LocalMLXTTSError.audioPlaybackFailed)
                    return
                }
                if !playbackStarted && pendingBuffers > 0,
                   let activeNode = playerNode,
                   engine?.isRunning == true {
                    playbackStarted = true
                    if !activeNode.isPlaying {
                        activeNode.play()
                    }
                }
                if pendingBuffers == 0 || engine?.isRunning != true {
                    lock.unlock()
                    continuation.resume(returning: ())
                    return
                }
                let previous = drainContinuation
                drainContinuation = continuation
                lock.unlock()
                previous?.resume(throwing: CancellationError())
            }
        } onCancel: { [weak self] in
            self?.stop(ifGeneration: expectedGeneration, stopEngine: true)
        }
    }

    internal func stop(stopEngine: Bool = true) {
        stop(ifGeneration: nil, stopEngine: stopEngine)
    }

    private func stop(ifGeneration expectedGeneration: UInt64?, stopEngine: Bool) {
        lock.lock()
        if let expectedGeneration, generation != expectedGeneration {
            lock.unlock()
            return
        }
        generation &+= 1
        pendingBuffers = 0
        prebufferTargetFrames = 0
        prebufferedFrames = 0
        playbackStarted = false
        playbackFailed = false
        let activeNode = playerNode
        let activeEngine = stopEngine ? engine : nil
        if stopEngine {
            playerNode = nil
            engine = nil
            timePitch = nil
            configuredSampleRate = 0
        }
        let cont = drainContinuation
        drainContinuation = nil
        lock.unlock()

        activeNode?.stop()
        activeEngine?.stop()
        cont?.resume(throwing: CancellationError())
    }

    private func handleBufferCompleted(generation expectedGeneration: UInt64) {
        lock.lock()
        guard generation == expectedGeneration else {
            lock.unlock()
            return
        }
        pendingBuffers = max(0, pendingBuffers - 1)
        let cont: CheckedContinuation<Void, Error>?
        if pendingBuffers == 0 {
            cont = drainContinuation
            drainContinuation = nil
        } else {
            cont = nil
        }
        lock.unlock()

        cont?.resume(returning: ())
    }

    private static func applyRate(_ rate: Float, to timePitch: AVAudioUnitTimePitch) {
        timePitch.pitch = 0
        if abs(Double(rate) - 1.0) < 0.01 {
            timePitch.bypass = true
            timePitch.rate = 1.0
        } else {
            timePitch.bypass = false
            timePitch.rate = rate
        }
    }

    private static func buildGraph(
        sampleRate: Int,
        rate: Float
    ) throws -> (engine: AVAudioEngine, playerNode: AVAudioPlayerNode, timePitch: AVAudioUnitTimePitch) {
        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: Double(sampleRate),
            channels: 1
        ) else {
            throw LocalMLXTTSError.audioPlaybackFailed
        }
        let engine = AVAudioEngine()
        let playerNode = AVAudioPlayerNode()
        let timePitch = AVAudioUnitTimePitch()
        applyRate(rate, to: timePitch)

        engine.attach(playerNode)
        engine.attach(timePitch)
        engine.connect(playerNode, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)
        return (engine, playerNode, timePitch)
    }
}
