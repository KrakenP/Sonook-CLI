import AudioCore
import Foundation
import MLX
import MLXAudioCore
import MLXAudioTTS
import MLXRandom

public actor MLXVoxCPM2Provider: TTSProvider {
    public static let providerIdentifier = "voxcpm2-mlx"

    public let providerID = MLXVoxCPM2Provider.providerIdentifier
    public let modelID: String
    public let modelRevision: String
    public let modelDirectory: URL

    public nonisolated let capabilities = TTSCapabilities(parameters: [
        "voice_design_prompt": .anyValue,
        "control_instruction": .anyValue,
        "ref_audio_path": .anyValue,
        "ref_text": .anyValue,
        "cfg_value": .anyValue,
        "max_tokens": .anyValue,
        "temperature": .anyValue,
        "seed": .anyValue
    ])

    private var model: SonookVoxCPM2Model?
    private var stagingDir: URL?
    private var lastLoadDurationMs: Double?
    private var cachedEncodedRef: [String: SonookVoxCPM2EncodedReference] = [:]

    public init(modelDirectory: URL, modelID: String? = nil, modelRevision: String = "local") {
        let resolved = modelDirectory.resolvingSymlinksInPath()
        self.modelDirectory = resolved
        self.modelID = modelID ?? resolved.lastPathComponent
        self.modelRevision = modelRevision
    }

    public var isLoaded: Bool {
        model != nil
    }

    public var sampleRate: Int {
        model?.sampleRate ?? 48_000
    }

    public func load() async throws {
        if model != nil { return }
        if Task.isCancelled { throw ProviderCapabilityError.cancelled }
        let t0 = Date()
        let stage = try StagingDirectoryHelper.createSymlinkStage(from: modelDirectory, prefix: "sonook-voxcpm2-stage")
        stagingDir = stage
        do {
            model = try await SonookVoxCPM2Model.fromModelDirectory(stage)
        } catch {
            try? FileManager.default.removeItem(at: stage)
            stagingDir = nil
            throw error
        }
        lastLoadDurationMs = Date().timeIntervalSince(t0) * 1000.0
    }

    public func unload() async {
        cachedEncodedRef.removeAll()
        model = nil
        if let stage = stagingDir {
            try? FileManager.default.removeItem(at: stage)
            stagingDir = nil
        }
        MemoryProbe.clearMLXCache()
    }

    public func synthesizeAccepted(text: String, parameters: AcceptedParameters) async throws -> SynthesizedAudio {
        guard let model else {
            throw ProviderCapabilityError.modelNotLoaded
        }
        if Task.isCancelled { throw ProviderCapabilityError.cancelled }

        if let seed = parameters["seed"].flatMap(UInt64.init) {
            MLXRandom.seed(seed)
        }
        let maxTokens = parameters["max_tokens"].flatMap(Int.init) ?? max(220, text.count * 6)
        let temperature = parameters["temperature"].flatMap(Float.init) ?? 1.0
        let cfgValue = parameters["cfg_value"].flatMap(Float.init)

        var encodedRef: SonookVoxCPM2EncodedReference?
        if let refPath = parameters["ref_audio_path"], !refPath.isEmpty {
            if let cached = cachedEncodedRef[refPath] {
                encodedRef = cached
            } else {
                let (_, loaded) = try loadAudioArray(from: URL(fileURLWithPath: refPath), sampleRate: model.sampleRate)
                let encoded = try model.encodeReferenceAudio(loaded)
                cachedEncodedRef[refPath] = encoded
                encodedRef = encoded
            }
        }

        let trimmedRefText = parameters["ref_text"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasRefText = (trimmedRefText != nil && !trimmedRefText!.isEmpty)
        let trimmedControl = parameters["control_instruction"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasControl = (trimmedControl != nil && !trimmedControl!.isEmpty)

        // VoxCPM2 mode selection per OpenBMB specification:
        // 1. Ultimate Cloning (`ref_continuation`): refAudio + refText, NO parenthesized control prefix.
        // 2. Controllable Cloning (`reference`): refAudio + `(control_instruction)Target text` (refText omitted so
        //    the parenthesized control tag sits at sequence start rather than mid-continuation).
        // 3. Voice Design / Zero-shot: no refAudio, optional `(voice_design_prompt)Target text`.
        let effectiveText: String
        let effectiveRefText: String?
        if encodedRef != nil {
            if hasControl, let ctrl = trimmedControl {
                effectiveText = "(\(ctrl))\(text)"
                effectiveRefText = nil
            } else if hasRefText {
                effectiveText = text
                effectiveRefText = trimmedRefText
            } else {
                effectiveText = text
                effectiveRefText = nil
            }
        } else if let design = parameters["voice_design_prompt"]?.trimmingCharacters(in: .whitespacesAndNewlines), !design.isEmpty {
            effectiveText = "(\(design))\(text)"
            effectiveRefText = nil
        } else {
            effectiveText = text
            effectiveRefText = nil
        }

        let t0 = Date()
        let audio = try await model.generate(
            text: effectiveText,
            encodedReference: encodedRef,
            refText: effectiveRefText,
            maxTokens: maxTokens,
            temperature: temperature,
            cfgValue: cfgValue
        )
        let elapsedMs = Date().timeIntervalSince(t0) * 1000.0
        let samples = audio.asArray(Float.self)
        let sr = model.sampleRate
        let durationSec = Double(samples.count) / Double(sr)
        // Reclaim transient Metal allocator pool buffers after each segment so long chapters don't balloon phys_footprint.
        MemoryProbe.clearMLXCache()
        let mem = MemoryProbe.currentProcessMemory()
        let loadMs = lastLoadDurationMs
        lastLoadDurationMs = nil

        let metrics = InferenceMetrics(
            providerID: providerID,
            modelID: modelID,
            modelRevision: modelRevision,
            loadDurationMs: loadMs,
            inferenceDurationMs: elapsedMs,
            audioDurationSeconds: durationSec,
            peakResidentBytes: max(mem.physFootprint, mem.resident)
        )
        return try SynthesizedAudio(pcmSamples: samples, sampleRate: sr, metrics: metrics)
    }
}
