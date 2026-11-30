// SPDX-License-Identifier: MIT

import Foundation

/// Encodes mono Float32 PCM waveforms into a standard 44-byte RIFF/WAVE PCM16 buffer.
public enum LocalTTSWAVEncoder {
    /// Encodes `samples` (expected in `[-1.0, 1.0]`) as 16-bit mono PCM WAV data.
    /// Non-finite samples (`NaN`, `±Inf`) are zeroed cleanly instead of overflowing.
    public static func encodePCM16WAV(samples: [Float], sampleRate: Int = 24_000) -> Data {
        guard !samples.isEmpty, sampleRate > 0 else { return Data() }

        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let bytesPerSample = Int(bitsPerSample) / 8
        let dataSize = samples.count * bytesPerSample
        let totalBytes = 44 + dataSize

        var data = Data(count: totalBytes)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }

            writeASCII("RIFF", to: base, offset: 0)
            writeLE(UInt32(36 + dataSize), to: base, offset: 4)
            writeASCII("WAVE", to: base, offset: 8)

            writeASCII("fmt ", to: base, offset: 12)
            writeLE(UInt32(16), to: base, offset: 16)
            writeLE(UInt16(1), to: base, offset: 20)
            writeLE(numChannels, to: base, offset: 22)
            writeLE(UInt32(sampleRate), to: base, offset: 24)
            writeLE(UInt32(sampleRate * Int(numChannels) * bytesPerSample), to: base, offset: 28)
            writeLE(numChannels * UInt16(bytesPerSample), to: base, offset: 32)
            writeLE(bitsPerSample, to: base, offset: 34)

            writeASCII("data", to: base, offset: 36)
            writeLE(UInt32(dataSize), to: base, offset: 40)

            var dst = base.advanced(by: 44)
            for sample in samples {
                let finite = sample.isFinite ? sample : 0
                let clamped = max(-1.0 as Float, min(1.0 as Float, finite))
                let scaled = (clamped * 32767.0).rounded()
                let pcm = Int16(max(-32767.0, min(32767.0, scaled)))
                var le = pcm.littleEndian
                withUnsafeBytes(of: &le) { src in
                    if let srcBase = src.baseAddress {
                        dst.copyMemory(from: srcBase, byteCount: 2)
                    }
                }
                dst = dst.advanced(by: 2)
            }
        }
        return data
    }

    private static func writeASCII(_ s: StaticString, to base: UnsafeMutableRawPointer, offset: Int) {
        s.withUTF8Buffer { utf8 in
            if let srcBase = utf8.baseAddress {
                base.advanced(by: offset).copyMemory(from: srcBase, byteCount: utf8.count)
            }
        }
    }

    private static func writeLE<T: FixedWidthInteger>(_ value: T, to base: UnsafeMutableRawPointer, offset: Int) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { src in
            if let srcBase = src.baseAddress {
                base.advanced(by: offset).copyMemory(from: srcBase, byteCount: MemoryLayout<T>.size)
            }
        }
    }
}
