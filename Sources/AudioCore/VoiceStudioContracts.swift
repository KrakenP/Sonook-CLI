public struct VoiceAuditionPreview: Codable, Equatable, Sendable {
    private var version = SchemaVersion.v1
    public var schemaVersion: Int { version.rawValue }
    public let projectID: String
    public let characterID: String
    public let previewAssetID: String
    public var readingSamplePath: String?
    public let previewFilePath: String
    public let fileSHA256: String
    public let voiceDesignPrompt: String
    public let auditionText: String
    public let sampleRate: Int
    public let durationSeconds: Double
    public let providerID: String
    public let modelID: String
    public let seed: UInt64

    public init(projectID: String, characterID: String, previewAssetID: String, previewFilePath: String,
                fileSHA256: String, voiceDesignPrompt: String, auditionText: String, sampleRate: Int,
                durationSeconds: Double, providerID: String, modelID: String, seed: UInt64) {
        self.projectID = projectID
        self.characterID = characterID
        self.previewAssetID = previewAssetID
        self.previewFilePath = previewFilePath
        self.fileSHA256 = fileSHA256
        self.voiceDesignPrompt = voiceDesignPrompt
        self.auditionText = auditionText
        self.sampleRate = sampleRate
        self.durationSeconds = durationSeconds
        self.providerID = providerID
        self.modelID = modelID
        self.seed = seed
    }

    enum CodingKeys: String, CodingKey {
        case version = "schema_version", projectID = "project_id", characterID = "character_id"
        case readingSamplePath = "reading_sample_path"
        case previewAssetID = "preview_asset_id", previewFilePath = "preview_file_path", fileSHA256 = "file_sha256"
        case voiceDesignPrompt = "voice_design_prompt", auditionText = "audition_text", sampleRate = "sample_rate"
        case durationSeconds = "duration_seconds", providerID = "provider_id", modelID = "model_id", seed
    }
}

public struct CharacterVoiceUpdateReport: Codable, Equatable, Sendable {
    private var version = SchemaVersion.v1
    public var schemaVersion: Int { version.rawValue }
    public let projectID: String
    public let characterID: String
    public let catalogRevision: Int
    public let card: CharacterVoiceCard
    public let affectedSegmentIDs: [String]
    public let affectedChapterIDs: [String]
    public let reusableSegmentCount: Int
    public let totalSegmentCount: Int

    public init(projectID: String, characterID: String, catalogRevision: Int, card: CharacterVoiceCard,
                affectedSegmentIDs: [String], affectedChapterIDs: [String], reusableSegmentCount: Int,
                totalSegmentCount: Int) {
        self.projectID = projectID
        self.characterID = characterID
        self.catalogRevision = catalogRevision
        self.card = card
        self.affectedSegmentIDs = affectedSegmentIDs
        self.affectedChapterIDs = affectedChapterIDs
        self.reusableSegmentCount = reusableSegmentCount
        self.totalSegmentCount = totalSegmentCount
    }

    enum CodingKeys: String, CodingKey {
        case version = "schema_version", projectID = "project_id", characterID = "character_id"
        case catalogRevision = "catalog_revision", card, affectedSegmentIDs = "affected_segment_ids"
        case affectedChapterIDs = "affected_chapter_ids", reusableSegmentCount = "reusable_segment_count"
        case totalSegmentCount = "total_segment_count"
    }
}

public struct SelectiveRebuildReport: Codable, Equatable, Sendable {
    private var version = SchemaVersion.v1
    public var schemaVersion: Int { version.rawValue }
    public let projectID: String
    public let requestedSegmentIDs: [String]
    public let swappedSegmentIDs: [String]
    public let needsReviewSegmentIDs: [String]
    public let preservedSegmentIDs: [String]
    public let exportPath: String?
    public let timelinePath: String?
    public let exportReady: Bool
    public let blockingSegmentIDs: [String]

    public init(projectID: String, requestedSegmentIDs: [String], swappedSegmentIDs: [String],
                needsReviewSegmentIDs: [String], preservedSegmentIDs: [String], exportPath: String?,
                timelinePath: String?, exportReady: Bool, blockingSegmentIDs: [String]) {
        self.projectID = projectID
        self.requestedSegmentIDs = requestedSegmentIDs
        self.swappedSegmentIDs = swappedSegmentIDs
        self.needsReviewSegmentIDs = needsReviewSegmentIDs
        self.preservedSegmentIDs = preservedSegmentIDs
        self.exportPath = exportPath
        self.timelinePath = timelinePath
        self.exportReady = exportReady
        self.blockingSegmentIDs = blockingSegmentIDs
    }

    enum CodingKeys: String, CodingKey {
        case version = "schema_version", projectID = "project_id", requestedSegmentIDs = "requested_segment_ids"
        case swappedSegmentIDs = "swapped_segment_ids", needsReviewSegmentIDs = "needs_review_segment_ids"
        case preservedSegmentIDs = "preserved_segment_ids", exportPath = "export_path", timelinePath = "timeline_path"
        case exportReady = "export_ready", blockingSegmentIDs = "blocking_segment_ids"
    }
}
