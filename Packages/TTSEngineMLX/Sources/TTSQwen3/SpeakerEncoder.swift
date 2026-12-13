import Foundation
import MLX
import MLXNN
import MLXFast
import TTSAudioCommon
import TTSMLXCommon

// MARK: - Squeeze-Excitation Block

class SEBlock: Module {
    @ModuleInfo var conv1: Conv1d
    @ModuleInfo var conv2: Conv1d

    init(channels: Int, bottleneck: Int = 128) {
        self._conv1.wrappedValue = Conv1d(
            inputChannels: channels, outputChannels: bottleneck,
            kernelSize: 1, bias: true)
        self._conv2.wrappedValue = Conv1d(
            inputChannels: bottleneck, outputChannels: channels,
            kernelSize: 1, bias: true)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        // x: [B, T, C]
        let s = x.mean(axis: 1, keepDims: true)  // [B, 1, C]
        let h = sigmoid(conv2(relu(conv1(s))))    // [B, 1, C]
        return x * h
    }
}

// MARK: - Res2Net Block

class Res2NetBlock: Module {
    @ModuleInfo var blocks: [Conv1d]
    let scaleCount: Int

    init(channels: Int, scale: Int = 8, kernelSize: Int = 3, dilation: Int = 1) {
        let width = channels / scale
        self.scaleCount = scale
        let pad = ((kernelSize - 1) * dilation) / 2
        self._blocks.wrappedValue = (0..<(scale - 1)).map { _ in
            Conv1d(inputChannels: width, outputChannels: width,
                   kernelSize: kernelSize, padding: pad,
                   dilation: dilation, bias: true)
        }
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        // x: [B, T, C]
        let width = x.dim(2) / scaleCount
        var outputs: [MLXArray] = []

        for i in 0..<scaleCount {
            let chunk = x[0..., 0..., (i * width)..<((i + 1) * width)]
            if i == 0 {
                outputs.append(chunk)
            } else {
                let input = i == 1 ? chunk : chunk + outputs[i - 1]
                // Each sub-block is a TimeDelayNetBlock (Conv1d + ReLU)
                outputs.append(relu(blocks[i - 1](input)))
            }
        }

        return concatenated(outputs, axis: 2)
    }
}

// MARK: - ECAPA-TDNN SE-Res2Net Block

class ECAPABlock: Module {
    @ModuleInfo var tdnn1: Conv1d
    @ModuleInfo var res2netBlock: Res2NetBlock
    @ModuleInfo var tdnn2: Conv1d
    @ModuleInfo var seBlock: SEBlock

    init(channels: Int, kernelSize: Int = 3, dilation: Int = 1) {
        self._tdnn1.wrappedValue = Conv1d(
            inputChannels: channels, outputChannels: channels,
            kernelSize: 1, bias: true)
        self._res2netBlock.wrappedValue = Res2NetBlock(
            channels: channels, scale: 8, kernelSize: kernelSize, dilation: dilation)
        self._tdnn2.wrappedValue = Conv1d(
            inputChannels: channels, outputChannels: channels,
            kernelSize: 1, bias: true)
        self._seBlock.wrappedValue = SEBlock(channels: channels, bottleneck: 128)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let residual = x
        // tdnn1 and tdnn2 are TimeDelayNetBlocks (Conv1d + ReLU) in Python
        var h = relu(tdnn1(x))
        h = res2netBlock(h)
        h = relu(tdnn2(h))
        h = seBlock(h)
        return h + residual
    }
}

// MARK: - Attentive Statistics Pooling

/// Attentive statistics pooling matching Python's implementation.
/// Internally computes global mean/std, concatenates [x, mean, std] for attention context,
/// then uses attention weights to compute weighted mean/std statistics.
class AttentiveStatisticsPooling: Module {
    @ModuleInfo var tdnn: Conv1d   // attention: channels*3 → attention_channels
    @ModuleInfo var conv: Conv1d   // attention_channels → channels

    init(channels: Int, attention: Int = 128) {
        // tdnn takes [x, global_mean, global_std] concatenated = 3*channels
        self._tdnn.wrappedValue = Conv1d(
            inputChannels: channels * 3, outputChannels: attention,
            kernelSize: 1, bias: true)
        // conv projects back to channels (NOT channels*3)
        self._conv.wrappedValue = Conv1d(
            inputChannels: attention, outputChannels: channels,
            kernelSize: 1, bias: true)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        // x: [B, T, C] where C = 1536 (concatenated block outputs after MFA)

        // Compute global mean and std over time
        let globalMean = x.mean(axis: 1, keepDims: true)  // [B, 1, C]
        let globalVar = ((x - globalMean) * (x - globalMean)).mean(axis: 1, keepDims: true)
        let globalStd = sqrt(clip(globalVar, min: 1e-12))  // [B, 1, C]

        // Expand to time dimension
        let meanExpanded = broadcast(globalMean, to: x.shape)  // [B, T, C]
        let stdExpanded = broadcast(globalStd, to: x.shape)    // [B, T, C]

        // Concatenate [x, mean, std] for attention context: [B, T, 3C]
        let attnInput = concatenated([x, meanExpanded, stdExpanded], axis: 2)

        // Compute attention weights: [B, T, 3C] → [B, T, C]
        let alpha = softmax(conv(tanh(tdnn(attnInput))), axis: 1)  // softmax over T

        // Weighted statistics
        let weightedMean = (alpha * x).sum(axis: 1)  // [B, C]
        let weightedVar = (alpha * (x - weightedMean.expandedDimensions(axis: 1)) * (x - weightedMean.expandedDimensions(axis: 1))).sum(axis: 1)
        let weightedStd = sqrt(clip(weightedVar, min: 1e-12))  // [B, C]

        // Concatenate mean and std: [B, 2C]
        return concatenated([weightedMean, weightedStd], axis: 1)
    }
}

// MARK: - Multi-Feature Aggregation (TimeDelayNetBlock: Conv1d + ReLU)

class MFA: Module {
    @ModuleInfo var conv: Conv1d

    init(channels: Int) {
        self._conv.wrappedValue = Conv1d(
            inputChannels: channels, outputChannels: channels,
            kernelSize: 1, bias: true)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        relu(conv(x))
    }
}

// MARK: - ECAPA-TDNN Speaker Encoder

/// ECAPA-TDNN speaker encoder for extracting 1024-dim speaker embeddings.
/// Used for voice cloning in Qwen3-TTS Base model.
///
/// Architecture: TDNN(128→512) → 3x SE-Res2Net blocks(512) → cat(1536) → MFA(1536) → ASP → FC(3072→1024)
/// Input: 128-bin mel spectrogram (24kHz, n_fft=1024, hop=256)
/// Output: 1024-dim speaker embedding
public class SpeakerEncoder: Module {

    @ModuleInfo(key: "blocks") var initialConv: Conv1d
    @ModuleInfo var block1: ECAPABlock
    @ModuleInfo var block2: ECAPABlock
    @ModuleInfo var block3: ECAPABlock
    @ModuleInfo var mfa: MFA
    @ModuleInfo var asp: AttentiveStatisticsPooling
    @ModuleInfo var fc: Conv1d

    /// - Parameter embeddingDim: speaker-embedding output dimension. This equals
    ///   the model hidden size — 1024 for the 0.6B, **2048 for the 1.7B**. The
    ///   1.7B's speaker-encoder `fc` is `3072 → 2048` (the 0.6B's is `3072 → 1024`),
    ///   so hardcoding 1024 crashes ICL cloning on the 1.7B. The downstream ICL
    ///   prefill reshapes the embedding to `[1, 1, hiddenSize]`, so this must match.
    public init(embeddingDim: Int = 1024) {
        // Initial TDNN: mel(128) → 512 channels, kernel=5
        self._initialConv.wrappedValue = Conv1d(
            inputChannels: 128, outputChannels: 512,
            kernelSize: 5, padding: 2, bias: true)

        // 3 SE-Res2Net blocks with increasing dilation
        self._block1.wrappedValue = ECAPABlock(channels: 512, kernelSize: 3, dilation: 2)
        self._block2.wrappedValue = ECAPABlock(channels: 512, kernelSize: 3, dilation: 3)
        self._block3.wrappedValue = ECAPABlock(channels: 512, kernelSize: 3, dilation: 4)

        // Multi-feature aggregation: cat of 3 block outputs (1536) → 1536
        self._mfa.wrappedValue = MFA(channels: 1536)

        // Attentive statistics pooling: 1536 channels
        self._asp.wrappedValue = AttentiveStatisticsPooling(channels: 1536, attention: 128)

        // Final projection: 3072 (1536*2 from ASP mean+std) → embeddingDim
        // (1024 for 0.6B, 2048 for 1.7B).
        self._fc.wrappedValue = Conv1d(
            inputChannels: 3072, outputChannels: embeddingDim,
            kernelSize: 1, bias: true)

        super.init()
    }

    /// Extract speaker embedding from mel spectrogram
    /// - Parameter mels: [B, T, 128] mel spectrogram
    /// - Returns: [B, 1024] speaker embedding
    public func callAsFunction(_ mels: MLXArray) -> MLXArray {
        let alignedMels = mels.dtype == initialConv.weight.dtype ? mels : mels.asType(initialConv.weight.dtype)
        // Initial TDNN (Conv1d + ReLU)
        let h0 = relu(initialConv(alignedMels))  // [B, T, 512]

        // 3 SE-Res2Net blocks
        let out1 = block1(h0)
        let out2 = block2(out1)
        let out3 = block3(out2)

        // Concatenate block outputs (skip initial conv)
        var h = concatenated([out1, out2, out3], axis: 2)  // [B, T, 1536]

        // Multi-feature aggregation (Conv1d + ReLU)
        h = mfa(h)  // [B, T, 1536]

        // Attentive statistics pooling → [B, 3072]
        h = asp(h)

        // Final projection → [B, 1024]
        h = h.expandedDimensions(axis: 1)  // [B, 1, 3072] for Conv1d
        h = fc(h)  // [B, 1, 1024]
        h = h.squeezed(axis: 1)  // [B, 1024]

        return h
    }
}

// MARK: - Mel Spectrogram for Speaker Encoder

/// Compute 128-bin Slaney log-mel spectrogram matching Qwen3-TTS's Python `mel_spectrogram()`.
/// Parameters: n_fft=1024, hop=256, win=1024, fmin=0, fmax=12000, 24kHz, librosa norm='slaney'.
public enum SpeakerMel {

    public static func compute(audio: [Float], sampleRate: Int = 24000) -> MLXArray {
        var samples = audio
        if sampleRate != 24000 {
            samples = AudioFileLoader.resample(samples, from: sampleRate, to: 24000)
        }
        let minSamples = 513  // reflectPad1D(pad: 512) requires count > 512
        if samples.count < minSamples {
            samples.append(contentsOf: repeatElement(Float(0), count: minSamples - samples.count))
        }

        let config = SlaneyMelConfig(
            sampleRate: 24000,
            nFft: 1024,
            hop: 256,
            win: 1024,
            nMels: 128,
            fmin: 0,
            fmax: 12000,
            power: 1.0,
            logMel: true,
            logFloor: 1e-5,
            centerPad: true,
            periodicHann: true
        )
        let logMel = SlaneyMel.melSpec(samples: samples, config: config)  // [T, 128]
        return logMel.expandedDimensions(axis: 0)  // [1, T, 128]
    }
}
