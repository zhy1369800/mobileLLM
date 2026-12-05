// SPDX-License-Identifier: Apache-2.0

#if canImport(CoreML)
import CoreML
import Foundation
import TTSAudioCommon

/// CAM++ speaker embedding model running on CoreML / Apple Neural Engine.
///
/// Produces 192-dim speaker embeddings for CosyVoice3 zero-shot voice cloning.
public final class CamPlusPlusSpeaker {
    public static let embeddingDim = 192

    private let model: MLModel
    private let melExtractor: CamPlusPlusMelExtractor

    init(model: MLModel) {
        self.model = model
        self.melExtractor = CamPlusPlusMelExtractor()
    }

    /// Loads a locally cached `CamPlusPlus.mlmodelc` CoreML bundle.
    public static func fromLocal(modelURL: URL) throws -> CamPlusPlusSpeaker {
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw AudioModelError.modelLoadFailed(
                modelId: "campp-coreml",
                reason: "CoreML model not found at \(modelURL.path)"
            )
        }

        let mlConfig = MLModelConfiguration()
        mlConfig.computeUnits = .cpuAndNeuralEngine

        let mlModel: MLModel
        do {
            mlModel = try MLModel(contentsOf: modelURL, configuration: mlConfig)
        } catch {
            throw AudioModelError.modelLoadFailed(
                modelId: "campp-coreml",
                reason: "Failed to load CoreML model: \(error.localizedDescription)"
            )
        }
        return CamPlusPlusSpeaker(model: mlModel)
    }

    /// Extracts a 192-dim unnormalized speaker embedding (`Flow` L2-normalizes internally).
    public func embed(audio: [Float], sampleRate: Int = 16_000) throws -> [Float] {
        let samples = sampleRate == 16_000
            ? audio
            : AudioFileLoader.resample(audio, from: sampleRate, to: 16_000)

        guard samples.count >= 1_600 else {
            throw CosyVoiceTTSError.invalidInput(
                "Audio too short for speaker embedding (\(samples.count) samples, need >= 1600)"
            )
        }

        let (melSpec, nFrames) = melExtractor.extractRaw(samples)
        guard nFrames >= 10 else {
            throw CosyVoiceTTSError.invalidInput(
                "Too few mel frames for speaker embedding (\(nFrames), need >= 10)"
            )
        }

        let targetFrames = 500
        let melArray = try MLMultiArray(
            shape: [1, targetFrames as NSNumber, 80],
            dataType: .float16
        )

        #if arch(arm64)
        let melPtr = melArray.dataPointer.assumingMemoryBound(to: Float16.self)
        let frameStride = melArray.strides[1].intValue
        let binStride = melArray.strides[2].intValue
        if nFrames >= targetFrames {
            let offset = (nFrames - targetFrames) / 2
            for frame in 0..<targetFrames {
                let dstBase = frame * frameStride
                let srcBase = (offset + frame) * 80
                for bin in 0..<80 {
                    melPtr[dstBase + bin * binStride] = Float16(melSpec[srcBase + bin])
                }
            }
        } else {
            for frame in 0..<targetFrames {
                let dstBase = frame * frameStride
                let srcBase = (frame % nFrames) * 80
                for bin in 0..<80 {
                    melPtr[dstBase + bin * binStride] = Float16(melSpec[srcBase + bin])
                }
            }
        }
        #else
        if nFrames >= targetFrames {
            let offset = (nFrames - targetFrames) / 2
            for frame in 0..<targetFrames {
                for bin in 0..<80 {
                    melArray[[0, frame as NSNumber, bin as NSNumber]] = NSNumber(value: melSpec[(offset + frame) * 80 + bin])
                }
            }
        } else {
            for frame in 0..<targetFrames {
                let srcFrame = frame % nFrames
                for bin in 0..<80 {
                    melArray[[0, frame as NSNumber, bin as NSNumber]] = NSNumber(value: melSpec[srcFrame * 80 + bin])
                }
            }
        }
        #endif

        let input = try MLDictionaryFeatureProvider(dictionary: [
            "mel_features": MLFeatureValue(multiArray: melArray),
        ])

        let result = try model.prediction(from: input)
        guard let embArray = result.featureValue(for: "embedding")?.multiArrayValue else {
            throw CosyVoiceTTSError.generationFailed("Missing 'embedding' output from CAM++ model")
        }
        let lastDim = embArray.shape.last?.intValue ?? embArray.count
        guard lastDim >= Self.embeddingDim, embArray.count >= Self.embeddingDim else {
            throw CosyVoiceTTSError.generationFailed("Unexpected CAM++ embedding shape: \(embArray.shape)")
        }

        let embStride = max(1, embArray.strides.last?.intValue ?? 1)
        var embedding = [Float](repeating: 0, count: Self.embeddingDim)
        switch embArray.dataType {
        case .float16:
            #if arch(arm64)
            let embPtr = embArray.dataPointer.assumingMemoryBound(to: Float16.self)
            for i in 0..<Self.embeddingDim {
                let value = Float(embPtr[i * embStride])
                embedding[i] = value.isFinite ? value : 0
            }
            #else
            for i in 0..<Self.embeddingDim {
                let value = embArray[i].floatValue
                embedding[i] = value.isFinite ? value : 0
            }
            #endif
        case .float32:
            let embPtr = embArray.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<Self.embeddingDim {
                let value = embPtr[i * embStride]
                embedding[i] = value.isFinite ? value : 0
            }
        default:
            for i in 0..<Self.embeddingDim {
                let value = embArray[i].floatValue
                embedding[i] = value.isFinite ? value : 0
            }
        }

        return embedding
    }
}
#endif
