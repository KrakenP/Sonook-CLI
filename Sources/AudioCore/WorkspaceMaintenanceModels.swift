public struct ProjectDeletionReport: Sendable, Codable, Equatable {
    private var version = SchemaVersion.v1
    public var schemaVersion: Int { version.rawValue }
    public let projectID: String
    public let projectName: String
    public let deletedOutputDirectory: Bool
    public let removedOrphanAssetFiles: Int
    public let reclaimedBytes: Int64

    public init(projectID: String, projectName: String, deletedOutputDirectory: Bool,
                removedOrphanAssetFiles: Int, reclaimedBytes: Int64) {
        self.projectID = projectID
        self.projectName = projectName
        self.deletedOutputDirectory = deletedOutputDirectory
        self.removedOrphanAssetFiles = removedOrphanAssetFiles
        self.reclaimedBytes = reclaimedBytes
    }

    enum CodingKeys: String, CodingKey {
        case version = "schema_version", projectID = "project_id", projectName = "project_name"
        case deletedOutputDirectory = "deleted_output_directory", removedOrphanAssetFiles = "removed_orphan_asset_files"
        case reclaimedBytes = "reclaimed_bytes"
    }
}

public struct WorkspaceStorageSummary: Sendable, Codable, Equatable {
    private var version = SchemaVersion.v1
    public var schemaVersion: Int { version.rawValue }
    public let workspacePath: String
    public let projectCount: Int
    public let databaseBytes: Int64
    public let assetsBytes: Int64
    public let outputsBytes: Int64
    public let modelsBytes: Int64
    public let tempBytes: Int64
    public var totalBytes: Int64 { databaseBytes + assetsBytes + outputsBytes + modelsBytes + tempBytes }

    private enum DerivedKey: String, CodingKey { case totalBytes = "total_bytes" }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version)
        try values.encode(workspacePath, forKey: .workspacePath)
        try values.encode(projectCount, forKey: .projectCount)
        try values.encode(databaseBytes, forKey: .databaseBytes)
        try values.encode(assetsBytes, forKey: .assetsBytes)
        try values.encode(outputsBytes, forKey: .outputsBytes)
        try values.encode(modelsBytes, forKey: .modelsBytes)
        try values.encode(tempBytes, forKey: .tempBytes)
        var derived = encoder.container(keyedBy: DerivedKey.self)
        try derived.encode(totalBytes, forKey: .totalBytes)
    }

    public init(workspacePath: String, projectCount: Int, databaseBytes: Int64, assetsBytes: Int64,
                outputsBytes: Int64, modelsBytes: Int64, tempBytes: Int64) {
        self.workspacePath = workspacePath
        self.projectCount = projectCount
        self.databaseBytes = databaseBytes
        self.assetsBytes = assetsBytes
        self.outputsBytes = outputsBytes
        self.modelsBytes = modelsBytes
        self.tempBytes = tempBytes
    }

    enum CodingKeys: String, CodingKey {
        case version = "schema_version", workspacePath = "workspace_path", projectCount = "project_count"
        case databaseBytes = "database_bytes", assetsBytes = "assets_bytes", outputsBytes = "outputs_bytes"
        case modelsBytes = "models_bytes", tempBytes = "temp_bytes"
    }
}

public struct TempCleanupReport: Sendable, Codable, Equatable {
    private var version = SchemaVersion.v1
    public var schemaVersion: Int { version.rawValue }
    public let removedFiles: Int
    public let reclaimedBytes: Int64

    public init(removedFiles: Int, reclaimedBytes: Int64) {
        self.removedFiles = removedFiles
        self.reclaimedBytes = reclaimedBytes
    }

    enum CodingKeys: String, CodingKey {
        case version = "schema_version", removedFiles = "removed_files", reclaimedBytes = "reclaimed_bytes"
    }
}
