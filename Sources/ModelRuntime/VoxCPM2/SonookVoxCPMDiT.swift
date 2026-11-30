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
        // x: (N, C, T) → (N, T, C)
        let xT = x.transposed(0, 2, 1)
        let xProj = inProj(xT)

        // cond: (N, C, T') → (N, T', C)
        let condT = cond.transposed(0, 2, 1)
        let condProjVal = condProj(condT)
        let prefix = condT.dim(1)

        let tEmb = timeMlp(timeEmbeddings(t).asType(xProj.dtype))
        let dtEmb = deltaTimeMlp(timeEmbeddings(dt).asType(xProj.dtype))
        let tComb = tEmb + dtEmb // (N, H)

        let startTokens: MLXArray
        switch conditioning {
        case .summed:
            startTokens = (mu + tComb).expandedDimensions(axis: 1)
        case .tokens:
            let muTokens = mu.reshaped(x.dim(0), -1, xProj.dim(-1))
            startTokens = MLX.concatenated([muTokens, tComb.expandedDimensions(axis: 1)], axis: 1)
        }
        let hidden = MLX.concatenated([startTokens, condProjVal, xProj], axis: 1)

        let (decoded, _) = decoder(inputsEmbeds: hidden, isCausal: false)

        // Skip the conditioning tokens and reference prefix.
        let sliced = decoded[0..., (startTokens.dim(1) + prefix)..., 0...]

        let out = outProj(sliced)

        return out.transposed(0, 2, 1) // (N, C, T)
    }
}

// MARK: - Unified CFM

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

    func solveEuler(
        _ x: MLXArray,
        tSpan: MLXArray,
        mu: MLXArray,
        cond: MLXArray,
        cfgValue: Float = 1.0,
        useCfgZeroStar: Bool = true
    ) -> MLXArray {
        var t = tSpan[0].item(Float.self)
        var dt = tSpan[0].item(Float.self) - tSpan[1].item(Float.self)

        var currentX = x

        let nSteps = tSpan.dim(0)
        let zeroInitSteps = max(1, Int(Float(nSteps) * 0.04))

        for step in 1 ..< nSteps {
            let dphiDt: MLXArray

            if useCfgZeroStar && step <= zeroInitSteps {
                dphiDt = MLXArray.zeros(like: currentX)
            } else {
                let b = currentX.dim(0)

                let xIn = MLX.concatenated([currentX, currentX], axis: 0)
                let muIn = MLX.concatenated([mu, MLXArray.zeros(like: mu)], axis: 0)

                let n = xIn.dim(0)
                let tVal = MLX.broadcast(MLXArray(t), to: [n])

                let dtValIn: MLXArray
                if meanMode {
                    dtValIn = MLX.broadcast(MLXArray(dt), to: [n])
                } else {
                    dtValIn = MLXArray.zeros([n])
                }

                let condIn = MLX.concatenated([cond, cond], axis: 0).asType(currentX.dtype)

                let out = estimator(xIn, mu: muIn, t: tVal, cond: condIn, dt: dtValIn)

                let chunkSize = b
                let posOut = out[..<chunkSize]
                let cfgOut = out[chunkSize...]

                let guided: MLXArray
                if useCfgZeroStar {
                    let posFlatOrig = posOut.reshaped(chunkSize, -1)
                    let negFlat = cfgOut.reshaped(chunkSize, -1)

                    let dotProd = MLX.sum(posFlatOrig * negFlat, axis: 1, keepDims: true)
                    let sqNorm = MLX.sum(negFlat * negFlat, axis: 1, keepDims: true) + 1e-8
                    var stStar = dotProd / sqNorm
                    stStar = stStar.reshaped(chunkSize, 1, 1)

                    guided = cfgOut * stStar + cfgValue * (posOut - cfgOut * stStar)
                } else {
                    guided = cfgOut + cfgValue * (posOut - cfgOut)
                }

                dphiDt = guided
            }

            currentX = currentX - dt * dphiDt
            t = t - dt

            if step < nSteps - 1 {
                dt = t - tSpan[step + 1].item(Float.self)
            }
        }

        return currentX
    }

    func sample(
        mu: MLXArray,
        nTimesteps: Int,
        patchSize: Int,
        cond: MLXArray,
        temperature: Float = 1.0,
        cfgValue: Float = 1.0
    ) -> MLXArray {
        let B = mu.dim(0)
        let T = patchSize

        let z = MLXRandom.normal([B, inChannels, T]).asType(mu.dtype) * temperature

        var tSpan = MLX.linspace(Float(1), Float(0), count: nTimesteps + 1)
        // Sway scheduling: t + cos(pi/2 * t) - 1 + t = 2t + cos(pi/2 * t) - 1
        let sway = MLX.cos(MLXArray(Float.pi / 2) * tSpan) - 1 + tSpan
        tSpan = tSpan + sway

        return solveEuler(z, tSpan: tSpan, mu: mu, cond: cond, cfgValue: cfgValue)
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

    /// Encode audio patches to per-timestep embeddings.
    /// - Parameter x: (B, T, P, D) — batch, timesteps, patches, feature dim
    /// - Returns: (B, T, H) — CLS token output per timestep
    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let B = x.dim(0)
        let T = x.dim(1)
        let P = x.dim(2)

        let projected = inProj(x) // (B, T, P, H)

        let specialTokens = MLX.broadcast(
            specialToken,
            to: [B, T, 1, config.hiddenSize]
        )

        let withCLS = MLX.concatenated([specialTokens, projected], axis: 2) // (B, T, P+1, H)

        let flat = withCLS.reshaped(B * T, P + 1, -1) // (B*T, P+1, H)

        let (outputs, _) = encoder(inputsEmbeds: flat, isCausal: false)

        let clsOutput = outputs[0..., 0, 0...] // (B*T, H)

        return clsOutput.reshaped(B, T, -1)
    }
}
