import AudioCore
import Foundation
import MLX
import MLXAudioTTS
import MLXNN
@testable import ModelRuntime
import XCTest

final class VoxCPM2OptimizationTests: XCTestCase {
    // MLX reads this setting once per process. The numerical reference suite needs FP32
    // GEMMs for both sequence and single-token shapes on TF32-capable Metal devices.
    override class func setUp() {
        super.setUp()
        setenv("MLX_ENABLE_TF32", "0", 1)
    }

    private func config() -> VoxCPM2LMConfig {
        VoxCPM2LMConfig(hiddenSize: 32, numHiddenLayers: 2, numAttentionHeads: 4, numKeyValueHeads: 2,
                        intermediateSize: 48, vocabSize: 128, ropeLongFactor: [2, 3, 4, 5],
                        ropeShortFactor: [1, 1.25, 1.5, 1.75], originalMaxPositionEmbeddings: 1024,
                        maxPositionEmbeddings: 2500)
    }

    private func assertClose(_ actual: MLXArray, _ expected: MLXArray, tolerance: Float,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.shape, expected.shape, file: file, line: line)
        let error = MLX.abs(actual - expected).max().item(Float.self)
        XCTAssertLessThan(error, tolerance, file: file, line: line)
    }

    func testLongRoPECacheAndWeightReload() throws {
        let rope = SVoxCPMLongRoPE(config())
        let expectedKeys = Set(["shortFactor", "longFactor", "invFreq"])
        func check(_ offset: Int, _ length: Int) {
            let x = MLXRandom.normal([2, 3, length, rope.dim])
            let ids = MLXArray(offset ..< offset + length)
            let factor = offset + length > rope.originalMaxPositionEmbeddings ? rope.longFactor : rope.shortFactor
            let freq = (ids.asType(.float32)[0..., .newAxis] * (1 / factor)) * rope.invFreq
            let phase = concatenated([freq, freq], axis: 1)
            let (left, right) = x.split(axis: -1)
            let manual = (x * cos(phase) + concatenated([-right, left], axis: -1) * sin(phase)) * rope.scalingFactor
            let rotated = rope.rotation(offset: offset, length: length).apply(x)
            assertClose(rotated, manual, tolerance: 5e-4)
            XCTAssertEqual(rotated.dtype, x.dtype)

            let bf16 = x.asType(.bfloat16)
            let (a, b) = bf16.split(axis: -1)
            let c = cos(freq) * rope.scalingFactor, s = sin(freq) * rope.scalingFactor
            let checkpoint = concatenated([a * c - b * s, b * c + a * s], axis: -1).asType(.bfloat16)
            let precise = rope.preciseRotation(offset: offset, length: length).apply(bf16)
            XCTAssertEqual((precise .!= checkpoint).sum().item(Int.self), 0)
            if offset == 0 {
                assertClose(rope.patchRotation(length: length).apply(x), manual, tolerance: 1e-5)
            }
        }
        check(0, 60)
        check(60, 1)
        check(1022, 2)
        check(1023, 2)
        check(2048, 3)
        check(2500, 2)
        let input = MLXArray.ones([1, 1, 1, rope.dim])
        let previous = rope.rotation(offset: 2, length: 1).apply(input)
        eval(previous)
        try rope.update(parameters: ModuleParameters.unflattened([
            "shortFactor": MLXArray.ones([4]) * 2, "longFactor": MLXArray.ones([4]) * 4,
            "invFreq": MLXArray.ones([4]) * 0.5,
        ]), verify: .all)
        rope.invalidateCache()
        check(0, 60)
        check(2, 1)
        check(1200, 1)
        XCTAssertGreaterThan(abs(previous - rope.rotation(offset: 2, length: 1).apply(input)).max().item(Float.self), 0.1)
        XCTAssertEqual(Set(rope.parameters().flattened().map(\.0)), expectedKeys)
    }

    func testPatchRotationOnStridedBF16QKHeads() {
        MLXRandom.seed(26)
        let rope = SVoxCPMLongRoPE(config())
        let length = 11, heads = 6
        let packed = MLXRandom.normal([2, length, heads + 2, rope.dim]).asType(.bfloat16)
        let x = packed[0..., 0..., ..<heads, 0...].transposed(0, 2, 1, 3)
        let pos = MLXArray(0 ..< length).asType(.float32)[0..., .newAxis]
        let phase = (pos * (1 / rope.shortFactor)) * rope.invFreq
        let c = cos(phase) * rope.scalingFactor, s = sin(phase) * rope.scalingFactor
        let (a, b) = x.split(axis: -1)
        let expected = concatenated([a * c - b * s, b * c + a * s], axis: -1).asType(.bfloat16)
        let actual = rope.patchRotation(length: length).apply(x)
        XCTAssertEqual(actual.dtype, .bfloat16)
        XCTAssertEqual((actual .!= expected).sum().item(Int.self), 0)
    }

    func testProjectionFusionAndReload() throws {
        MLXRandom.seed(902)
        var cfg = config()
        cfg.hiddenSize = 128
        cfg.intermediateSize = 256
        let x = MLXRandom.normal([2, 5, cfg.hiddenSize]).asType(.bfloat16)
        for quantized in [false, true] {
            let model = SVoxMiniCPMModel(cfg)
            model.apply { $0.asType(.bfloat16) }
            if quantized {
                quantize(model: model, groupSize: 64, bits: 8) { _, layer in
                    layer is Linear
                }
            }
            let parameters = Set(model.parameters().flattened().map(\.0))
            let a = model.layers[0].selfAttn, m = model.layers[0].mlp
            let projections = [a.qProj, a.kProj, a.vProj, m.gateProj, m.upProj]
            func check() {
                let qWidth = a.qProj.weight.dim(0)
                let fused = a.qkv.projection([a.qProj, a.kProj, a.vProj])!(x)
                let qkv = fused.split(indices: [qWidth, qWidth + a.kProj.weight.dim(0)], axis: -1)
                let gu = m.gateUp.projection([m.gateProj, m.upProj])!(x).split(parts: 2, axis: -1)
                for (actual, source) in zip(qkv + gu, projections) {
                    let expected = source(x)
                    XCTAssertEqual(actual.dtype, expected.dtype)
                    assertClose(actual.asType(.float32), expected.asType(.float32), tolerance: 0.016)
                }
            }
            check()
            let before = m(x)
            eval(before)
            var updates = [String: MLXArray]()
            for (key, value) in model.parameters().flattened() where key.hasPrefix("layers.0.") {
                if key.hasSuffix(quantized ? ".scales" : ".weight") {
                    updates[key] = value * 0.5
                }
            }
            try model.update(parameters: ModuleParameters.unflattened(updates), verify: [])
            model.invalidateCache()
            check()
            XCTAssertGreaterThan(abs(before - m(x)).max().item(Float.self), 0.001)
            XCTAssertEqual(Set(model.parameters().flattened().map(\.0)), parameters)
        }
    }

    func testQuantizedPrefillPreservesSeparateProjectionRounding() {
        MLXRandom.seed(64)
        var cfg = config()
        cfg.hiddenSize = 2048
        cfg.numAttentionHeads = 16
        cfg.numKeyValueHeads = 2
        let attention = SVoxAttention(cfg)
        attention.apply { $0.asType(.bfloat16) }
        quantize(model: attention, groupSize: 64, bits: 8, mode: .affine)
        let x = MLXRandom.normal([1, 64, cfg.hiddenSize]).asType(.bfloat16)
        func heads(_ linear: Linear, _ count: Int) -> MLXArray {
            linear(x).reshaped(1, 64, count, attention.headDim).transposed(0, 2, 1, 3)
        }
        let reference = MLXFast.scaledDotProductAttention(
            queries: heads(attention.qProj, 16), keys: heads(attention.kProj, 2),
            values: heads(attention.vProj, 2), scale: 1 / sqrt(Float(attention.headDim)), mask: .causal)
        let expected = attention.oProj(reference.transposed(0, 2, 1, 3).reshaped(1, 64, -1))
        let actual = attention(x, rotary: nil, mask: .causal, cache: nil)
        XCTAssertEqual((actual .!= expected).sum().item(Int.self), 0)

        let mixed = SVoxProjectionGroup()
        let dense = Linear(cfg.hiddenSize, 256, bias: false)
        XCTAssertNil(mixed.projection([attention.qProj, dense]))
        mixed.invalidateCache()
        XCTAssertNotNil(mixed.projection([attention.qProj, attention.kProj]))
    }

    func testIncrementalCausalDecodeAcrossCacheGrowth() {
        let lengths = [253, 2, 1, 1, 1, 1, 1]
        MLXRandom.seed(7)
        var attention = config()
        attention.hiddenSize = 256
        attention.ropeShortFactor = Array(repeating: 1, count: 32)
        attention.ropeLongFactor = Array(repeating: 2, count: 32)
        let model = SVoxMiniCPMModel(attention)
        let length = lengths.reduce(0, +)
        let x = MLXRandom.normal([2, length, model.config.hiddenSize])
        let full = model(inputsEmbeds: x)
        let dense = triu(MLXArray.ones([length, length]), k: 1) * Float(-1e9)
        assertClose(full, model(inputsEmbeds: x, mask: dense), tolerance: 1e-4)
        let caches = model.layers.map { _ in SVoxKVCache() }
        var offset = 0
        for count in lengths {
            let range = offset ..< offset + count
            let actual = model(inputsEmbeds: x[0..., range, 0...], cache: caches)
            assertClose(actual, full[0..., range, 0...], tolerance: 1e-4)
            offset += count
            XCTAssertTrue(caches.allSatisfy { $0.offset == offset })
        }
    }

    func testSwayMatchesMLXSchedule() {
        for n in [1, 2, 7, 10, 26, 100] {
            let t = MLX.linspace(Float(1), Float(0), count: n + 1)
            let reference = t + (cos(MLXArray(Float.pi / 2) * t) - 1 + t)
            assertClose(MLXArray(SVoxUnifiedCFM.swaySchedule(nTimesteps: n)), reference, tolerance: 1e-6)
        }
    }

    func testBookBatchKeepsSelectedVoiceDirectionAndSeed() {
        let provider = MLXVoxCPM2Provider(modelDirectory: FileManager.default.temporaryDirectory)
        let settings = ["seed": "42", "ref_audio_path": "selected.wav", "ref_text": "原样音",
                        "control_instruction": "轻声", "cfg_value": "2.0", "temperature": "1.0"]
        let first = SpeechRequest(text: "第一句", parameters: settings)
        var second = SpeechRequest(text: "另一句更长的台词", parameters: settings)
        second.parameters["max_tokens"] = "300"
        XCTAssertTrue(provider.canBatch(first, with: second))
        for (key, value) in [("ref_audio_path", "other.wav"), ("ref_text", "其他样音"),
                             ("control_instruction", "急促"), ("seed", "43"), ("cfg_value", "2.2"), ("temperature", "0.8")] {
            var different = second
            different.parameters[key] = value
            XCTAssertFalse(provider.canBatch(first, with: different), key)
        }
        let unseeded = SpeechRequest(text: "旁白")
        XCTAssertFalse(provider.canBatch(unseeded, with: unseeded))
    }

    func testPackedDecodeKeepsEachLinesRotaryPositionAndMasksLeftPadding() {
        MLXRandom.seed(23)
        let cfg = config()
        let model = SVoxMiniCPMModel(cfg)
        let lengths = [3, 7]
        let prefixes = lengths.map { MLXRandom.normal([1, $0, cfg.hiddenSize]) }
        let rows = prefixes.map { prefix -> [SVoxKVCache] in
            let cache = model.layers.map { _ in SVoxKVCache() }
            eval(model(inputsEmbeds: prefix, cache: cache))
            return cache
        }
        let batch = model.layers.indices.map { i in SVoxKVCache.combining(rows.map { $0[i] }) }
        let padding = [4, 0]
        for _ in 0..<3 {
            let step = MLXRandom.normal([2, 1, cfg.hiddenSize])
            let expected = concatenated(rows.enumerated().map { row, cache in
                model(inputsEmbeds: step[row..<(row + 1)], cache: cache)
            }, axis: 0)
            let columns = MLXArray(0..<(batch[0].offset + 1)).reshaped(1, 1, 1, -1)
            let mask = columns .>= MLXArray(padding.map(Int32.init)).reshaped(2, 1, 1, 1)
            let output = model(inputsEmbeds: step, mask: mask, cache: batch, leftPadding: padding)
            assertClose(output, expected, tolerance: 1e-4)
        }
        let kept = MLXArray([Int32(0)])
        for layer in batch { layer.retainBatchRows(kept) }
        let step = MLXRandom.normal([1, 1, cfg.hiddenSize])
        let expected = model(inputsEmbeds: step, cache: rows[0])
        let columns = MLXArray(0..<(batch[0].offset + 1)).reshaped(1, 1, 1, -1)
        let output = model(inputsEmbeds: step, mask: columns .>= padding[0], cache: batch, leftPadding: [padding[0]])
        assertClose(output, expected, tolerance: 1e-4)
    }

    private func referenceEuler(_ x: MLXArray, estimator: SVoxCPMLocDiT, span: [Float],
                                mu: MLXArray, cond: MLXArray, cfg: Float, zeroStar: Bool,
                                meanMode: Bool) -> MLXArray {
        let b = x.dim(0)
        var result = x, t = span[0]
        for j in 1 ..< span.count {
            let dt = t - span[j]
            if !zeroStar || j > max(1, Int(Float(span.count) * 0.04)) {
                let batch = MLXArray.ones([2 * b])
                let out = estimator(concatenated([result, result]),
                                    mu: concatenated([mu, .zeros(like: mu)]), t: batch * t,
                                    cond: concatenated([cond, cond]), dt: batch * (meanMode ? dt : 0))
                let pos = out[..<b], neg = out[b...]
                var baseline = neg
                if zeroStar {
                    let p = pos.reshaped(b, -1), q = neg.reshaped(b, -1)
                    let ratio = (p * q).sum(axis: 1) / ((q * q).sum(axis: 1) + 1e-8)
                    baseline = neg * ratio.reshaped(b, 1, 1)
                }
                result = result - dt * (baseline + cfg * (pos - baseline))
            }
            t -= dt
        }
        return result
    }

    func testEulerMatchesUncompiledEstimatorAndSeededSample() throws {
        MLXRandom.seed(21)
        let x = MLXRandom.normal([2, 4, 3]), cond = MLXRandom.normal([2, 4, 5])
        for meanMode in [false, true] {
            let estimator = SVoxCPMLocDiT(config(), inChannels: 4, conditioning: meanMode ? .summed : .tokens)
            let solver = SVoxUnifiedCFM(inChannels: 4, cfmParams: .init(), estimator: estimator, meanMode: meanMode)
            let mu = MLXRandom.normal([2, meanMode ? 32 : 64])
            // One active step, a nonuniform custom schedule, and both CFG branches.
            for span: [Float] in [[1, 0], [1, 0.83, 0.37, 0]] {
                for zeroStar in [true, false] {
                    for cfg: Float in [0.75, 2] {
                        let output = solver.solveEuler(x, tSpan: MLXArray(span), mu: mu, cond: cond,
                                                       cfgValue: cfg, useCfgZeroStar: zeroStar)
                        let reference = referenceEuler(x, estimator: estimator, span: span, mu: mu, cond: cond,
                                                       cfg: cfg, zeroStar: zeroStar, meanMode: meanMode)
                        assertClose(output, reference, tolerance: 1e-5)
                    }
                }
            }
            func sample() -> MLXArray {
                MLXRandom.seed(135)
                return solver.sample(mu: mu, nTimesteps: 7, patchSize: 3, cond: cond, temperature: 0.8, cfgValue: 1.5)
            }
            let first = sample()
            eval(first)
            XCTAssertTrue(first.asArray(Float.self).allSatisfy(\.isFinite))
            XCTAssertEqual(first.asArray(Float.self), sample().asArray(Float.self))
            let projection = estimator.timeMlp.linear2
            try projection.update(parameters: ModuleParameters.unflattened([
                "bias": projection.bias! + 2,
            ]), verify: [])
            solver.invalidateCache()
            let reloaded = sample()
            MLXRandom.seed(135)
            let noise = MLXRandom.normal([2, 4, 3]) * 0.8
            let base = MLX.linspace(Float(1), Float(0), count: 8)
            let span = (base + (cos(MLXArray(Float.pi / 2) * base) - 1 + base)).asArray(Float.self)
            let expected = referenceEuler(noise, estimator: estimator, span: span, mu: mu, cond: cond,
                                          cfg: 1.5, zeroStar: true, meanMode: meanMode)
            assertClose(reloaded, expected, tolerance: 1e-5)
            XCTAssertGreaterThan(abs(first - reloaded).max().item(Float.self), 1e-4)
        }
    }
}

extension VoxCPM2OptimizationTests {
    private func tinyModel() -> SonookVoxCPM2Model {
        let config = VoxCPM2Configuration(
            lmConfig: config(), encoderConfig: .init(hiddenDim: 32, ffnDim: 48, numHeads: 4, numLayers: 1),
            ditConfig: .init(hiddenDim: 32, ffnDim: 48, numHeads: 4, numLayers: 1),
            audioVaeConfig: .init(encoderDim: 8, encoderRates: [2], latentDim: 4,
                                  decoderDim: 8, decoderRates: [2], srBinBoundaries: nil),
            patchSize: 2, featDim: 4, scalarQuantizationLatentDim: 8, residualLmNumLayers: 1)
        return SonookVoxCPM2Model(config)
    }

    func testRootWeightReloadRefreshesFusedLayers() throws {
        let model = tinyModel()
        let blocks = [model.baseLM, model.residualLM, model.featEncoder.encoder, model.featDecoder.estimator.decoder]
        let x = MLXArray.ones([1, 1, 32])
        for block in blocks { eval(block.layers[0].mlp(x)) }
        let gates = model.parameters().flattened().filter { $0.0.hasSuffix("layers.0.mlp.gate_proj.weight") }
        XCTAssertEqual(gates.count, blocks.count)
        let zeroGates = Dictionary(uniqueKeysWithValues: gates.map { ($0.0, MLXArray.zeros(like: $0.1)) })
        try model.update(parameters: ModuleParameters.unflattened(zeroGates), verify: [])
        for block in blocks {
            XCTAssertEqual(abs(block.layers[0].mlp(x)).max().item(Float.self), 0)
        }
    }

    func testPrefillMatchesDenseMaskedEncoderInAllModes() {
        MLXRandom.seed(52)
        let model = tinyModel()
        let ref = MLXRandom.normal([1, 3, 2, 4]), prompt = MLXRandom.normal([1, 5, 2, 4])
        let encoded = SonookVoxCPM2EncodedReference(refFeatEmbed: model.encToLmProj(model.featEncoder(ref)),
                                                     promptFeat: prompt[0],
                                                     promptFeatEmbed: model.encToLmProj(model.featEncoder(prompt)))
        let textIDs = [9, 12, 8]
        for (hasRef, continuation) in [(false, false), (true, false), (true, true)] {
            var audio = MLXArray.zeros([1, 4, 2, 4])
            var ids: [Int32] = [9, 12, 8, 101]
            var mask: [Float] = [0, 0, 0, 0]
            if hasRef {
                let zero = MLXArray.zeros([1, 1, 2, 4])
                audio = concatenated([zero, ref, zero, audio], axis: 1)
                ids.insert(contentsOf: [103, 0, 0, 0, 104], at: 0)
                mask.insert(contentsOf: [0, 1, 1, 1, 0], at: 0)
            }
            if continuation {
                audio = concatenated([audio, prompt], axis: 1)
                ids += [0, 0, 0, 0, 0]
                mask += [1, 1, 1, 1, 1]
            }
            let audioMask = MLXArray(mask).reshaped(1, -1, 1)
            let audioEmbed = model.encToLmProj(model.featEncoder(audio)) * audioMask
            let textEmbed = model.baseLM.embedTokens!(MLXArray(ids)[.newAxis]) * Float(model.config.lmConfig.scaleEmb)
            let assembled = model.prefillEmbeddings(textIDs: textIDs, reference: hasRef ? encoded : nil,
                                                    continuation: continuation)
            assertClose(assembled.audioMask, audioMask, tolerance: 1e-7)
            assertClose(assembled.audio, audioEmbed, tolerance: 1e-5)
            assertClose(assembled.combined, audioEmbed + textEmbed * (1 - audioMask), tolerance: 1e-5)
        }
    }

    func testAllocatorReuseUntilEighthTurnAndImmediateErrorCleanup() async throws {
        let previousLimit = Memory.cacheLimit
        defer { Memory.cacheLimit = previousLimit }
        let manager = ModelResourceManager(overrideBudgetBytes: 128 * 1024 * 1024)
        MemoryProbe.clearMLXCache()
        for count in 1...8 {
            try await manager.withGPUTurn(priority: .background) {
                eval(MLXArray.ones([128 * 1024]))
            }
            let clears = await manager.cacheClearCount
            if count == 8 {
                XCTAssertEqual(clears, 1)
            } else {
                XCTAssertEqual(clears, 0)
                XCTAssertGreaterThan(Memory.cacheMemory, 0)
            }
        }
        do {
            try await manager.withGPUTurn(priority: .background) {
                eval(MLXArray.ones([128 * 1024]))
                throw CancellationError()
            } as Void
        } catch is CancellationError {}
        let clearsAfterError = await manager.cacheClearCount
        XCTAssertEqual(clearsAfterError, 2)
    }

    #if os(macOS)
    func testActivityAssertionAcrossQueuedTurnsAndErrors() async throws {
        let previousLimit = Memory.cacheLimit
        defer { Memory.cacheLimit = previousLimit }
        let manager = ModelResourceManager(overrideBudgetBytes: 64 * 1024 * 1024)
        XCTAssertEqual(Memory.cacheLimit, 8 * 1024 * 1024)
        let idle = await manager.hasActiveSystemActivityAssertion
        XCTAssertFalse(idle)
        let (entered, signalEntered) = AsyncStream<Void>.makeStream()
        let (unblock, release) = AsyncStream<Void>.makeStream()
        let first = Task {
            try await manager.withGPUTurn(priority: .background) {
                signalEntered.finish()
                for await _ in unblock {}
            }
        }
        for await _ in entered {}
        let active = await manager.hasActiveSystemActivityAssertion
        XCTAssertTrue(active)
        let second = Task {
            try await manager.withGPUTurn(priority: .interactive) {
                let handedOff = await manager.hasActiveSystemActivityAssertion
                XCTAssertTrue(handedOff)
                throw CancellationError()
            } as Void
        }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while await manager.snapshot().waitingInteractiveCount == 0 && clock.now < deadline {
            await Task.yield()
        }
        let queued = await manager.snapshot().waitingInteractiveCount
        XCTAssertEqual(queued, 1)
        release.finish()
        try await first.value
        do {
            try await second.value
            XCTFail("Expected the queued inference to throw")
        } catch is CancellationError {}
        let released = await manager.hasActiveSystemActivityAssertion
        XCTAssertFalse(released)

        let entry = ModelRegistryEntry(modelID: "too-large", kind: .tts, providerID: "voxcpm2-mlx",
                                       localPath: "", estimatedPeakBytes: UInt64.max, registeredAtISO8601: "")
        do {
            try await manager.withTTSLease(entry: entry) { _ in XCTFail("Over-budget model loaded") }
            XCTFail("Expected model load failure")
        } catch ModelRuntimeError.insufficientMemoryBudget {}
        let afterLoadError = await manager.hasActiveSystemActivityAssertion
        XCTAssertFalse(afterLoadError)
    }
    #endif
}
