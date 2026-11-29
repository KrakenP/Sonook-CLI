import AudioCore
import Foundation
import Testing

@Suite struct WorkspaceMaintenanceContractTests {
    private func checkWireFormat<T: Codable & Equatable>(_ value: T, keys: Set<String>) throws {
        let encoded = try JSONEncoder().encode(value)
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(Set(object.keys) == keys.union(["schema_version"]))
        #expect(object["schema_version"] as? Int == 1)
        #expect(try JSONDecoder().decode(T.self, from: encoded) == value)
        object["schema_version"] = 2
        let future = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(T.self, from: future) }
    }

    @Test func reportsHaveStableVersionedJSON() throws {
        try checkWireFormat(ProjectDeletionReport(projectID: "a", projectName: "Book", deletedOutputDirectory: true,
            removedOrphanAssetFiles: 1, reclaimedBytes: 1024),
            keys: ["project_id", "project_name", "deleted_output_directory", "removed_orphan_asset_files", "reclaimed_bytes"])
        try checkWireFormat(WorkspaceStorageSummary(workspacePath: "workspace", projectCount: 1, databaseBytes: 1,
            assetsBytes: 2, outputsBytes: 3, modelsBytes: 4, tempBytes: 5),
            keys: ["workspace_path", "project_count", "database_bytes", "assets_bytes", "outputs_bytes", "models_bytes", "temp_bytes", "total_bytes"])
        try checkWireFormat(TempCleanupReport(removedFiles: 2, reclaimedBytes: 5), keys: ["removed_files", "reclaimed_bytes"])
        try checkWireFormat(ModelRemoteFile(relativePath: "config.json", byteSize: 0), keys: ["relative_path", "byte_size"])
    }

    @Test func recommendedModelsMapBothSourcesToTheCorrectRuntimeSlot() throws {
        let models = RecommendedModelCatalog.defaultModels
        #expect(models.map(\.id) == ["llm", "vd", "tts", "asr"])
        #expect(models.map(\.defaultModelID) == ["qwen3.5-9b", "qwen3-vd", "voxcpm2-8bit", "qwen3-asr"])
        #expect(models.map(\.kind) == [.llm, .tts, .tts, .asr])
        #expect(models.map(\.providerID) == ["mlx-swift-lm", "qwen3-tts-voice-design", "voxcpm2-mlx", "qwen3-asr-mlx"])
        #expect(models.map(\.estimatedPeakMiB) == [6144, 11264, 10752, 4608])
        #expect(models.map(\.approximateDiskGiB) == [5.5, 4.4, 3.3, 4.5])
        #expect(models.map(\.quantization) == ["4bit", "bf16", "8bit", "bf16"])
        for source in ModelDownloadSource.allCases {
            #expect(models.map { $0.repoID(for: source) } == [
                "mlx-community/Qwen3.5-9B-MLX-4bit", "mlx-community/Qwen3-TTS-12Hz-1.7B-VoiceDesign-bf16",
                "mlx-community/VoxCPM2-8bit", "Qwen/Qwen3-ASR-1.7B"
            ])
        }
        for model in models {
            let alias = ModelRegistryEntry(modelID: "local", kind: model.kind, providerID: model.providerID,
                localPath: "local", estimatedPeakBytes: 1, registeredAtISO8601: "today")
            #expect(models.filter { $0.matches(alias) } == [model])
            #expect(model.license == "Apache-2.0" && !model.requiredFileHints.isEmpty)
            try checkWireFormat(model, keys: ["id", "default_model_id", "display_name", "role_summary", "kind", "provider_id",
                "quantization", "license", "estimated_peak_mib", "approximate_disk_gib", "hugging_face_repo_id", "model_scope_repo_id", "required_file_hints"])
        }
    }
}
