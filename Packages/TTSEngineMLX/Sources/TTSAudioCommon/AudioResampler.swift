// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import Foundation

/// Band-limited audio resampler built on `AVAudioConverter` for speech model inputs.
public enum AudioFileLoader {
    /// Resamples mono Float32 PCM from `sourceRate` to `targetRate` with anti-alias filtering.
    public static func resample(_ samples: [Float], from sourceRate: Int, to targetRate: Int) -> [Float] {
        guard !samples.isEmpty, sourceRate > 0, targetRate > 0, sourceRate != targetRate else {
            return samples
        }

        guard let sourceFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sourceRate),
            channels: 1,
            interleaved: false
        ),
        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(targetRate),
            channels: 1,
            interleaved: false
        ),
        let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            return linearResample(samples, from: sourceRate, to: targetRate)
        }

        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue

        let ratio = Double(targetRate) / Double(sourceRate)
        guard let resampled = convertDrained(
            samples: samples,
            converter: converter,
            sourceFormat: sourceFormat,
            targetFormat: targetFormat,
            ratio: ratio
        ) else {
            return linearResample(samples, from: sourceRate, to: targetRate)
        }
        return resampled
    }

    private static func convertDrained(
        samples: [Float],
        converter: AVAudioConverter,
        sourceFormat: AVAudioFormat,
        targetFormat: AVAudioFormat,
        ratio: Double
    ) -> [Float]? {
        let inputChunkCapacity = 8_192
        let outputChunkCapacity = max(8_192, Int(ceil(Double(inputChunkCapacity) * ratio)) + 1_024)
        guard let sourceBuffer = AVAudioPCMBuffer(
            pcmFormat: sourceFormat,
            frameCapacity: AVAudioFrameCount(inputChunkCapacity)
        ),
        let sourceChannel = sourceBuffer.floatChannelData?[0],
        let targetBuffer = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: AVAudioFrameCount(outputChunkCapacity)
        ) else {
            return nil
        }

        let expectedCount = max(1, Int((Double(samples.count) * ratio).rounded()))
        var output: [Float] = []
        output.reserveCapacity(expectedCount + 256)

        var inputOffset = 0
        while true {
            let offsetBeforeCall = inputOffset
            targetBuffer.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: targetBuffer, error: &error) { inNumberOfPackets, outStatus in
                guard inputOffset < samples.count else {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let remaining = samples.count - inputOffset
                let requested = max(1, Int(inNumberOfPackets))
                let framesToFeed = min(remaining, min(inputChunkCapacity, requested))
                for i in 0..<framesToFeed {
                    let value = samples[inputOffset + i]
                    sourceChannel[i] = value.isFinite ? value : 0
                }
                sourceBuffer.frameLength = AVAudioFrameCount(framesToFeed)
                inputOffset += framesToFeed
                outStatus.pointee = .haveData
                return sourceBuffer
            }

            let produced = Int(targetBuffer.frameLength)
            if produced > 0, let channel = targetBuffer.floatChannelData?[0] {
                output.append(contentsOf: UnsafeBufferPointer(start: channel, count: produced))
            }

            if status == .error || error != nil {
                return nil
            }
            if status == .endOfStream {
                break
            }
            if produced == 0 && inputOffset == offsetBeforeCall {
                return nil
            }
        }

        guard !output.isEmpty else {
            return nil
        }
        let leadingExcess = min(Int(converter.primeInfo.leadingFrames), max(0, output.count - expectedCount))
        if leadingExcess > 0 {
            output.removeFirst(leadingExcess)
        }
        if output.count > expectedCount {
            output.removeLast(output.count - expectedCount)
        } else if output.count < expectedCount {
            output.append(contentsOf: repeatElement(Float(0), count: expectedCount - output.count))
        }

        for index in output.indices where !output[index].isFinite {
            output[index] = 0
        }
        return output
    }

    private static func linearResample(_ samples: [Float], from sourceRate: Int, to targetRate: Int) -> [Float] {
        let ratio = Double(sourceRate) / Double(targetRate)
        let outputCount = max(1, Int((Double(samples.count) / ratio).rounded(.down)))
        var output = [Float]()
        output.reserveCapacity(outputCount)

        for index in 0..<outputCount {
            let sourcePos = Double(index) * ratio
            let lower = Int(sourcePos)
            let upper = min(lower + 1, samples.count - 1)
            let weight = Float(sourcePos - Double(lower))
            let a = samples[lower].isFinite ? samples[lower] : 0
            let b = samples[upper].isFinite ? samples[upper] : a
            output.append(a * (1.0 - weight) + b * weight)
        }
        return output
    }
}
