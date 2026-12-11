// Derived from Neywa-Labs/mlx-audio-swift (MIT License).
// Adapted for Sonook ModelRuntime to support official VoxCPM2 Ultimate Cloning (ref_continuation),
// CFM diffusion temperature/CFG controls, reference latent caching, and full RoPE key mapping.

//
//  MiniCPM.swift
//  MLXAudio
//
//  MiniCPM transformer backbone for VoxCPM2.
//  Ported from mlx-audio Python: voxcpm2/minicpm.py
//

import Foundation
@preconcurrency import MLX
import MLXAudioTTS
import MLXNN

// MARK: - RMS Norm

class SVoxRMSNorm: Module {
    let weight: MLXArray
    let eps: Float

    init(dims: Int, eps: Float = 1e-6) {
        self.weight = MLXArray.ones([dims])
        self.eps = eps
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        MLXFast.rmsNorm(x, weight: weight, eps: eps)
    }
}

// MARK: - LongRoPE

class SVoxCPMLongRoPE: Module {
    let dim: Int
    let originalMaxPositionEmbeddings: Int
    let shortFactor: MLXArray
    let longFactor: MLXArray
    let scalingFactor: Float
    let invFreq: MLXArray

    init(_ config: VoxCPM2LMConfig) {
        self.dim = config.kvChannels ?? (config.hiddenSize / config.numAttentionHeads)
        self.originalMaxPositionEmbeddings = config.originalMaxPositionEmbeddings

        self.shortFactor = MLXArray(config.ropeShortFactor)
        self.longFactor = MLXArray(config.ropeLongFactor)

        let scale = Float(config.maxPositionEmbeddings) / Float(config.originalMaxPositionEmbeddings)
        self.scalingFactor = Foundation.sqrt(
            1.0 + log(max(scale, 1.0)) / log(Float(config.originalMaxPositionEmbeddings))
        )

        let halfDim = dim / 2
        let exponents = MLXArray(0 ..< halfDim).asType(.float32) / Float(halfDim)
        self.invFreq = 1.0 / MLX.pow(MLXArray(config.ropeTheta), exponents)

        super.init()
    }

    private struct Frequencies {
        let short: MLXArray
        let long: MLXArray
    }
    private var frequencies: Frequencies?
    private var patchTable: (length: Int, rotation: SVoxRotation)?

    func invalidateCache() {
        patchTable = nil
        frequencies = nil
    }

    func patchRotation(length: Int) -> SVoxRotation {
        if let patchTable, patchTable.length == length { return patchTable.rotation }
        let rotation = preciseRotation(offset: 0, length: length)
        patchTable = (length, rotation)
        return rotation
    }

    /// Preserve the order of FP32 phase arithmetic before rounding into BF16 in the checkpoint.
    func preciseRotation(offset: Int, length: Int) -> SVoxRotation {
        let factors = offset + length > originalMaxPositionEmbeddings ? longFactor : shortFactor
        let positions = MLXArray(offset ..< offset + length).asType(.float32)[0..., .newAxis]
        let phase = (positions * (1 / factors)) * invFreq
        let c = cos(phase), s = sin(phase)
        if abs(scalingFactor - 1) <= 1e-6 { return .table(cosine: c, sine: s) }
        return .table(cosine: c * scalingFactor, sine: s * scalingFactor)
    }

    func rotation(offset: Int, length: Int) -> SVoxRotation {
        let tables: Frequencies
        if let frequencies {
            tables = frequencies
        } else {
            tables = Frequencies(short: shortFactor / invFreq, long: longFactor / invFreq)
            frequencies = tables
        }
        let freqs = offset + length > originalMaxPositionEmbeddings ? tables.long : tables.short
        return .fast(offset: offset, frequencies: freqs, scale: scalingFactor)
    }
}

enum SVoxRotation {
    case fast(offset: Int, frequencies: MLXArray, scale: Float)
    case table(cosine: MLXArray, sine: MLXArray)
    case rows([SVoxRotation])

    // Read the packed Q/K view directly. Disabling contraction preserves the checkpoint's
    // two FP32 products before the BF16 rounding used to condition the next patch.
    private static let preciseKernel = MLXFast.metalKernel(
        name: "sonook_vox_precise_rope", inputNames: ["x", "cosine", "sine"], outputNames: ["out"],
        source: """
            #pragma clang fp contract(off)
            uint d = thread_position_in_grid.x;
            uint pos = thread_position_in_grid.y;
            uint bh = thread_position_in_grid.z;
            uint halfDim = x_shape[3] / 2;
            uint head = bh % x_shape[1];
            uint batch = bh / x_shape[1];
            size_t index = batch * x_strides[0] + head * x_strides[1] + pos * x_strides[2] + d * x_strides[3];
            float a = float(x[index]);
            float b = float(x[index + halfDim * x_strides[3]]);
            float c = cosine[pos * cosine_strides[0] + d * cosine_strides[1]];
            float s = sine[pos * sine_strides[0] + d * sine_strides[1]];
            size_t output = (size_t(bh) * x_shape[2] + pos) * x_shape[3] + d;
            out[output] = T(a * c - b * s);
            out[output + halfDim] = T(b * c + a * s);
            """, ensureRowContiguous: false)

    private static let rotateParts = MLX.compile(shapeless: true) {
        (a: MLXArray, b: MLXArray, c: MLXArray, s: MLXArray) in
        concatenated([a * c - b * s, b * c + a * s], axis: -1)
    }

    func apply(_ x: MLXArray) -> MLXArray {
        switch self {
        case .rows(let rotations):
            return concatenated(rotations.enumerated().map { row, rotation in
                rotation.apply(x[row..<(row + 1), 0..., 0..., 0...])
            }, axis: 0)
        case .table(let cosine, let sine):
            if Device.defaultDevice().deviceType == .gpu {
                let depth = x.dim(-1) / 2
                return Self.preciseKernel([x, cosine, sine], template: [("T", x.dtype)],
                                        grid: (depth, x.dim(2), x.dim(0) * x.dim(1)),
                                        threadGroup: (min(128, depth), 1, 1),
                                        outputShapes: [x.shape], outputDTypes: [x.dtype])[0]
            }
            let (a, b) = x.split(axis: -1)
            return Self.rotateParts(a, b, cosine, sine).asType(x.dtype)
        case .fast(let offset, let frequencies, let scale):
            let input = abs(scale - 1) > 1e-6 ? x.asType(.float32) * scale : x
            return MLXFast.RoPE(input, dimensions: x.dim(-1), traditional: false, base: nil,
                                scale: 1, offset: offset, freqs: frequencies).asType(x.dtype)
        }
    }
}

// Keep derived weights outside Module reflection. The checkpoint owns the individual projections.
final class SVoxProjectionGroup {
    private enum State {
        case empty, separate, fused(Linear)
    }

    private var state = State.empty

    func invalidateCache() {
        state = .empty
    }

    func projection(_ sources: @autoclosure () -> [Linear]) -> Linear? {
        switch state {
        case .fused(let layer): return layer
        case .separate: return nil
        case .empty:
            let fused = Self.fuse(sources())
            state = fused.map(State.fused) ?? .separate
            return fused
        }
    }

    private static func fuse(_ layers: [Linear]) -> Linear? {
        guard let first = layers.first,
              layers.allSatisfy({ $0.bias == nil && $0.weight.dtype == first.weight.dtype })
        else { return nil }

        let quantized = layers.compactMap { $0 as? QuantizedLinear }
        if quantized.isEmpty {
            return Linear(weight: concatenated(layers.map(\.weight)), bias: nil)
        }
        // Per-layer quantization can use different formats in the same attention block.
        guard let q = quantized.first, quantized.count == layers.count,
              quantized.allSatisfy({ $0.groupSize == q.groupSize && $0.bits == q.bits &&
                  $0.mode == q.mode && $0.scales.dtype == q.scales.dtype &&
                  $0.biases?.dtype == q.biases?.dtype && $0.globalScale == nil })
        else { return nil }
        let biases = quantized.compactMap(\.biases)
        return QuantizedLinear(weight: concatenated(quantized.map(\.weight)),
                               scales: concatenated(quantized.map(\.scales)),
                               biases: biases.isEmpty ? nil : concatenated(biases),
                               groupSize: q.groupSize, bits: q.bits, mode: q.mode)
    }
}

private let voxSwiGLU = MLX.compile(shapeless: true) { (gate: MLXArray, up: MLXArray) in
    (gate * sigmoid(gate)) * up
}

// MARK: - Attention

final class SVoxKVCache {
    private let step = 256
    private var keys: MLXArray?
    private var values: MLXArray?
    private(set) var offset = 0

    /// Right-align already-prefilled caches. Later attention masks exclude the
    /// leading padding, and RoPE retains each utterance's own position.
    static func combining(_ rows: [SVoxKVCache]) -> SVoxKVCache {
        if rows.count == 1 { return rows[0] }
        let length = rows.map(\.offset).max()!
        func packed(_ field: KeyPath<SVoxKVCache, MLXArray?>) -> MLXArray {
            concatenated(rows.map { row in
                let used = row[keyPath: field]![0..., 0..., ..<row.offset, 0...]
                return MLX.padded(used, widths: [0, 0, IntOrPair((length - row.offset, 0)), 0])
            }, axis: 0)
        }
        let result = SVoxKVCache()
        _ = result.update(keys: packed(\.keys), values: packed(\.values))
        return result
    }

    func retainBatchRows(_ rows: MLXArray) {
        keys = keys?.take(rows, axis: 0)
        values = values?.take(rows, axis: 0)
    }

    func update(keys: MLXArray, values: MLXArray) -> (MLXArray, MLXArray) {
        let previous = offset
        offset += keys.dim(2)
        let capacity = self.keys?.dim(2) ?? 0
        if offset > capacity {
            let extra = ((offset - capacity + step - 1) / step) * step
            let shape = [keys.dim(0), keys.dim(1), extra, keys.dim(3)]
            let newKeys = MLXArray.zeros(shape, dtype: keys.dtype)
            let newValues = MLXArray.zeros(shape, dtype: values.dtype)
            self.keys = self.keys.map { concatenated([$0, newKeys], axis: 2) } ?? newKeys
            self.values = self.values.map { concatenated([$0, newValues], axis: 2) } ?? newValues
        }
        self.keys![0..., 0..., previous ..< offset, 0...] = keys
        self.values![0..., 0..., previous ..< offset, 0...] = values
        return (self.keys![0..., 0..., ..<offset, 0...], self.values![0..., 0..., ..<offset, 0...])
    }
}

class SVoxAttention: Module {
    let numHeads: Int
    let numKVHeads: Int
    let headDim: Int

    let qkv = SVoxProjectionGroup()
    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear

    init(_ config: VoxCPM2LMConfig) {
        self.numHeads = config.numAttentionHeads
        self.numKVHeads = config.numKeyValueHeads
        self.headDim = config.kvChannels ?? (config.hiddenSize / config.numAttentionHeads)

        self._qProj.wrappedValue = Linear(config.hiddenSize, numHeads * headDim, bias: false)
        self._kProj.wrappedValue = Linear(config.hiddenSize, numKVHeads * headDim, bias: false)
        self._vProj.wrappedValue = Linear(config.hiddenSize, numKVHeads * headDim, bias: false)
        self._oProj.wrappedValue = Linear(numHeads * headDim, config.hiddenSize, bias: false)

        super.init()
    }

    func callAsFunction(
        _ x: MLXArray,
        rotary: SVoxRotation?,
        mask: MLXFast.ScaledDotProductAttentionMaskMode,
        cache: SVoxKVCache?
    ) -> MLXArray {
        let B = x.dim(0)
        let L = x.dim(1)

        func heads(_ projection: MLXArray, _ count: Int) -> MLXArray {
            projection.reshaped(B, L, count, headDim).transposed(0, 2, 1, 3)
        }

        let qT: MLXArray
        var kT: MLXArray, vT: MLXArray
        // Quantized prefill uses width-dependent split-K reductions. Keeping its checkpoint
        // projections preserves BF16 rounding before the autoregressive sequence starts.
        if (B * L == 1 || !(qProj is QuantizedLinear)),
           let fused = qkv.projection([qProj, kProj, vProj]) {
            let qkHeads = numHeads + numKVHeads
            let parts = fused(x).split(indices: [qkHeads * headDim], axis: -1)
            let qk = heads(parts[0], qkHeads)
            let rotated = (rotary?.apply(qk) ?? qk).split(indices: [numHeads], axis: 1)
            qT = rotated[0]
            kT = rotated[1]
            vT = heads(parts[1], numKVHeads)
        } else {
            let q = heads(qProj(x), numHeads)
            let k = heads(kProj(x), numKVHeads)
            qT = rotary?.apply(q) ?? q
            kT = rotary?.apply(k) ?? k
            vT = heads(vProj(x), numKVHeads)
        }
        if let cache {
            (kT, vT) = cache.update(keys: kT, values: vT)
        }

        let out = MLXFast.scaledDotProductAttention(
            queries: qT, keys: kT, values: vT,
            scale: 1.0 / Foundation.sqrt(Float(headDim)),
            mask: mask
        )

        let outReshaped = out.transposed(0, 2, 1, 3).reshaped(B, L, -1)
        return oProj(outReshaped)
    }
}

// MARK: - MLP (SwiGLU)

class SVoxMLP: Module {
    let gateUp = SVoxProjectionGroup()
    @ModuleInfo(key: "gate_proj") var gateProj: Linear
    @ModuleInfo(key: "up_proj") var upProj: Linear
    @ModuleInfo(key: "down_proj") var downProj: Linear

    init(_ config: VoxCPM2LMConfig) {
        self._gateProj.wrappedValue = Linear(config.hiddenSize, config.intermediateSize, bias: false)
        self._upProj.wrappedValue = Linear(config.hiddenSize, config.intermediateSize, bias: false)
        self._downProj.wrappedValue = Linear(config.intermediateSize, config.hiddenSize, bias: false)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let gate: MLXArray, up: MLXArray
        if let fused = gateUp.projection([gateProj, upProj]) {
            (gate, up) = fused(x).split(axis: -1)
        } else {
            (gate, up) = (gateProj(x), upProj(x))
        }
        return downProj(voxSwiGLU(gate, up))
    }
}

// MARK: - Decoder Layer

class SVoxMiniCPMDecoderLayer: Module {
    @ModuleInfo(key: "self_attn") var selfAttn: SVoxAttention
    @ModuleInfo var mlp: SVoxMLP
    @ModuleInfo(key: "input_layernorm") var inputLayernorm: SVoxRMSNorm
    @ModuleInfo(key: "post_attention_layernorm") var postAttentionLayernorm: SVoxRMSNorm

    let residualScale: Float

    init(_ config: VoxCPM2LMConfig) {
        self._selfAttn.wrappedValue = SVoxAttention(config)
        self._mlp.wrappedValue = SVoxMLP(config)
        self._inputLayernorm.wrappedValue = SVoxRMSNorm(dims: config.hiddenSize, eps: config.rmsNormEps)
        self._postAttentionLayernorm.wrappedValue = SVoxRMSNorm(dims: config.hiddenSize, eps: config.rmsNormEps)
        self.residualScale = config.useMup ? config.scaleDepth / Foundation.sqrt(Float(config.numHiddenLayers)) : 1
        super.init()
    }

    func callAsFunction(
        _ x: MLXArray,
        rotary: SVoxRotation?,
        mask: MLXFast.ScaledDotProductAttentionMaskMode,
        cache: SVoxKVCache?
    ) -> MLXArray {
        let attended = selfAttn(inputLayernorm(x), rotary: rotary, mask: mask, cache: cache)
        if residualScale == 1 {
            let hidden = x + attended
            return hidden + mlp(postAttentionLayernorm(hidden))
        }
        let hidden = x + attended * residualScale
        return hidden + mlp(postAttentionLayernorm(hidden)) * residualScale
    }
}

// MARK: - MiniCPM Model

class SVoxMiniCPMModel: Module {
    let config: VoxCPM2LMConfig

    @ModuleInfo(key: "embed_tokens") var embedTokens: Embedding?
    let layers: [SVoxMiniCPMDecoderLayer]
    @ModuleInfo var norm: SVoxRMSNorm
    let rope: SVoxCPMLongRoPE?

    init(_ config: VoxCPM2LMConfig) {
        self.config = config

        if config.vocabSize > 0 {
            self._embedTokens.wrappedValue = Embedding(
                embeddingCount: config.vocabSize,
                dimensions: config.hiddenSize
            )
        } else {
            self._embedTokens.wrappedValue = nil
        }

        self.layers = (0 ..< config.numHiddenLayers).map { _ in SVoxMiniCPMDecoderLayer(config) }
        self._norm.wrappedValue = SVoxRMSNorm(dims: config.hiddenSize, eps: config.rmsNormEps)

        self.rope = config.noRope ? nil : SVoxCPMLongRoPE(config)

        super.init()
    }

    func callAsFunction(
        inputsEmbeds: MLXArray? = nil,
        inputIds: MLXArray? = nil,
        mask: MLXArray? = nil,
        cache: [SVoxKVCache]? = nil,
        isCausal: Bool = true,
        leftPadding: [Int]? = nil
    ) -> MLXArray {
        var h: MLXArray
        if let inputsEmbeds {
            h = inputsEmbeds
        } else if let inputIds, let embedTokens {
            h = embedTokens(inputIds)
        } else {
            fatalError("MiniCPMModel requires either inputsEmbeds or inputIds")
        }

        let length = h.dim(1)
        let offset = cache?.first?.offset ?? 0
        // Small phase differences round into different BF16 keys and can move the stop prediction.
        let rotary = rope.map { rope -> SVoxRotation in
            func rotation(at position: Int) -> SVoxRotation {
                h.dtype == .bfloat16
                    ? rope.preciseRotation(offset: position, length: length)
                    : rope.rotation(offset: position, length: length)
            }
            if let leftPadding { return .rows(leftPadding.map { rotation(at: offset - $0) }) }
            return rotation(at: offset)
        }
        let maskMode: MLXFast.ScaledDotProductAttentionMaskMode =
            mask.map { .array($0) } ?? (isCausal && length > 1 ? .causal : .none)
        return forward(h, rotary: rotary, mask: maskMode, cache: cache)
    }

    func invalidateCache() {
        rope?.invalidateCache()
        for layer in layers {
            layer.selfAttn.qkv.invalidateCache()
            layer.mlp.gateUp.invalidateCache()
        }
    }

    func forward(
        _ embeddings: MLXArray, rotary: SVoxRotation?,
        mask: MLXFast.ScaledDotProductAttentionMaskMode = .none, cache: [SVoxKVCache]? = nil
    ) -> MLXArray {
        var h = embeddings
        for (i, layer) in layers.enumerated() {
            h = layer(h, rotary: rotary, mask: mask, cache: cache?[i])
        }
        return norm(h)
    }
}
