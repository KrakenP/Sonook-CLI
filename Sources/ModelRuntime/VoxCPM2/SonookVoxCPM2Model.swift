// Derived from Neywa-Labs/mlx-audio-swift (MIT License) and OpenBMB/VoxCPM voxcpm2.py (Apache-2.0).
// Adds official VoxCPM2 Ultimate Cloning (ref_continuation), CFM diffusion temperature & CFG controls,
// reusable encoded reference-feature caching, and complete RoPE weight key mapping.

import Foundation
@preconcurrency import MLX
@preconcurrency import MLXAudioCore
import MLXAudioTTS
import MLXNN
import Tokenizers

// MARK: - Scalar Quantization

final class SVoxScalarQuantizationLayer: Module {
    let scale: Int
    @ModuleInfo(key: "in_proj") var inProj: Linear
    @ModuleInfo(key: "out_proj") var outProj: Linear

    init(inDim: Int, outDim: Int, latentDim: Int = 64, scale: Int = 9) {
        self.scale = scale
        self._inProj.wrappedValue = Linear(inDim, latentDim)
        self._outProj.wrappedValue = Linear(latentDim, outDim)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        var h = inProj(x)
        h = MLX.tanh(h)
        h = MLX.round(h * Float(scale)) / Float(scale)
        return outProj(h)
    }
}

// MARK: - Encoded Reference Cache

struct SonookVoxCPM2EncodedReference: @unchecked Sendable {
    /// Right-padded VAE latent patches for isolated `[103, ref_feat, 104]` timbre channel.
    let refFeat: MLXArray
    /// Left-padded VAE latent patches for continuation suffix in `ref_continuation` (Ultimate Cloning).
    let promptFeat: MLXArray
}

// MARK: - Sonook VoxCPM2 Model

final class SonookVoxCPM2Model: Module, @unchecked Sendable {
    let config: VoxCPM2Configuration
    let patchSize: Int
    let featDim: Int

    @ModuleInfo(key: "base_lm") var baseLM: SVoxMiniCPMModel
    @ModuleInfo(key: "residual_lm") var residualLM: SVoxMiniCPMModel
    @ModuleInfo(key: "feat_encoder") var featEncoder: SVoxCPMLocEnc
    @ModuleInfo(key: "feat_decoder") var featDecoder: SVoxUnifiedCFM

    @ModuleInfo(key: "fsq_layer") var fsqLayer: SVoxScalarQuantizationLayer
    @ModuleInfo(key: "enc_to_lm_proj") var encToLmProj: Linear
    @ModuleInfo(key: "lm_to_dit_proj") var lmToDitProj: Linear
    @ModuleInfo(key: "res_to_dit_proj") var resToDitProj: Linear
    @ModuleInfo(key: "fusion_concat_proj") var fusionConcatProj: Linear

    @ModuleInfo(key: "stop_proj") var stopProj: Linear
    @ModuleInfo(key: "stop_head") var stopHead: Linear

    @ModuleInfo(key: "audio_vae") var audioVAE: SVoxAudioVAE

    let tokenizer: Tokenizers.Tokenizer?

    let audioStartToken: Int32 = 101
    let audioEndToken: Int32 = 102
    let refAudioStartToken: Int32 = 103
    let refAudioEndToken: Int32 = 104

    var sampleRate: Int { config.audioVaeConfig.outSampleRate }

    init(_ config: VoxCPM2Configuration, tokenizer: Tokenizers.Tokenizer? = nil) {
        self.config = config
        self.tokenizer = tokenizer
        self.patchSize = config.patchSize
        self.featDim = config.featDim

        let lmConfig = config.lmConfig
        self._baseLM.wrappedValue = SVoxMiniCPMModel(lmConfig)

        var resConfig = lmConfig
        resConfig.numHiddenLayers = config.residualLmNumLayers
        resConfig.vocabSize = 0
        resConfig.noRope = config.residualLmNoRope
        self._residualLM.wrappedValue = SVoxMiniCPMModel(resConfig)

        var encConfig = lmConfig
        encConfig.hiddenSize = config.encoderConfig.hiddenDim
        encConfig.intermediateSize = config.encoderConfig.ffnDim
        encConfig.numAttentionHeads = config.encoderConfig.numHeads
        encConfig.numHiddenLayers = config.encoderConfig.numLayers
        encConfig.kvChannels = config.encoderConfig.kvChannels
        encConfig.vocabSize = 0
        self._featEncoder.wrappedValue = SVoxCPMLocEnc(encConfig, inputDim: config.featDim)

        var ditConfig = lmConfig
        ditConfig.hiddenSize = config.ditConfig.hiddenDim
        ditConfig.intermediateSize = config.ditConfig.ffnDim
        ditConfig.numAttentionHeads = config.ditConfig.numHeads
        ditConfig.numHiddenLayers = config.ditConfig.numLayers
        ditConfig.kvChannels = config.ditConfig.kvChannels
        ditConfig.vocabSize = 0

        let estimator = SVoxCPMLocDiT(ditConfig, inChannels: config.featDim)
        self._featDecoder.wrappedValue = SVoxUnifiedCFM(
            inChannels: config.featDim,
            cfmParams: config.ditConfig.cfmConfig,
            estimator: estimator,
            meanMode: config.ditConfig.ditMeanMode
        )

        self._fsqLayer.wrappedValue = SVoxScalarQuantizationLayer(
            inDim: lmConfig.hiddenSize,
            outDim: lmConfig.hiddenSize,
            latentDim: config.scalarQuantizationLatentDim,
            scale: config.scalarQuantizationScale
        )

        self._encToLmProj.wrappedValue = Linear(config.encoderConfig.hiddenDim, lmConfig.hiddenSize)
        self._lmToDitProj.wrappedValue = Linear(lmConfig.hiddenSize, config.ditConfig.hiddenDim)
        self._resToDitProj.wrappedValue = Linear(lmConfig.hiddenSize, config.ditConfig.hiddenDim)
        self._fusionConcatProj.wrappedValue = Linear(lmConfig.hiddenSize * 2, lmConfig.hiddenSize)

        self._stopProj.wrappedValue = Linear(lmConfig.hiddenSize, lmConfig.hiddenSize)
        self._stopHead.wrappedValue = Linear(lmConfig.hiddenSize, 2, bias: false)

        self._audioVAE.wrappedValue = SVoxAudioVAE(config.audioVaeConfig)
        super.init()
    }

    // MARK: - Reference Audio Encoding (Cacheable)

    func encodeReferenceAudio(_ audio: MLXArray) throws -> SonookVoxCPM2EncodedReference {
        let trimmed = Self.trimEdgeSilence(audio, sampleRate: sampleRate)
        let refFeat = try encodeWav(trimmed, padLeft: false)
        let promptFeat = try encodeWav(trimmed, padLeft: true)
        eval(refFeat, promptFeat)
        return SonookVoxCPM2EncodedReference(refFeat: refFeat, promptFeat: promptFeat)
    }

    /// Trims excessive leading/trailing dead silence from reference audio while keeping a small natural margin
    /// so continuation mode (`promptFeat`) does not start generation from trailing silence.
    private static func trimEdgeSilence(_ audio: MLXArray, sampleRate: Int) -> MLXArray {
        let flat = audio.ndim == 1 ? audio : audio.flattened()
        let samples = flat.asArray(Float.self)
        guard samples.count > sampleRate / 2 else { return flat }
        let threshold: Float = 0.008
        let margin = max(1, sampleRate / 20) // 50 ms natural edge margin
        var first = 0
        while first < samples.count && abs(samples[first]) < threshold { first += 1 }
        var last = samples.count - 1
        while last > first && abs(samples[last]) < threshold { last -= 1 }
        guard last > first + sampleRate / 4 else { return flat }
        let start = max(0, first - margin)
        let end = min(samples.count, last + margin + 1)
        return MLXArray(Array(samples[start..<end]))
    }

    func encodeWav(_ audio: MLXArray, padLeft: Bool) throws -> MLXArray {
        var inp = audio
        let outRate = sampleRate
        let encRate = audioVAE.encodeSampleRate
        if outRate != encRate {
            let flat = inp.ndim == 1 ? inp : inp.flattened()
            let samples = flat.asArray(Float.self)
            let resampled = try resampleAudio(samples, from: outRate, to: encRate)
            inp = MLXArray(resampled)
        }

        if inp.ndim == 1 {
            inp = inp.expandedDimensions(axes: [0, 1]) // (1, 1, T)
        } else if inp.ndim == 2 {
            inp = inp.expandedDimensions(axis: 1) // (B, 1, T)
        }

        let patchLen = patchSize * audioVAE.chunkSize
        let length = inp.dim(-1)
        let remainder = length % patchLen
        if remainder != 0 {
            let padSize = patchLen - remainder
            let padTuple = padLeft ? (padSize, 0) : (0, padSize)
            inp = MLX.padded(inp, widths: [IntOrPair((0, 0)), IntOrPair((0, 0)), IntOrPair(padTuple)])
        }

        let channelLast = inp.transposed(0, 2, 1) // (B, T, 1)
        let feat = audioVAE.encode(channelLast, sampleRate: audioVAE.encodeSampleRate)
        let squeezed = feat.squeezed(axis: 0) // (T', D)
        let tPrime = squeezed.dim(0)
        let numPatches = tPrime / patchSize
        let trimmed = squeezed[..<(numPatches * patchSize)]
        return trimmed.reshaped(numPatches, patchSize, -1)
    }

    private func makeRefPrefix(_ refFeat: MLXArray) -> (MLXArray, MLXArray, MLXArray, MLXArray) {
        let refLen = refFeat.dim(0)
        let z1 = MLXArray.zeros([1, patchSize, featDim])

        let tokens = MLX.concatenated([
            MLXArray([refAudioStartToken]),
            MLXArray.zeros([refLen]).asType(.int32),
            MLXArray([refAudioEndToken]),
        ])
        let feats = MLX.concatenated([z1, refFeat, z1], axis: 0)
        let tMask = MLX.concatenated([
            MLXArray([Float(1)]),
            MLXArray.zeros([refLen]),
            MLXArray([Float(1)]),
        ])
        let aMask = MLX.concatenated([
            MLXArray([Float(0)]),
            MLXArray.ones([refLen]),
            MLXArray([Float(0)]),
        ])
        return (tokens, feats, tMask, aMask)
    }

    // MARK: - Tokenization

    func tokenize(_ text: String) throws -> [Int] {
        guard let tokenizer else {
            throw AudioGenerationError.modelNotInitialized("Tokenizer not loaded")
        }
        var ids = tokenizer.encode(text: text).map { Int($0) }
        if let first = ids.first, first == (tokenizer.bosTokenId ?? -1) {
            ids.removeFirst()
        }
        if let last = ids.last, last == (tokenizer.eosTokenId ?? -1) {
            ids.removeLast()
        }
        return ids.flatMap { Self.singleCharacterChineseIDs(for: $0, tokenizer: tokenizer) }
    }

    private static func singleCharacterChineseIDs(for id: Int, tokenizer: Tokenizers.Tokenizer) -> [Int] {
        guard let token = tokenizer.convertIdToToken(id) else { return [id] }
        let word = token.replacingOccurrences(of: "▁", with: "")
        let characters = word.unicodeScalars.map { String($0) }
        guard characters.count >= 2,
              word.unicodeScalars.allSatisfy({ (0x4E00 ... 0x9FFF).contains($0.value) }),
              Self.vocabularyID(of: word, tokenizer: tokenizer) != nil
        else { return [id] }
        let ids = characters.compactMap { Self.vocabularyID(of: $0, tokenizer: tokenizer) }
        return ids.count == characters.count ? ids : [id]
    }

    private static func vocabularyID(of token: String, tokenizer: Tokenizers.Tokenizer) -> Int? {
        guard let id = tokenizer.convertTokenToId(token), id != tokenizer.unknownTokenId else { return nil }
        return id
    }

    // MARK: - Generation

    func generate(
        text: String,
        encodedReference: SonookVoxCPM2EncodedReference?,
        refText: String?,
        maxTokens: Int?,
        temperature: Float,
        cfgValue: Float? = nil,
        inferenceTimesteps: Int? = nil
    ) async throws -> MLXArray {
        let resolvedMaxTokens = maxTokens ?? config.maxLength
        let minTokens = 2
        let resolvedTimesteps = inferenceTimesteps ?? config.inferenceTimesteps
        let resolvedCFG = cfgValue ?? config.cfgScale
        let scaleEmb = Float(config.lmConfig.useMup ? config.lmConfig.scaleEmb : 1)
        let latentDim = audioVAE.latentDim

        let trimmedRefText = refText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let useContinuation = (encodedReference != nil) && (trimmedRefText != nil && !trimmedRefText!.isEmpty)

        let textToken: MLXArray
        let audioFeat: MLXArray
        let textMask: MLXArray
        let audioMask: MLXArray
        let contextLen: Int

        if let encodedReference, useContinuation, let promptText = trimmedRefText {
            // Official VoxCPM2 Ultimate Cloning (`ref_continuation`):
            // [ref_start, ref_feat, ref_end] + tokenize(promptText + targetText) + [audio_start] + prompt_feat
            let textIds = try tokenize(promptText + text)
            let tokenArray = MLXArray((textIds + [Int(audioStartToken)]).map { Int32($0) })
            let textLength = tokenArray.dim(0)

            let (refTokens, refFeats, refTMask, refAMask) = makeRefPrefix(encodedReference.refFeat)
            let promptFeat = encodedReference.promptFeat
            let promptLen = promptFeat.dim(0)

            let promptPadToken = MLXArray.zeros([promptLen]).asType(.int32)
            let textPadFeat = MLXArray.zeros([textLength, patchSize, latentDim])

            textToken = MLX.concatenated([refTokens, tokenArray, promptPadToken])
            audioFeat = MLX.concatenated([refFeats, textPadFeat, promptFeat], axis: 0)
            textMask = MLX.concatenated([
                refTMask,
                MLXArray.ones([textLength]),
                MLXArray.zeros([promptLen]),
            ])
            audioMask = MLX.concatenated([
                refAMask,
                MLXArray.zeros([textLength]),
                MLXArray.ones([promptLen]),
            ])
            contextLen = min(3, promptLen)
        } else if let encodedReference {
            // Isolated reference cloning mode (no transcript continuation)
            let textIds = try tokenize(text)
            let tokenArray = MLXArray((textIds + [Int(audioStartToken)]).map { Int32($0) })
            let textLength = tokenArray.dim(0)

            let (refTokens, refFeats, refTMask, refAMask) = makeRefPrefix(encodedReference.refFeat)
            let textPadFeat = MLXArray.zeros([textLength, patchSize, latentDim])

            textToken = MLX.concatenated([refTokens, tokenArray])
            audioFeat = MLX.concatenated([refFeats, textPadFeat], axis: 0)
            textMask = MLX.concatenated([refTMask, MLXArray.ones([textLength])])
            audioMask = MLX.concatenated([refAMask, MLXArray.zeros([textLength])])
            contextLen = 0
        } else {
            // Zero-shot / Voice Design mode
            let textIds = try tokenize(text)
            let tokenArray = MLXArray((textIds + [Int(audioStartToken)]).map { Int32($0) })
            let textLength = tokenArray.dim(0)

            textToken = tokenArray
            audioFeat = MLXArray.zeros([textLength, patchSize, latentDim])
            textMask = MLXArray.ones([textLength])
            audioMask = MLXArray.zeros([textLength])
            contextLen = 0
        }

        let bTextToken = textToken.expandedDimensions(axis: 0)
        let bAudioFeat = audioFeat.expandedDimensions(axis: 0)

        let textEmbed = baseLM.embedTokens!(bTextToken) * scaleEmb
        let dtype = textEmbed.dtype
        let bTextMask = textMask.expandedDimensions(axis: 0).asType(dtype)
        let bAudioMask = audioMask.expandedDimensions(axis: 0).asType(dtype)
        let bAudioFeatTyped = bAudioFeat.asType(dtype)

        var featEmbed = featEncoder(bAudioFeatTyped)
        featEmbed = encToLmProj(featEmbed)

        let combinedEmbed = bTextMask[0..., 0..., .newAxis] * textEmbed
            + bAudioMask[0..., 0..., .newAxis] * featEmbed

        var prefixFeatCond = bAudioFeatTyped[0..., -1, 0..., 0...] // (1, P, D)

        // Initial forward pass
        var (encOutputs, lmCache) = baseLM(inputsEmbeds: combinedEmbed)
        encOutputs = fsqLayer(encOutputs) * bAudioMask[0..., 0..., .newAxis]
            + encOutputs * bTextMask[0..., 0..., .newAxis]
        var lmHidden = encOutputs[0..., -1, 0...]

        let residualInput = fusionConcatProj(
            MLX.concatenated([encOutputs, bAudioMask[0..., 0..., .newAxis] * featEmbed], axis: -1)
        )
        var (residualOutputs, resCache) = residualLM(inputsEmbeds: residualInput)
        var residualHidden = residualOutputs[0..., -1, 0...]

        var predFeatSeq: [MLXArray] = []
        predFeatSeq.reserveCapacity(resolvedMaxTokens + contextLen)
        if contextLen > 0, let encodedReference {
            let promptLen = encodedReference.promptFeat.dim(0)
            let startIdx = promptLen - contextLen
            for idx in startIdx ..< promptLen {
                let patch = encodedReference.promptFeat[idx].asType(dtype)
                    .expandedDimensions(axes: [0, 1]) // (1, 1, P, D)
                predFeatSeq.append(patch)
            }
        }

        var generatedPatchCount = 0
        for i in 0 ..< resolvedMaxTokens {
            try Task.checkCancellation()

            let ditH1 = lmToDitProj(lmHidden)
            let ditH2 = resToDitProj(residualHidden)
            let ditH = MLX.concatenated([ditH1, ditH2], axis: -1)
            let condIn = prefixFeatCond.transposed(0, 2, 1) // (B, D, P)

            var predFeat = featDecoder.sample(
                mu: ditH,
                nTimesteps: resolvedTimesteps,
                patchSize: patchSize,
                cond: condIn,
                temperature: temperature,
                cfgValue: resolvedCFG
            )
            predFeat = predFeat.transposed(0, 2, 1) // (B, P, D)

            predFeatSeq.append(predFeat[0..., .newAxis, 0..., 0...])
            generatedPatchCount += 1

            let currEmbed = featEncoder(predFeat[0..., .newAxis, 0..., 0...].asType(dtype))
            let currEmbedProj = encToLmProj(currEmbed)

            let stopLogits = stopHead(silu(stopProj(lmHidden)))
            let stopFlag = MLX.argMax(stopLogits, axis: -1).item(Int.self)
            if i > minTokens && stopFlag == 1 {
                break
            }

            let newLmOut: MLXArray
            (newLmOut, lmCache) = baseLM(inputsEmbeds: currEmbedProj, cache: lmCache)
            lmHidden = fsqLayer(newLmOut[0..., -1, 0...])

            let currResInput = fusionConcatProj(
                MLX.concatenated([lmHidden[0..., .newAxis, 0...], currEmbedProj], axis: -1)
            )
            let newResOut: MLXArray
            (newResOut, resCache) = residualLM(inputsEmbeds: currResInput, cache: resCache)
            residualHidden = newResOut[0..., -1, 0...]

            prefixFeatCond = predFeat
            eval(lmHidden, residualHidden, predFeat)
        }

        guard generatedPatchCount > 0 else {
            throw AudioGenerationError.invalidInput("Model generated no audio patches")
        }

        let allFeats = MLX.concatenated(predFeatSeq, axis: 1) // (B, Total, P, D)
        let batch = allFeats.dim(0)
        let allFeatsFlat = allFeats.reshaped(batch, -1, featDim)

        var audio = audioVAE.decode(allFeatsFlat).flattened()
        if contextLen > 0 {
            let trimSamples = patchSize * audioVAE.decodeChunkSize * contextLen
            if audio.dim(0) > trimSamples {
                audio = audio[trimSamples...]
            }
        }
        eval(audio)
        return audio
    }

    // MARK: - Weight Sanitization & Loading

    func sanitize(weights: [String: MLXArray]) -> [String: MLXArray] {
        var vaeWeights = [String: MLXArray]()
        var otherWeights = [String: MLXArray]()

        for (key, value) in weights {
            if key.hasPrefix("audio_vae.") {
                vaeWeights[String(key.dropFirst("audio_vae.".count))] = value
            } else {
                otherWeights[key] = value
            }
        }

        if !vaeWeights.isEmpty {
            let sanitizedVAE = audioVAE.sanitize(weights: vaeWeights)
            for (key, value) in sanitizedVAE {
                otherWeights["audio_vae.\(key)"] = value
            }
        }

        if let srBounds = otherWeights.removeValue(forKey: "audio_vae.decoder.srBoundaries") {
            audioVAE.decoder.srBoundaries = srBounds
        }
        if let srBounds = otherWeights.removeValue(forKey: "audio_vae.decoder._sr_boundaries") {
            audioVAE.decoder.srBoundaries = srBounds
        }

        // Remap snake_case Python keys → camelCase Swift property names (including LongRoPE buffers)
        let keyMap: [String: String] = [
            "special_token": "specialToken",
            "inv_freq": "invFreq",
            "long_factor": "longFactor",
            "short_factor": "shortFactor",
        ]
        var result = [String: MLXArray]()
        for (key, value) in otherWeights {
            var mappedKey = key
            for (snake, camel) in keyMap {
                if mappedKey.hasSuffix(".\(snake)") {
                    mappedKey = String(mappedKey.dropLast(snake.count)) + camel
                } else if mappedKey == snake {
                    mappedKey = camel
                }
            }
            result[mappedKey] = value
        }

        let flatParams = parameters().flattened()
        for (key, value) in flatParams {
            if result[key] == nil && key.contains("rope") {
                result[key] = value
            }
        }

        return result
    }

    static func fromModelDirectory(_ modelDir: URL) async throws -> SonookVoxCPM2Model {
        let configURL = modelDir.appendingPathComponent("config.json")
        let config: VoxCPM2Configuration
        if FileManager.default.fileExists(atPath: configURL.path) {
            let configData = try Data(contentsOf: configURL)
            config = try JSONDecoder().decode(VoxCPM2Configuration.self, from: configData)
        } else {
            config = VoxCPM2Configuration()
        }

        let tokenizer: Tokenizers.Tokenizer?
        do {
            tokenizer = try await AutoTokenizer.from(modelFolder: modelDir)
        } catch {
            tokenizer = nil
        }

        let model = SonookVoxCPM2Model(config, tokenizer: tokenizer)
        let weights = try loadWeights(modelDir: modelDir)
        let sanitizedWeights = model.sanitize(weights: weights)

        if config.quantization != nil || config.perLayerQuantization != nil {
            quantize(model: model) { path, _ in
                guard sanitizedWeights["\(path).scales"] != nil else { return nil }
                if let perLayerQuant = config.perLayerQuantization,
                   let layerQuant = perLayerQuant.quantization(layer: path) {
                    return layerQuant.asTuple
                }
                return config.quantization?.asTuple
            }
        }

        try model.update(parameters: ModuleParameters.unflattened(sanitizedWeights), verify: [])
        eval(model)
        return model
    }

    private static func loadWeights(modelDir: URL) throws -> [String: MLXArray] {
        let singleURL = modelDir.appendingPathComponent("model.safetensors")
        if FileManager.default.fileExists(atPath: singleURL.path) {
            return try MLX.loadArrays(url: singleURL)
        }

        let files = try FileManager.default.contentsOfDirectory(at: modelDir, includingPropertiesForKeys: nil)
        let safetensorFiles = files
            .filter { $0.pathExtension == "safetensors" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        guard !safetensorFiles.isEmpty else {
            throw AudioGenerationError.modelNotInitialized("No .safetensors files found in \(modelDir.path)")
        }

        var allWeights = [String: MLXArray]()
        for file in safetensorFiles {
            let shard = try MLX.loadArrays(url: file)
            for (key, value) in shard {
                allWeights[key] = value
            }
        }
        return allWeights
    }
}
