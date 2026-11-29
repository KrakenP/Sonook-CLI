import AudioCore
import AudioRenderKit
import Foundation
import ModelRuntime
import SpeechKit

protocol InteractiveSpeechProviding: Sendable {
    func synthesize(_ request: SpeechRequest, using entry: ModelRegistryEntry) async throws -> SynthesizedAudio
    func transcribe(_ request: ASRRequest, using entry: ModelRegistryEntry) async throws -> TranscriptResult
}

extension ModelResourceManager: InteractiveSpeechProviding {
    func synthesize(_ request: SpeechRequest, using entry: ModelRegistryEntry) async throws -> SynthesizedAudio {
        try await withTTSLease(entry: entry, priority: .interactive) { try await $0.synthesize(request) }
    }

    func transcribe(_ request: ASRRequest, using entry: ModelRegistryEntry) async throws -> TranscriptResult {
        try await withASRLease(entry: entry, priority: .interactive) { try await $0.transcribe(request) }
    }
}

extension SonookEngine {
    private func voiceStudioCatalog(projectID: String) async throws -> (ProjectRecord, CharacterVoiceCatalog) {
        guard let project = try await store.project(id: projectID) else {
            throw EngineSDKError.projectNotFound(projectID)
        }
        guard let catalog = try await store.loadCatalog(projectID: projectID) else {
            throw EngineSDKError.invalidInput("Character catalog missing for project \(projectID)")
        }
        return (project, catalog)
    }

    public func previewCharacterVoice(
        projectID: String, characterID: String, voiceDesignPrompt: String, auditionText: String? = nil,
        auditionTTSModelID: String? = nil, seed: UInt64 = 42,
        progress: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> VoiceAuditionPreview {
        let (project, catalog) = try await voiceStudioCatalog(projectID: projectID)
        guard var card = catalog.cards.first(where: { $0.characterID == characterID }) else {
            throw EngineSDKError.invalidInput("Character '\(characterID)' not found")
        }
        card.voiceDesignPrompt = voiceDesignPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !card.voiceDesignPrompt.isEmpty else { throw EngineSDKError.invalidInput("Voice design prompt is empty") }
        let entry = try await resolveModelEntry(explicitID: auditionTTSModelID ?? project.options.preferredAuditionTTSModelID,
                                                kind: .tts, preferProviderContaining: "voice-design")
        progress("正在生成角色试听")
        let defaults = SpeechRequestBuilder.buildAuditionRequest(for: card, seed: seed)
        let customText = auditionText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let text = customText.isEmpty ? defaults.auditionText : customText
        var parameters = defaults.request.parameters
        // Studio previews use the explicit direction even for the narrator, who has a fixed automatic-casting prompt.
        parameters["voice_design_prompt"] = card.voiceDesignPrompt
        try Task.checkCancellation()
        let request = SpeechRequest(text: text, parameters: parameters, policy: defaults.request.policy)
        let audio = try await interactiveSpeech.synthesize(request, using: entry)
        try Task.checkCancellation()
        let wav = try PCMCodec.encodeWAVData(samples: audio.pcmSamples, sampleRate: audio.sampleRate)
        let asset = try await store.commitBytes(wav, projectID: projectID, kind: .voiceAudition, fileExtension: "wav",
            sampleRate: audio.sampleRate, frameCount: audio.frameCount,
            provenance: .init(characterID: card.characterID, providerID: entry.providerID, modelID: entry.modelID,
                              modelRevision: entry.revision))
        let url = try await store.resolveFileURL(for: asset.assetID)
        return VoiceAuditionPreview(projectID: projectID, characterID: card.characterID, previewAssetID: asset.assetID,
            previewFilePath: url.path, fileSHA256: asset.fileSHA256, voiceDesignPrompt: card.voiceDesignPrompt,
            auditionText: text, sampleRate: audio.sampleRate, durationSeconds: Double(audio.frameCount) / Double(audio.sampleRate),
            providerID: entry.providerID, modelID: entry.modelID, seed: seed)
    }

    public func updateCharacterVoiceCard(
        projectID: String, characterID: String, expectedCatalogRevision: Int, voiceDesignPrompt: String? = nil,
        locked: Bool? = nil, adoptPreview: VoiceAuditionPreview? = nil
    ) async throws -> CharacterVoiceUpdateReport {
        let (project, catalog) = try await voiceStudioCatalog(projectID: projectID)
        func conflict(_ actual: Int) -> EngineSDKError {
            .invalidInput("Catalog revision mismatch: expected \(expectedCatalogRevision), actual \(actual)")
        }
        guard catalog.revision == expectedCatalogRevision else { throw conflict(catalog.revision) }
        guard let index = catalog.cards.firstIndex(where: { $0.characterID == characterID }) else {
            throw EngineSDKError.invalidInput("Character '\(characterID)' not found")
        }
        let original = catalog.cards[index]
        var card = original
        if let preview = adoptPreview {
            guard preview.projectID == projectID, preview.characterID == characterID,
                  let asset = try await store.asset(id: preview.previewAssetID), asset.projectID == projectID,
                  asset.kind == .voiceAudition, asset.fileExtension == "wav", asset.provenance.characterID == characterID,
                  asset.fileSHA256 == preview.fileSHA256, try await store.verifyAssetIntegrity(assetID: asset.assetID) else {
                throw EngineSDKError.invalidInput("Preview must reference an intact audition for this project and character")
            }
            guard preview.sampleRate > 0, preview.durationSeconds.isFinite, preview.durationSeconds > 0,
                  asset.sampleRate.map({ $0 == preview.sampleRate }) != false,
                  asset.frameCount.map({ Double($0) / Double(preview.sampleRate) == preview.durationSeconds }) != false,
                  asset.provenance.providerID.map({ $0 == preview.providerID }) != false,
                  asset.provenance.modelID.map({ $0 == preview.modelID }) != false else {
                throw EngineSDKError.invalidInput("Preview metadata does not match the stored audition")
            }
            card.timbreAnchor = VoiceTimbreAnchor(anchorID: UUID().uuidString, assetID: asset.assetID,
                fileSHA256: asset.fileSHA256, generatorProviderID: preview.providerID, generatorModelID: preview.modelID,
                designPrompt: preview.voiceDesignPrompt, auditionText: preview.auditionText, sampleRate: preview.sampleRate,
                durationSeconds: preview.durationSeconds, createdAtISO8601: ISO8601DateFormatter().string(from: Date()))
            card.voiceDesignPrompt = preview.voiceDesignPrompt
        } else if let prompt = voiceDesignPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
            card.voiceDesignPrompt = prompt
        }
        if let locked { card.locked = locked }

        var updated = catalog
        if card != original {
            guard card.revision < Int.max, catalog.revision < Int.max else { throw VoiceCatalogError.revisionOverflow }
            card.revision += 1
            var cards = catalog.cards
            cards[index] = card
            updated = CharacterVoiceCatalog(projectID: projectID, revision: catalog.revision + 1, cards: cards)
        }

        // Plan against the exact revision being committed. A conflicting edit fails the conditional write below.
        let plan: CacheInvalidationPlan?
        do {
            plan = try await planCacheInvalidation(project: project, catalog: updated)
        } catch EngineSDKError.sourceNotImported {
            plan = nil
        } catch EngineSDKError.modelNotConfigured {
            plan = nil
        }
        if let actual = try await store.saveCatalog(updated, replacingRevision: expectedCatalogRevision) {
            throw conflict(actual)
        }
        let voiceChanged = card.timbreAnchor != original.timbreAnchor ||
            (card.timbreAnchor == nil && card.voiceDesignPrompt != original.voiceDesignPrompt)
        let affected = (plan?.entries ?? []).filter {
            voiceChanged && $0.needsResynthesis && updated.resolveCharacter(namedOrAliased: $0.speakerID)?.characterID == characterID
        }
        var chapters = Set<String>()
        return CharacterVoiceUpdateReport(projectID: projectID, characterID: characterID, catalogRevision: updated.revision,
            card: card, affectedSegmentIDs: affected.map(\.segmentID),
            affectedChapterIDs: affected.map(\.chapterID).filter { chapters.insert($0).inserted },
            reusableSegmentCount: plan?.reusableSegments ?? 0, totalSegmentCount: plan?.totalSegments ?? 0)
    }

    public func rebuildSegmentsAndReexport(
        projectID: String, segmentIDs: [String], format: ExportFormat = .m4a, seed: UInt64 = 42,
        onEvent: (@Sendable (BuildProgressEvent) -> Void)? = nil
    ) async throws -> SelectiveRebuildReport {
        guard try await store.project(id: projectID) != nil else { throw EngineSDKError.projectNotFound(projectID) }
        var seen = Set<String>()
        let requested = segmentIDs.filter { seen.insert($0).inserted }
        var swapped: [String] = []
        var needsReview: [String] = []
        var retained: [String: String] = [:]
        for (index, id) in requested.enumerated() {
            try Task.checkCancellation()
            onEvent?(.init(stage: .synthesizing, subphase: "rebuild", completed: index, total: requested.count,
                           message: "正在重新合成片段 \(id)"))
            try Task.checkCancellation()
            let result = try await regenerateSegment(projectID: projectID, segmentID: id, seed: seed, allowNeedsReviewSwap: false)
            if result.swapped { swapped.append(id) }
            if !result.swapped || result.newStatus == .needsReview { needsReview.append(id) }
            if !result.swapped { retained[id] = result.previousAssetID }
        }
        try Task.checkCancellation()
        let verification = try await verifyProject(projectID: projectID)
        try Task.checkCancellation()
        let preserved = Set(verification.chapters.flatMap(\.segments).filter {
            $0.exportEligible && retained[$0.segmentID] == $0.audioAssetID
        }.map(\.segmentID))
        let export: BookExportReport?
        if verification.exportReady {
            onEvent?(.init(stage: .exporting, message: "正在导出 \(format.rawValue.uppercased())"))
            try Task.checkCancellation()
            export = try await exportBook(projectID: projectID, format: format)
        } else {
            export = nil
        }
        return SelectiveRebuildReport(projectID: projectID, requestedSegmentIDs: requested, swappedSegmentIDs: swapped,
            needsReviewSegmentIDs: needsReview, preservedSegmentIDs: requested.filter(preserved.contains),
            exportPath: export?.outputPath, timelinePath: export?.timelinePath, exportReady: verification.exportReady,
            blockingSegmentIDs: verification.blockingSegmentIDs)
    }
}
