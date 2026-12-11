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
    let refFeatEmbed: MLXArray
    /// Left-padded VAE latent patches for continuation suffix in `ref_continuation` (Ultimate Cloning).
    let promptFeat: MLXArray
    let promptFeatEmbed: MLXArray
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
        // Quantized embeddings store integer weights but return floating-point activations.
        let dtype = baseLM.embedTokens!(MLXArray([audioStartToken])).dtype
        // Patches attend only within themselves. Batch both padding directions through the
        // same prefill GEMMs, then retain the two independently addressable token sequences.
        let features = MLX.concatenated([refFeat, promptFeat], axis: 0)
        let embeddings = encToLmProj(featEncoder(features[.newAxis].asType(dtype)))
        let refFeatEmbed = embeddings[0..., ..<refFeat.dim(0), 0...]
        let promptFeatEmbed = embeddings[0..., refFeat.dim(0)..., 0...]
        eval(refFeatEmbed, promptFeat, promptFeatEmbed)
        return SonookVoxCPM2EncodedReference(refFeatEmbed: refFeatEmbed, promptFeat: promptFeat,
                                             promptFeatEmbed: promptFeatEmbed)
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

    /// Local attention operates within each patch. Only audio positions contribute a feature
    /// embedding to either LM, so text and sentinel positions can be assembled directly.
    func prefillEmbeddings(
        textIDs: [Int], reference: SonookVoxCPM2EncodedReference?, continuation: Bool
    ) -> (combined: MLXArray, audio: MLXArray, audioMask: MLXArray) {
        let scale = Float(config.lmConfig.useMup ? config.lmConfig.scaleEmb : 1)
        var tokens = textIDs.map(Int32.init) + [audioStartToken]
        if reference != nil { tokens.insert(refAudioEndToken, at: 0) }
        let text = baseLM.embedTokens!(MLXArray(tokens)[.newAxis]) * scale
        var combined = [text]
        var audio = [MLXArray.zeros(like: text)]
        var masks = [MLXArray.zeros([1, text.dim(1), 1], dtype: text.dtype)]
        if let reference {
            let start = baseLM.embedTokens!(MLXArray([refAudioStartToken])[.newAxis]) * scale
            let ref = reference.refFeatEmbed
            combined.insert(contentsOf: [start, ref], at: 0)
            audio.insert(contentsOf: [MLXArray.zeros(like: start), ref], at: 0)
            masks.insert(contentsOf: [.zeros([1, 1, 1], dtype: text.dtype),
                                      .ones([1, ref.dim(1), 1], dtype: text.dtype)], at: 0)
            if continuation {
                let prompt = reference.promptFeatEmbed
                combined.append(prompt)
                audio.append(prompt)
                masks.append(.ones([1, prompt.dim(1), 1], dtype: text.dtype))
            }
        }
        return (MLX.concatenated(combined, axis: 1), MLX.concatenated(audio, axis: 1),
                MLX.concatenated(masks, axis: 1))
    }

    struct Line {
        let text: String
        let maxTokens: Int
    }

    func generate(
        lines: [Line], encodedReference: SonookVoxCPM2EncodedReference?, refText: String?,
        temperature: Float, cfgValue: Float?
    ) throws -> [MLXArray] {
        guard let maximum = lines.map(\.maxTokens).max(), lines.allSatisfy({ $0.maxTokens > 0 }) else {
            throw AudioGenerationError.invalidInput("VoxCPM2 requires a positive patch limit")
        }
        let transcript = refText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let continuation = encodedReference != nil && !transcript.isEmpty
        var prefills: [(base: [SVoxKVCache], residual: [SVoxKVCache], head: MLXArray, tail: MLXArray, featureType: DType)] = []
        for line in lines {
            try Task.checkCancellation()
            let text = continuation ? transcript + line.text : line.text
            let frames = prefillEmbeddings(textIDs: try tokenize(text), reference: encodedReference, continuation: continuation)
            let baseCache = baseLM.layers.map { _ in SVoxKVCache() }
            let residualCache = residualLM.layers.map { _ in SVoxKVCache() }
            var encoded = baseLM(inputsEmbeds: frames.combined, cache: baseCache)
            encoded = fsqLayer(encoded) * frames.audioMask + encoded * (1 - frames.audioMask)
            let residualInput = fusionConcatProj(concatenated([encoded, frames.audio], axis: -1))
            let residual = residualLM(inputsEmbeds: residualInput, cache: residualCache)
            prefills.append((baseCache, residualCache, encoded[0..., -1, 0...], residual[0..., -1, 0...], frames.audioMask.dtype))
        }

        let baseCache = baseLM.layers.indices.map { layer in SVoxKVCache.combining(prefills.map { $0.base[layer] }) }
        let residualCache = residualLM.layers.indices.map { layer in SVoxKVCache.combining(prefills.map { $0.residual[layer] }) }
        let padding = prefills.map { baseCache[0].offset - $0.base[0].offset }
        func attentionPadding(_ rows: [Int]) -> (offsets: [Int]?, bounds: MLXArray?) {
            let offsets = rows.map { padding[$0] }
            guard offsets.contains(where: { $0 > 0 }) else { return (nil, nil) }
            return (offsets, MLXArray(offsets.map(Int32.init)).reshaped(rows.count, 1, 1, 1))
        }
        var active = Array(lines.indices)
        var attention = attentionPadding(active)
        var hidden = concatenated(prefills.map(\.head), axis: 0)
        var residualHidden = concatenated(prefills.map(\.tail), axis: 0)
        var stop = argMax(stopHead(silu(stopProj(hidden))), axis: -1)
        let dtype = prefills[0].featureType
        // Prefill owns unpadded per-line KV tensors until the packed tensors have been materialized.
        prefills.removeAll()
        asyncEval(hidden, residualHidden, stop)

        let prompt = continuation ? encodedReference?.promptFeat : nil
        let contextCount = min(3, prompt?.dim(0) ?? 0)
        let initial = contextCount > 0 ? prompt![-1][.newAxis].asType(dtype)
            : MLXArray.zeros([1, patchSize, audioVAE.latentDim], dtype: dtype)
        var condition = broadcast(initial, to: [lines.count, patchSize, audioVAE.latentDim])
        var finished = Array(repeating: false, count: lines.count)
        var sequences = Array(repeating: [MLXArray](), count: lines.count)
        for step in 0..<maximum {
            try Task.checkCancellation()
            let mu = concatenated([lmToDitProj(hidden), resToDitProj(residualHidden)], axis: -1)
            // These requests share an explicit seed. Match the noise stream each
            // would draw in its own scalar synthesis.
            let noise = active.count > 1 ? broadcast(MLXRandom.normal([1, featDim, patchSize]),
                to: [active.count, featDim, patchSize]) : nil
            let prediction = featDecoder.sample(mu: mu, nTimesteps: config.inferenceTimesteps,
                patchSize: patchSize, cond: condition.transposed(0, 2, 1), temperature: temperature,
                cfgValue: cfgValue ?? config.cfgScale, initialNoise: noise).transposed(0, 2, 1)
            let flags = step > 2 ? stop.asArray(Int32.self) : []
            for (row, line) in active.enumerated() where !finished[line] {
                sequences[line].append(prediction[row..<(row + 1), .newAxis, 0..., 0...])
                finished[line] = step + 1 >= lines[line].maxTokens || (step > 2 && flags[row] == 1)
            }
            let remaining = active.indices.filter { !finished[active[$0]] }
            if remaining.isEmpty { break }
            // Repack when at least half the rows have stopped. Each continuing
            // line keeps its own KV history, original RoPE positions and noise stream.
            var current = prediction
            if remaining.count <= active.count / 2 {
                let indices = MLXArray(remaining.map(Int32.init))
                for cache in baseCache + residualCache { cache.retainBatchRows(indices) }
                current = prediction.take(indices, axis: 0)
                active = remaining.map { active[$0] }
                attention = attentionPadding(active)
            }

            let mask = attention.bounds.map { MLXArray(0..<(baseCache[0].offset + 1)).reshaped(1, 1, 1, -1) .>= $0 }
            let embedding = encToLmProj(featEncoder(current[0..., .newAxis, 0..., 0...].asType(dtype)))
            let base = baseLM(inputsEmbeds: embedding, mask: mask, cache: baseCache, leftPadding: attention.offsets)
            hidden = fsqLayer(base[0..., -1, 0...])
            stop = argMax(stopHead(silu(stopProj(hidden))), axis: -1)
            let residualInput = fusionConcatProj(concatenated([hidden[0..., .newAxis, 0...], embedding], axis: -1))
            let residual = residualLM(inputsEmbeds: residualInput, mask: mask, cache: residualCache, leftPadding: attention.offsets)
            residualHidden = residual[0..., -1, 0...]
            condition = current
            asyncEval(hidden, residualHidden, prediction, stop)
        }

        return try sequences.map { patches in
            try Task.checkCancellation()
            var features = concatenated(patches, axis: 1)
            if let prompt, contextCount > 0 {
                let tail = prompt[(prompt.dim(0) - contextCount)...][.newAxis].asType(dtype)
                features = concatenated([tail, features], axis: 1)
            }
            var audio = audioVAE.decode(features.reshaped(1, -1, featDim)).flattened()
            let trim = patchSize * audioVAE.decodeChunkSize * contextCount
            if trim > 0 && audio.dim(0) > trim { audio = audio[trim...] }
            eval(audio)
            return audio
        }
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

    @discardableResult
    override func update(parameters: ModuleParameters, verify: VerifyUpdate, path: [String] = [],
                         modulePath: [String] = []) throws -> Self {
        defer { invalidateCache() }
        return try super.update(parameters: parameters, verify: verify, path: path, modulePath: modulePath)
    }

    func invalidateCache() {
        baseLM.invalidateCache()
        residualLM.invalidateCache()
        featEncoder.invalidateCache()
        featDecoder.invalidateCache()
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
