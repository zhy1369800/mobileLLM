// SPDX-License-Identifier: Apache-2.0

import Accelerate
import Foundation

/// 80-dim log-mel feature extractor for CAM++ speaker embeddings.
///
/// Matches Kaldi FBank defaults used by 3D-Speaker/CAM++:
/// nFFT=400, hop=160, 80 mel bins, 16 kHz, pre-emphasis=0.97, Povey window,
/// HTK mel scale, Slaney normalization, and per-bin cepstral mean normalization.
final class CamPlusPlusMelExtractor {
    let sampleRate: Int = 16_000
    let nFFT: Int = 400
    let hopLength: Int = 160
    let nMels: Int = 80

    private let preEmphasis: Float = 0.97
    private let paddedFFT: Int = 512
    private let log2PaddedFFT: vDSP_Length = 9
    private var fftSetup: FFTSetup
    private var window: [Float]
    private var melFilterbankT: [Float] = []  // [nBins, nMels]

    init() {
        // Povey window (Kaldi default): pow(0.5 - 0.5 * cos(2π * i / (N - 1)), 0.85)
        window = [Float](repeating: 0, count: 400)
        for i in 0..<400 {
            let hann = 0.5 - 0.5 * cos(2.0 * Float.pi * Float(i) / Float(399))
            window[i] = pow(hann, 0.85)
        }

        guard let setup = vDSP_create_fftsetup(9, FFTRadix(kFFTRadix2)) else {
            fatalError("Failed to create vDSP FFT setup for CamPlusPlusMelExtractor")
        }
        fftSetup = setup
        setupMelFilterbank()
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    private func setupMelFilterbank() {
        let fMin: Float = 20.0
        let fMax: Float = Float(sampleRate) / 2.0

        func hzToMel(_ hz: Float) -> Float {
            2595.0 * log10(1.0 + hz / 700.0)
        }

        func melToHz(_ mel: Float) -> Float {
            700.0 * (pow(10.0, mel / 2595.0) - 1.0)
        }

        let nBins = paddedFFT / 2 + 1  // 257

        var fftFreqs = [Float](repeating: 0, count: nBins)
        for i in 0..<nBins {
            fftFreqs[i] = Float(i) * Float(sampleRate) / Float(paddedFFT)
        }

        let melMin = hzToMel(fMin)
        let melMax = hzToMel(fMax)

        let nMelPoints = nMels + 2
        var melPoints = [Float](repeating: 0, count: nMelPoints)
        for i in 0..<nMelPoints {
            melPoints[i] = melMin + Float(i) * (melMax - melMin) / Float(nMelPoints - 1)
        }

        let filterFreqs = melPoints.map { melToHz($0) }

        var filterDiff = [Float](repeating: 0, count: nMelPoints - 1)
        for i in 0..<(nMelPoints - 1) {
            filterDiff[i] = filterFreqs[i + 1] - filterFreqs[i]
        }

        // Build filterbank [nBins, nMels]
        var filterbank = [Float](repeating: 0, count: nBins * nMels)
        for bin in 0..<nBins {
            let freq = fftFreqs[bin]
            for mel in 0..<nMels {
                let lowFreq = filterFreqs[mel]
                let highFreq = filterFreqs[mel + 2]
                let downSlope = (freq - lowFreq) / filterDiff[mel]
                let upSlope = (highFreq - freq) / filterDiff[mel + 1]
                filterbank[bin * nMels + mel] = max(0.0, min(downSlope, upSlope))
            }
        }

        // Slaney normalization
        for mel in 0..<nMels {
            let enorm = 2.0 / (filterFreqs[mel + 2] - filterFreqs[mel])
            for bin in 0..<nBins {
                filterbank[bin * nMels + mel] *= enorm
            }
        }

        // Store directly as [nBins, nMels] so extractRaw avoids per-call transposes.
        self.melFilterbankT = filterbank
    }

    /// Extract raw 80-dim log-mel features as a flat Float array.
    ///
    /// - Parameter audio: PCM Float32 samples at 16 kHz
    /// - Returns: `(melSpec, nFrames)` where `melSpec` is flat `[nFrames * 80]`
    func extractRaw(_ audio: [Float]) -> (melSpec: [Float], nFrames: Int) {
        guard audio.count >= 2 else {
            return ([], 0)
        }

        let nBins = paddedFFT / 2 + 1
        let halfPadded = paddedFFT / 2

        // Pre-emphasis: y[n] = x[n] - coeff * x[n-1]
        var emphasized = [Float](repeating: 0, count: audio.count)
        emphasized[0] = audio[0]
        for i in 1..<audio.count {
            emphasized[i] = audio[i] - preEmphasis * audio[i - 1]
        }

        // Reflect padding
        let padLength = nFFT / 2
        var paddedAudio = [Float](repeating: 0, count: padLength + emphasized.count + padLength)

        for i in 0..<padLength {
            let srcIdx = min(padLength - i, emphasized.count - 1)
            paddedAudio[i] = emphasized[max(0, srcIdx)]
        }
        for i in 0..<emphasized.count {
            paddedAudio[padLength + i] = emphasized[i]
        }
        for i in 0..<padLength {
            let srcIdx = emphasized.count - 2 - i
            paddedAudio[padLength + emphasized.count + i] = emphasized[max(0, srcIdx)]
        }

        let nFrames = (paddedAudio.count - nFFT) / hopLength + 1
        guard nFrames > 0 else {
            return ([], 0)
        }

        var splitReal = [Float](repeating: 0, count: halfPadded)
        var splitImag = [Float](repeating: 0, count: halfPadded)
        var paddedFrame = [Float](repeating: 0, count: paddedFFT)
        var magnitude = [Float](repeating: 0, count: nFrames * nBins)

        for frame in 0..<nFrames {
            let start = frame * hopLength

            paddedAudio.withUnsafeBufferPointer { buf in
                vDSP_vmul(buf.baseAddress! + start, 1, window, 1, &paddedFrame, 1, vDSP_Length(nFFT))
            }
            for i in nFFT..<paddedFFT {
                paddedFrame[i] = 0
            }

            for i in 0..<halfPadded {
                splitReal[i] = paddedFrame[2 * i]
                splitImag[i] = paddedFrame[2 * i + 1]
            }

            splitReal.withUnsafeMutableBufferPointer { realBuf in
                splitImag.withUnsafeMutableBufferPointer { imagBuf in
                    var splitComplex = DSPSplitComplex(
                        realp: realBuf.baseAddress!,
                        imagp: imagBuf.baseAddress!)
                    vDSP_fft_zrip(fftSetup, &splitComplex, 1, log2PaddedFFT, FFTDirection(kFFTDirection_Forward))
                }
            }

            // Note: vDSP_fft_zrip scales non-DC/Nyquist bins by 2x, which shifts all
            // frames uniformly by a constant log-offset that CMN removes below.
            let baseIdx = frame * nBins
            magnitude[baseIdx] = splitReal[0] * splitReal[0]
            magnitude[baseIdx + halfPadded] = splitImag[0] * splitImag[0]
            for k in 1..<halfPadded {
                magnitude[baseIdx + k] = splitReal[k] * splitReal[k] + splitImag[k] * splitImag[k]
            }
        }

        // Mel filterbank matmul
        var melSpec = [Float](repeating: 0, count: nFrames * nMels)
        vDSP_mmul(magnitude, 1, melFilterbankT, 1, &melSpec, 1,
                  vDSP_Length(nFrames), vDSP_Length(nMels), vDSP_Length(nBins))

        // Log-mel: log(max(x, 1e-10)) — operate via mutable buffer pointer to satisfy Swift exclusivity.
        let count = melSpec.count
        var countN = Int32(count)
        var epsilon: Float = 1e-10
        var hi: Float = .greatestFiniteMagnitude
        melSpec.withUnsafeMutableBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            vDSP_vclip(ptr, 1, &epsilon, &hi, ptr, 1, vDSP_Length(count))
            vvlogf(ptr, ptr, &countN)
        }

        // CMN (Cepstral Mean Normalization): subtract per-bin temporal mean.
        // Matches 3D-Speaker Python: feat = feat - feat.mean(0, keepdim=True)
        var binMeans = [Float](repeating: 0, count: nMels)
        for frame in 0..<nFrames {
            let base = frame * nMels
            for bin in 0..<nMels {
                binMeans[bin] += melSpec[base + bin]
            }
        }
        var invFrames = 1.0 / Float(nFrames)
        binMeans.withUnsafeMutableBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            vDSP_vsmul(ptr, 1, &invFrames, ptr, 1, vDSP_Length(nMels))
        }

        for frame in 0..<nFrames {
            let base = frame * nMels
            for bin in 0..<nMels {
                melSpec[base + bin] -= binMeans[bin]
            }
        }

        return (melSpec, nFrames)
    }
}
