public enum ModelDownloadSource: String, Codable, CaseIterable, Identifiable, Sendable {
    case modelScope = "modelscope"
    case huggingFace = "huggingface"

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .modelScope: "ModelScope"
        case .huggingFace: "Hugging Face"
        }
    }
    public var description: String {
        switch self {
        case .modelScope: "Download from modelscope.cn"
        case .huggingFace: "Download from huggingface.co"
        }
    }
}

public struct RecommendedModelDescriptor: Codable, Equatable, Identifiable, Sendable {
    private var version = SchemaVersion.v1
    public var schemaVersion: Int { version.rawValue }
    public let id: String
    public let defaultModelID: String
    public let displayName: String
    public let roleSummary: String
    public let kind: ModelKind
    public let providerID: String
    public let quantization: String
    public let license: String
    public let estimatedPeakMiB: Int
    public let approximateDiskGiB: Double
    public let huggingFaceRepoID: String
    public let modelScopeRepoID: String
    public let requiredFileHints: [String]

    public init(id: String, defaultModelID: String, displayName: String, roleSummary: String, kind: ModelKind,
                providerID: String, quantization: String, license: String, estimatedPeakMiB: Int,
                approximateDiskGiB: Double, huggingFaceRepoID: String, modelScopeRepoID: String,
                requiredFileHints: [String]) {
        self.id = id
        self.defaultModelID = defaultModelID
        self.displayName = displayName
        self.roleSummary = roleSummary
        self.kind = kind
        self.providerID = providerID
        self.quantization = quantization
        self.license = license
        self.estimatedPeakMiB = estimatedPeakMiB
        self.approximateDiskGiB = approximateDiskGiB
        self.huggingFaceRepoID = huggingFaceRepoID
        self.modelScopeRepoID = modelScopeRepoID
        self.requiredFileHints = requiredFileHints
    }

    public func repoID(for source: ModelDownloadSource) -> String {
        source == .modelScope ? modelScopeRepoID : huggingFaceRepoID
    }

    /// A compatible manual registration can use its own model ID.
    public func matches(_ entry: ModelRegistryEntry) -> Bool {
        entry.kind == kind && entry.providerID == providerID
    }

    enum CodingKeys: String, CodingKey {
        case version = "schema_version", id, defaultModelID = "default_model_id", displayName = "display_name"
        case roleSummary = "role_summary", kind, providerID = "provider_id", quantization, license
        case estimatedPeakMiB = "estimated_peak_mib", approximateDiskGiB = "approximate_disk_gib"
        case huggingFaceRepoID = "hugging_face_repo_id", modelScopeRepoID = "model_scope_repo_id"
        case requiredFileHints = "required_file_hints"
    }
}

public enum RecommendedModelCatalog: Sendable {
    public static let defaultModels: [RecommendedModelDescriptor] = [
        model("qwen4", "Qwen4-35B-A3B-oQ4e-mtp", "Qwen4 35B-A3B MTP", "Smart dubbing direction with the local oMLX runtime", .llm,
              "omlx-qwen4-text", "oQ4e", 36000, 32.8, "mlx-community/Qwen4-35B-A3B-oQ4e-mtp",
              requiredFiles: ["config.json", "tiktoken.model", "tokenizer_config.json", "*.safetensors"]),
        model("breeze", "Breeze-TTS-2-mlx-8bit", "Breeze TTS 2", "Voice references and expressive dialogue", .tts,
              "breeze-tts-mlx", "8bit", 13000, 4.3, "mlx-community/Breeze-TTS-2-mlx-8bit",
              license: "BreezeBlue Research and Non-Commercial License",
              requiredFiles: ["config.json", "model.safetensors", "audio_tokenizer/config.json", "audio_tokenizer/model.safetensors"]),
        model("tts", "voxcpm2-8bit", "VoxCPM2", "Narration and character speech synthesis", .tts,
              "voxcpm2-mlx", "8bit", 10752, 3.3, "mlx-community/VoxCPM2-8bit"),
        model("asr", "qwen3-asr", "Qwen3 ASR", "Speech transcription for quality checks", .asr,
              "qwen3-asr-mlx", "bf16", 4608, 4.5, "Qwen/Qwen3-ASR-1.7B"),
        model("llm", "qwen3.5-9b", "Qwen3.5 9B", "Script analysis and dialogue attribution", .llm,
              "mlx-swift-lm", "4bit", 6144, 5.5, "mlx-community/Qwen3.5-9B-MLX-4bit"),
        model("vd", "qwen3-vd", "Qwen3 TTS VoiceDesign", "Character voice design and auditions", .tts,
              "qwen3-tts-voice-design", "bf16", 11264, 4.4, "mlx-community/Qwen3-TTS-12Hz-1.7B-VoiceDesign-bf16")
    ]

    private static func model(_ slot: String, _ modelID: String, _ name: String, _ role: String, _ kind: ModelKind,
                              _ provider: String, _ quantization: String, _ peak: Int, _ disk: Double,
                              _ repo: String, license: String = "Apache-2.0",
                              requiredFiles: [String] = ["config.json", "*.safetensors"]) -> RecommendedModelDescriptor {
        RecommendedModelDescriptor(id: slot, defaultModelID: modelID, displayName: name, roleSummary: role,
            kind: kind, providerID: provider, quantization: quantization, license: license,
            estimatedPeakMiB: peak, approximateDiskGiB: disk, huggingFaceRepoID: repo, modelScopeRepoID: repo,
            requiredFileHints: requiredFiles)
    }
}

public enum ModelDownloadPhase: String, Codable, Equatable, Sendable {
    case fetchingManifest, downloading, verifying, registering, completed
}

public struct ModelDownloadProgress: Equatable, Sendable {
    public var schemaVersion: Int { SchemaVersion.v1.rawValue }
    public let modelID: String
    public let source: ModelDownloadSource
    public let phase: ModelDownloadPhase
    public let currentFileName: String?
    public let completedFiles: Int
    public let totalFiles: Int
    public let downloadedBytes: Int64
    public let totalBytes: Int64
    public let bytesPerSecond: Double

    public init(modelID: String, source: ModelDownloadSource, phase: ModelDownloadPhase, currentFileName: String?,
                completedFiles: Int, totalFiles: Int, downloadedBytes: Int64, totalBytes: Int64, bytesPerSecond: Double) {
        self.modelID = modelID
        self.source = source
        self.phase = phase
        self.currentFileName = currentFileName
        self.completedFiles = completedFiles
        self.totalFiles = totalFiles
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.bytesPerSecond = bytesPerSecond
    }
}

public struct ModelRemoteFile: Codable, Equatable, Sendable {
    private var version = SchemaVersion.v1
    public var schemaVersion: Int { version.rawValue }
    public let relativePath: String
    public let byteSize: Int64
    public let expectedSHA256: String?

    public init(relativePath: String, byteSize: Int64, expectedSHA256: String? = nil) {
        self.relativePath = relativePath
        self.byteSize = byteSize
        self.expectedSHA256 = expectedSHA256
    }

    enum CodingKeys: String, CodingKey {
        case version = "schema_version", relativePath = "relative_path", byteSize = "byte_size", expectedSHA256 = "expected_sha256"
    }
}
