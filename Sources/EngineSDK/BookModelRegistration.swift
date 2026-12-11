import AudioCore
import Foundation

extension SonookEngine {
    /// Registers a supported local checkpoint without replacing a different book's model binding.
    public func registerBookModel(directory: URL, kind: ModelKind) async throws -> ModelRegistryEntry {
        let folder = directory.resolvingSymlinksInPath()
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        let weights = files.filter { $0.pathExtension == "safetensors" }
        guard !weights.isEmpty else { throw EngineSDKError.invalidInput("请选择含有 safetensors 权重的模型文件夹") }
        let data = try Data(contentsOf: folder.appendingPathComponent("config.json"))
        guard let config = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let architecture = (config["model_type"] ?? config["architecture"]) as? String else {
            throw EngineSDKError.invalidInput("无法识别模型的 config.json")
        }
        let provider: String
        switch (kind, architecture) {
        case (.llm, "qwen4_moe"): provider = "omlx-qwen4-text"
        case (.llm, "qwen3_5"), (.llm, "qwen3_5_moe"), (.llm, "qwen3"), (.llm, "qwen2"): provider = "mlx-swift-lm"
        case (.tts, "breeze_tts"): provider = "breeze-tts-mlx"
        case (.tts, "voxcpm2"): provider = "voxcpm2-mlx"
        default: throw EngineSDKError.invalidInput("该模型（\(architecture)）尚未支持此用途")
        }
        if let existing = try await listModels(kind: kind).first(where: { URL(fileURLWithPath: $0.localPath).resolvingSymlinksInPath() == folder && $0.providerID == provider }) {
            return existing
        }
        let id = folder.lastPathComponent
        if let existing = try await store.model(id: id), FileManager.default.fileExists(atPath: existing.localPath) {
            throw EngineSDKError.invalidInput("已有同名模型，请使用不同名称的文件夹")
        }
        let bytes = try weights.reduce(Int64(0)) { try $0 + Int64($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        let peak = Int(bytes / (1024 * 1024)) + (kind == .tts ? 6144 : 3072)
        return try await registerModel(modelID: id, kind: kind, providerID: provider, localPath: folder.path,
            license: architecture == "breeze_tts" ? "BreezeBlue Research and Non-Commercial License" : "See local model license",
            estimatedPeakMiB: peak)
    }
}
