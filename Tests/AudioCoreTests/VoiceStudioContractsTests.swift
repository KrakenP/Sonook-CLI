import AudioCore
import Foundation
import Testing

@Suite struct VoiceStudioContractsTests {
    private func checkWireFormat<T: Codable & Equatable>(_ value: T, keys: Set<String>) throws {
        let bytes = try JSONEncoder().encode(value)
        var object = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(Set(object.keys) == keys)
        #expect(object["schema_version"] as? Int == 1)
        #expect(try JSONDecoder().decode(T.self, from: bytes) == value)
        object["schema_version"] = 2
        let future = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(T.self, from: future) }
    }

    @Test func previewWireFormat() throws {
        let preview = VoiceAuditionPreview(projectID: "p", characterID: "c", previewAssetID: "a",
            previewFilePath: "a.wav", fileSHA256: "hash", voiceDesignPrompt: "轻快", auditionText: "早安",
            sampleRate: 24000, durationSeconds: 2.5, providerID: "voice-design", modelID: "v", seed: .max)
        try checkWireFormat(preview, keys: ["schema_version", "project_id", "character_id", "preview_asset_id",
            "preview_file_path", "file_sha256", "voice_design_prompt", "audition_text", "sample_rate",
            "duration_seconds", "provider_id", "model_id", "seed"])
    }

    @Test func updateWireFormatAndLegacyAnchor() throws {
        let legacy = """
            {"anchor_id":"a","asset_id":"wav","file_sha256":"hash","generator_provider_id":"provider",
             "generator_model_id":"model","design_prompt":"低沉","audition_text":"早","sample_rate":24000,"created_at":"now"}
            """
        let anchor = try JSONDecoder().decode(VoiceTimbreAnchor.self, from: Data(legacy.utf8))
        #expect(anchor.durationSeconds == nil)
        let card = CharacterVoiceCard(characterID: "c", canonicalName: "林", timbreAnchor: anchor, locked: true)
        let update = CharacterVoiceUpdateReport(projectID: "p", characterID: "c", catalogRevision: 2, card: card,
            affectedSegmentIDs: ["s"], affectedChapterIDs: ["ch"], reusableSegmentCount: 3, totalSegmentCount: 4)
        try checkWireFormat(update, keys: ["schema_version", "project_id", "character_id", "catalog_revision",
            "card", "affected_segment_ids", "affected_chapter_ids", "reusable_segment_count", "total_segment_count"])
    }

    @Test(arguments: [true, false]) func rebuildWireFormat(ready: Bool) throws {
        let report = SelectiveRebuildReport(projectID: "p", requestedSegmentIDs: ["s", "t"], swappedSegmentIDs: ["t"],
            needsReviewSegmentIDs: ["s"], preservedSegmentIDs: ["s"], exportPath: ready ? "book.m4a" : nil,
            timelinePath: ready ? "book.timeline.json" : nil, exportReady: ready, blockingSegmentIDs: ready ? [] : ["u"])
        var keys: Set<String> = ["schema_version", "project_id", "requested_segment_ids", "swapped_segment_ids",
            "needs_review_segment_ids", "preserved_segment_ids", "export_ready", "blocking_segment_ids"]
        if ready { keys.formUnion(["export_path", "timeline_path"]) }
        try checkWireFormat(report, keys: keys)
    }
}
