import AudioCore
import Foundation
import MLX
import MLXAudioCore
import MLXAudioTTS
import MLXRandom

actor MLXBreezeProvider: TTSProvider {
    static let identifier = "breeze-tts-mlx"
    let entry: ModelRegistryEntry
    let directory: URL
    nonisolated let capabilities = TTSCapabilities(parameters: [
        "voice_design_prompt": .anyValue, "ref_audio_path": .anyValue, "ref_text": .anyValue, "control_instruction": .anyValue, "seed": .anyValue
    ])
    private var model: BreezeTTSModel?

    init(entry: ModelRegistryEntry, directory: URL) {
        self.entry = entry
        self.directory = directory
    }

    var isLoaded: Bool { model != nil }
    func load() async throws {
        guard model == nil else { return }
        try Task.checkCancellation()
        model = try await BreezeTTSModel.fromModelDirectory(directory)
    }

    func unload() async {
        model = nil
        MemoryProbe.clearMLXCache()
    }

    func synthesizeAccepted(text: String, parameters: AcceptedParameters) async throws -> SynthesizedAudio {
        guard let model else { throw ProviderCapabilityError.modelNotLoaded }
        try Task.checkCancellation()
        if let seed = parameters["seed"].flatMap(UInt64.init) { MLXRandom.seed(seed) }
        let start = Date()
        let audio: MLXArray
        if let design = parameters["voice_design_prompt"], !design.isEmpty {
            guard parameters["ref_audio_path"] == nil, parameters["ref_text"] == nil, parameters["control_instruction"] == nil else {
                throw ProviderCapabilityError.invalidInput("Breeze 定声只接受音色描述。")
            }
            audio = try await model.generate(text: text, voice: design, refAudio: nil, refText: nil,
                language: "Chinese", generationParameters: model.defaultGenerationParameters)
        } else {
            guard let path = parameters["ref_audio_path"], let transcript = parameters["ref_text"], !transcript.isEmpty else {
                throw ProviderCapabilityError.invalidInput("Breeze 需要角色样音及其逐字稿。")
            }
            let (_, reference) = try loadAudioArray(from: URL(fileURLWithPath: path), sampleRate: model.sampleRate)
            audio = try await model.generate(text: text, voice: parameters["control_instruction"],
                refAudio: reference, refText: transcript, language: nil, generationParameters: model.defaultGenerationParameters)
        }
        let samples = audio.asArray(Float.self)
        try Task.checkCancellation()
        return try SynthesizedAudio(pcmSamples: samples, sampleRate: model.sampleRate, metrics: .init(
            providerID: Self.identifier, modelID: entry.modelID, modelRevision: entry.revision,
            inferenceDurationMs: Date().timeIntervalSince(start) * 1000,
            audioDurationSeconds: Double(samples.count) / Double(model.sampleRate)))
    }
}
