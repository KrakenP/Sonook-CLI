// Derived from Neywa-Labs/mlx-audio-swift (MIT License).
// Adapted for Sonook ModelRuntime to support official VoxCPM2 Ultimate Cloning (ref_continuation),
// CFM diffusion temperature/CFG controls, reference latent caching, and full RoPE key mapping.

//
//  VoxCPMDiT.swift
//  MLXAudio
//
//  VoxCPM2 Diffusion Transformer + Conditional Flow Matching (CFM) decoder.
//  Ported from mlx-audio Python: voxcpm2/dit.py
//

import Foundation
@preconcurrency import MLX
import MLXAudioTTS
import MLXNN

// MARK: - Sinusoidal Position Embedding

class SVoxSinusoidalPosEmb: Module {
    let dim: Int
    let freqs: MLXArray

    init(dim: Int) {
        assert(dim % 2 == 0)
        self.dim = dim
        let halfDim = dim / 2
        let emb = log(Float(10000)) / Float(halfDim - 1)
        self.freqs = MLX.exp(MLXArray(0 ..< halfDim).asType(.float32) * -emb)
        super.init()
    }

    func callAsFunction(_ x: MLXArray, scale: Float = 1000) -> MLXArray {
        var inp = x
        if inp.ndim < 1 {
            inp = inp.reshaped([1])
        }

        let scaled = MLXArray(scale) * inp.expandedDimensions(axis: 1) * freqs.expandedDimensions(axis: 0)

        return MLX.concatenated([MLX.sin(scaled), MLX.cos(scaled)], axis: -1)
    }
}

// MARK: - Timestep Embedding

class SVoxTimestepEmbedding: Module {
    @ModuleInfo(key: "linear_1") var linear1: Linear
    @ModuleInfo(key: "linear_2") var linear2: Linear

    init(inChannels: Int, timeEmbedDim: Int, outDim: Int? = nil) {
        self._linear1.wrappedValue = Linear(inChannels, timeEmbedDim)
        self._linear2.wrappedValue = Linear(timeEmbedDim, outDim ?? timeEmbedDim)
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        linear2(silu(linear1(x)))
    }
}

// MARK: - Local Diffusion Transformer

enum SVoxCPMDiTConditioning {
    case summed
    case tokens
}

class SVoxCPMLocDiT: Module {
    let config: VoxCPM2LMConfig
    let inChannels: Int
    let conditioning: SVoxCPMDiTConditioning

    @ModuleInfo(key: "in_proj") var inProj: Linear
    @ModuleInfo(key: "cond_proj") var condProj: Linear
    @ModuleInfo(key: "out_proj") var outProj: Linear
    @ModuleInfo(key: "time_embeddings") var timeEmbeddings: SVoxSinusoidalPosEmb
    @ModuleInfo(key: "time_mlp") var timeMlp: SVoxTimestepEmbedding
    @ModuleInfo(key: "delta_time_mlp") var deltaTimeMlp: SVoxTimestepEmbedding
    @ModuleInfo var decoder: SVoxMiniCPMModel

    init(_ config: VoxCPM2LMConfig, inChannels: Int = 64, conditioning: SVoxCPMDiTConditioning = .tokens) {
        self.config = config
        self.inChannels = inChannels
        self.conditioning = conditioning

        self._inProj.wrappedValue = Linear(inChannels, config.hiddenSize)
        self._condProj.wrappedValue = Linear(inChannels, config.hiddenSize)
        self._outProj.wrappedValue = Linear(config.hiddenSize, inChannels)

        self._timeEmbeddings.wrappedValue = SVoxSinusoidalPosEmb(dim: config.hiddenSize)
        self._timeMlp.wrappedValue = SVoxTimestepEmbedding(inChannels: config.hiddenSize, timeEmbedDim: config.hiddenSize)
        self._deltaTimeMlp.wrappedValue = SVoxTimestepEmbedding(inChannels: config.hiddenSize, timeEmbedDim: config.hiddenSize)

        self._decoder.wrappedValue = SVoxMiniCPMModel(config)

        super.init()
    }

    /// - Parameters:
    ///   - x: (N, C, T) noisy input
    ///   - mu: (N, 2*H) multi-token conditioning from LM+residual
    ///   - t: (N,) timestep
    ///   - cond: (N, C, T') conditioning signal
    ///   - dt: (N,) delta timestep
    /// - Returns: (N, C, T) velocity estimate
    func callAsFunction(
        _ x: MLXArray,
        mu: MLXArray,
        t: MLXArray,
        cond: MLXArray,
        dt: MLXArray
    ) -> MLXArray {
        let projected = inProj(x.transposed(0, 2, 1))
        let condTokens = condProj(cond.transposed(0, 2, 1))
        let muTokens = mu.reshaped(x.dim(0), -1, config.hiddenSize)
        let tComb = timeCondition(t: t, dt: dt, dtype: projected.dtype)
        let length = muTokens.dim(1) + (conditioning == .tokens ? 1 : 0) + condTokens.dim(1) + projected.dim(1)
        let rotary = decoder.rope?.patchRotation(length: length)
        return velocity(projected, muTokens: muTokens, condTokens: condTokens, tComb: tComb, rotary: rotary)
    }

    func timeCondition(t: MLXArray, dt: MLXArray, dtype: DType) -> MLXArray {
        timeMlp(timeEmbeddings(t).asType(dtype)) + deltaTimeMlp(timeEmbeddings(dt).asType(dtype))
    }

    func velocity(
        _ projected: MLXArray, muTokens: MLXArray, condTokens: MLXArray, tComb: MLXArray,
        rotary: SVoxRotation?
    ) -> MLXArray {
        let timeToken = tComb.expandedDimensions(axis: 1)
        let startTokens = conditioning == .summed
            ? muTokens + timeToken : MLX.concatenated([muTokens, timeToken], axis: 1)
        let hidden = MLX.concatenated([startTokens, condTokens, projected], axis: 1)
        let decoded = decoder.forward(hidden, rotary: rotary)
        let sliced = decoded[0..., (startTokens.dim(1) + condTokens.dim(1))..., 0...]
        return outProj(sliced).transposed(0, 2, 1)
    }
}

// MARK: - Unified CFM

private let voxZeroStarEuler = MLX.compile(shapeless: true) {
    (x: MLXArray, positive: MLXArray, negative: MLXArray, dt: MLXArray, cfg: MLXArray) in
    let p = positive.flattened(start: 1)
    let n = negative.flattened(start: 1)
    let dot = (p * n).sum(axis: 1, keepDims: true)
    let norm = (n * n).sum(axis: 1, keepDims: true) + 1e-8
    let baseline = negative * (dot / norm).expandedDimensions(axis: -1)
    let guided = baseline + cfg.asType(positive.dtype) * (positive - baseline)
    return x - dt.asType(guided.dtype) * guided
}

class SVoxUnifiedCFM: Module {
    let inChannels: Int
    @ModuleInfo(key: "estimator") var estimator: SVoxCPMLocDiT
    let cfmParams: VoxCPM2CFMConfig
    let meanMode: Bool

    init(
        inChannels: Int,
        cfmParams: VoxCPM2CFMConfig,
        estimator: SVoxCPMLocDiT,
        meanMode: Bool = false
    ) {
        self.inChannels = inChannels
        self.cfmParams = cfmParams
        self.meanMode = meanMode
        self._estimator.wrappedValue = estimator
        super.init()
    }

    private struct Schedule {
        let steps: Int
        let batch: Int
        let firstActive: Int
        let deltas: MLXArray
        let timeConditions: MLXArray
    }

    private var sampleSchedule: Schedule?
    private var scheduleInputDType: DType?

    func invalidateCache() {
        sampleSchedule = nil
        estimator.decoder.invalidateCache()
    }

    static func swaySchedule(nTimesteps: Int) -> [Float] {
        (0 ... nTimesteps).map { i in
            let base = 1 - Float(i) / Float(nTimesteps)
            return base + (cosf((Float.pi / 2) * base) - 1 + base)
        }
    }

    private func makeSchedule(
        _ span: MLXArray, dtype: DType, batch: Int, zeroStar: Bool, integrationDeltas: MLXArray? = nil
    ) -> Schedule {
        let steps = span.dim(0) - 1
        let firstActive = zeroStar ? min(steps, max(1, Int(Float(steps + 1) * 0.04))) : 0
        var t = span[0].asType(.float32)
        var conditions = [MLXArray]()
        var deltas = [MLXArray]()
        let zero = MLXArray.zeros([batch])
        for i in 0 ..< steps {
            let dt = t - span[i + 1].asType(.float32)
            if i >= firstActive {
                // Preserve the estimator's original GEMM shape and rounding for low-precision weights.
                let time = MLX.broadcast(t, to: [batch])
                let delta = meanMode ? MLX.broadcast(dt, to: [batch]) : zero
                conditions.append(estimator.timeCondition(t: time, dt: delta, dtype: dtype))
            }
            if integrationDeltas == nil { deltas.append(dt) }
            t = t - dt
        }
        let timeConditions = conditions.isEmpty
            ? MLXArray.zeros([0, batch, estimator.config.hiddenSize], dtype: dtype) : MLX.stacked(conditions)
        return Schedule(steps: steps, batch: batch, firstActive: firstActive,
                        deltas: integrationDeltas ?? MLX.stacked(deltas), timeConditions: timeConditions)
    }

    func solveEuler(
        _ x: MLXArray, tSpan: MLXArray, mu: MLXArray, cond: MLXArray,
        cfgValue: Float = 1.0, useCfgZeroStar: Bool = true
    ) -> MLXArray {
        let dtype = estimator.inProj(x.transposed(0, 2, 1)).dtype
        let schedule = makeSchedule(tSpan, dtype: dtype, batch: 2 * x.dim(0), zeroStar: useCfgZeroStar)
        return solveEuler(x, schedule: schedule, mu: mu, cond: cond, cfgValue: cfgValue, zeroStar: useCfgZeroStar)
    }

    private func solveEuler(
        _ x: MLXArray, schedule: Schedule, mu: MLXArray, cond: MLXArray, cfgValue: Float, zeroStar: Bool
    ) -> MLXArray {
        guard schedule.firstActive < schedule.steps else { return x }
        let batch = 2 * x.dim(0)
        let muTokens = MLX.concatenated([mu, MLXArray.zeros(like: mu)], axis: 0)
            .reshaped(batch, -1, estimator.config.hiddenSize)
        // Match the row-major GEMM used after the original CFG batch concatenation.
        let projectedCond = estimator.condProj(contiguous(cond.asType(x.dtype).transposed(0, 2, 1)))
        let condTokens = MLX.concatenated([projectedCond, projectedCond], axis: 0)
        let prefix = muTokens.dim(1) + (estimator.conditioning == .tokens ? 1 : 0) + condTokens.dim(1)
        let rotary = estimator.decoder.rope?.patchRotation(length: prefix + x.dim(2))
        let cfg = MLXArray(cfgValue)
        var current = x
        for i in schedule.firstActive ..< schedule.steps {
            let batched = concatenated([current, current]).transposed(0, 2, 1)
            let velocity = estimator.velocity(estimator.inProj(batched), muTokens: muTokens, condTokens: condTokens,
                                              tComb: schedule.timeConditions[i - schedule.firstActive], rotary: rotary)
            let (positive, negative) = velocity.split(axis: 0)
            let dt = schedule.deltas[i]
            if zeroStar {
                current = voxZeroStarEuler(current, positive, negative, dt, cfg)
            } else {
                let guided = negative + cfg.asType(velocity.dtype) * (positive - negative)
                current = current - dt.asType(guided.dtype) * guided
            }
        }
        return current
    }

    func sample(
        mu: MLXArray,
        nTimesteps: Int,
        patchSize: Int,
        cond: MLXArray,
        temperature: Float = 1.0,
        cfgValue: Float = 1.0,
        initialNoise: MLXArray? = nil
    ) -> MLXArray {
        let B = mu.dim(0)
        let T = patchSize

        let noise = initialNoise ?? MLXRandom.normal([B, inChannels, T])
        let z = noise.asType(mu.dtype) * temperature

        if sampleSchedule?.steps != nTimesteps || sampleSchedule?.batch != 2 * B || scheduleInputDType != z.dtype {
            let tSpan = Self.swaySchedule(nTimesteps: nTimesteps)
            var t = tSpan[0]
            let deltas = tSpan.dropFirst().map { next in
                let dt = t - next
                t -= dt
                return dt
            }
            // Metal precise::cos and Darwin cosf can differ by one ULP. At the time
            // encoder's 1000x scale this changes BF16 bins. Bake the original Metal
            // conditioning once, while the integrator uses the host schedule.
            let base = MLX.linspace(Float(1), Float(0), count: nTimesteps + 1)
            let timeSpan = base + (cos(MLXArray(Float.pi / 2) * base) - 1 + base)
            let dtype = estimator.inProj(z.transposed(0, 2, 1)).dtype
            sampleSchedule = makeSchedule(timeSpan, dtype: dtype, batch: 2 * B, zeroStar: true,
                                          integrationDeltas: MLXArray(deltas))
            scheduleInputDType = z.dtype
        }
        return solveEuler(z, schedule: sampleSchedule!, mu: mu, cond: cond, cfgValue: cfgValue, zeroStar: true)
    }
}

//
//  VoxCPMEncoder.swift
//  MLXAudio
//
//  VoxCPM2 feature encoder: patches → CLS token embeddings via MiniCPM.
//  Ported from mlx-audio Python: voxcpm2/encoder.py
//


class SVoxCPMLocEnc: Module {
    let config: VoxCPM2LMConfig

    let specialToken: MLXArray
    @ModuleInfo(key: "in_proj") var inProj: Linear
    @ModuleInfo var encoder: SVoxMiniCPMModel

    init(_ config: VoxCPM2LMConfig, inputDim: Int = 64) {
        self.config = config

        self.specialToken = MLXRandom.normal([1, 1, 1, config.hiddenSize])
        self._inProj.wrappedValue = Linear(inputDim, config.hiddenSize, bias: true)

        self._encoder.wrappedValue = SVoxMiniCPMModel(config)

        super.init()
    }

    func invalidateCache() {
        encoder.invalidateCache()
    }

    /// Encode independent patches (B, T, P, D) to (B, T, H) CLS embeddings.
    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let B = x.dim(0)
        let T = x.dim(1)
        let P = x.dim(2)
        // The patch encoder reuses the same positions. Preserve the checkpoint's phase rounding
        // for both reference audio and generated patches.
        let rotary = encoder.rope?.patchRotation(length: P + 1)

        let projected = inProj(x) // (B, T, P, H)

        let specialTokens = MLX.broadcast(
            specialToken,
            to: [B, T, 1, config.hiddenSize]
        )

        let withCLS = MLX.concatenated([specialTokens, projected], axis: 2) // (B, T, P+1, H)

        let flat = withCLS.reshaped(B * T, P + 1, -1) // (B*T, P+1, H)

        let outputs = encoder.forward(flat, rotary: rotary)

        let clsOutput = outputs[0..., 0, 0...] // (B*T, H)

        return clsOutput.reshaped(B, T, -1)
    }
}
