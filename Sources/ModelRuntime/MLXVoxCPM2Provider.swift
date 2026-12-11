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

    package nonisolated func canBatch(_ first: SpeechRequest, with next: SpeechRequest) -> Bool {
        guard first.parameters["seed"].flatMap(UInt64.init) != nil else { return false }
        return first.parameters.filter { $0.key != "max_tokens" } == next.parameters.filter { $0.key != "max_tokens" }
    }

    package func synthesizeBatch(_ requests: [SpeechRequest]) throws -> [SynthesizedAudio] {
        guard let first = requests.first, requests.dropFirst().allSatisfy({ canBatch(first, with: $0) }) else {
            throw ProviderCapabilityError.invalidInput("VoxCPM2 batch requires matching seed and conditioning")
        }
        let prepared = try requests.map { try prepareSpeech($0) }
        var results = try render(zip(requests, prepared).map { ($0.0.text, $0.1.0) })
        for index in results.indices { results[index].metrics.degradations += prepared[index].1 }
        return results
    }

    public func synthesizeAccepted(text: String, parameters: AcceptedParameters) async throws -> SynthesizedAudio {
        try render([(text, parameters)])[0]
    }

    private func render(_ inputs: [(String, AcceptedParameters)]) throws -> [SynthesizedAudio] {
        let parameters = inputs[0].1
        guard let model else {
            throw ProviderCapabilityError.modelNotLoaded
        }
        if Task.isCancelled { throw ProviderCapabilityError.cancelled }

        if let seed = parameters["seed"].flatMap(UInt64.init) {
            MLXRandom.seed(seed)
        }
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

        // Ultimate cloning appends the reference transcript. Controlled cloning
        // places the instruction before the target text with no transcript prefix.
        let instruction = encodedRef == nil ? parameters["voice_design_prompt"] : parameters["control_instruction"]
        let prefix = instruction?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let transcript = encodedRef != nil && prefix.isEmpty ? parameters["ref_text"] : nil
        let lines = inputs.map { text, settings in
            SonookVoxCPM2Model.Line(text: prefix.isEmpty ? text : "(\(prefix))\(text)",
                maxTokens: settings["max_tokens"].flatMap(Int.init) ?? max(220, text.count * 6))
        }
        let start = Date()
        let audio = try model.generate(lines: lines, encodedReference: encodedRef,
                                       refText: transcript, temperature: temperature, cfgValue: cfgValue)
        let elapsedMs = Date().timeIntervalSince(start) * 1000
        let buffers = audio.map { $0.asArray(Float.self) }
        if Memory.cacheMemory > ModelResourceManager.cacheClearThreshold {
            MemoryProbe.clearMLXCache()
        }
        let mem = MemoryProbe.currentProcessMemory()
        let load = lastLoadDurationMs
        lastLoadDurationMs = nil
        let totalFrames = buffers.reduce(0) { $0 + $1.count }
        return try buffers.enumerated().map { index, samples in
            // Attribute a group's measured wall time once across the produced frames.
            let elapsed = buffers.count == 1 ? elapsedMs : elapsedMs * Double(samples.count) / Double(max(1, totalFrames))
            let metrics = InferenceMetrics(providerID: providerID, modelID: modelID, modelRevision: modelRevision,
                loadDurationMs: index == 0 ? load : nil, inferenceDurationMs: elapsed,
                audioDurationSeconds: Double(samples.count) / Double(model.sampleRate),
                peakResidentBytes: max(mem.physFootprint, mem.resident))
            return try SynthesizedAudio(pcmSamples: samples, sampleRate: model.sampleRate, metrics: metrics)
        }
    }
}

extension MLXVoxCPM2Provider: BatchSpeechProvider {}
