import AudioCore
import AudioRenderKit
import CryptoKit
import Foundation
import ModelRuntime
import SpeechKit

extension SonookEngine {
    public func openGuidedBook(sourceURL: URL, title: String, llmID: String, speechID: String,
                               format: ExportFormat) async throws -> ProjectRecord {
        try await openGuidedBook(sourceURL: sourceURL, title: title, llmID: llmID, speechID: speechID,
                                 dubbingMode: nil, format: format)
    }

    public func openGuidedBook(sourceURL: URL, title: String, llmID: String, directorID: String? = nil, dubbingMode: DubbingMode,
                               format: ExportFormat) async throws -> ProjectRecord {
        try await openGuidedBook(sourceURL: sourceURL, title: title, llmID: llmID, directorID: directorID, speechID: nil,
                                 dubbingMode: dubbingMode, format: format)
    }

    private func openGuidedBook(sourceURL: URL, title: String, llmID: String, directorID: String? = nil, speechID: String?,
                                dubbingMode: DubbingMode?, format: ExportFormat) async throws -> ProjectRecord {
        guard sourceURL.isFileURL else { throw EngineSDKError.invalidInput("请选择本机书稿") }
        let draft = Self.newProject(name: title)
        let input = try BookImportInput(fileURL: sourceURL, projectID: draft.projectID)
        let digest = SHA256.hash(data: input.rawData).map { String(format: "%02x", $0) }.joined()
        if let existing = try await findReusableProject(projectName: title, rawSHA256: digest) { return existing.project }
        var project = draft
        project.options.preferredLLMModelID = llmID
        project.options.directorModelID = directorID
        project.options.preferredMainTTSModelID = speechID
        project.options.guidedProduction = GuidedProduction(format: format, dubbingMode: dubbingMode)
        try Task.checkCancellation()
        try await store.saveProject(project)
        _ = try await persistBook(input, projectID: project.projectID)
        return project
    }

    private func dubbingModels(for dubbingMode: DubbingMode, llmID: String?) async throws -> (reference: String, main: String) {
        let installed = try await listModels(kind: .tts).filter { FileManager.default.fileExists(atPath: $0.localPath) }
        func required(_ provider: String, preferredID: String, name: String) throws -> String {
            let matches = installed.filter { $0.providerID == provider }.sorted { $0.modelID < $1.modelID }
            guard let entry = matches.first(where: { $0.modelID == preferredID }) ?? matches.first else {
                throw EngineSDKError.modelNotConfigured("请在「设置 → 本地模型」添加 " + name + " 模型文件夹。")
            }
            return entry.modelID
        }
        if dubbingMode == .smart {
            let llm = try await resolveModelEntry(explicitID: llmID, kind: .llm)
            guard ["omlx-qwen4-text", "mlx-swift-lm"].contains(llm.providerID) else {
                throw EngineSDKError.modelNotConfigured("请选择已登记的本地 MLX 导演模型。")
            }
        }
        let breeze = try required("breeze-tts-mlx", preferredID: "Breeze-TTS-2-mlx-8bit", name: "Breeze")
        let main = dubbingMode == .quality ? breeze : try required("voxcpm2-mlx", preferredID: "voxcpm2-8bit", name: "VoxCPM2")
        return (breeze, main)
    }

    public func guidedState(_ projectID: String) async throws -> GuidedProduction? {
        try await store.project(id: projectID)?.options.guidedProduction
    }

    public func approveGuidedVoices(projectID: String) async throws {
        guard var project = try await store.project(id: projectID),
              project.options.guidedProduction?.phase == .audition else {
            throw EngineSDKError.invalidInput("请先完成角色试听准备")
        }
        project.options.guidedProduction?.phase = .recording
        try await store.saveProject(project)
    }

    static func nextCastWindow(chapters: [ChapterRecord], completed: Set<String>) -> [ChapterRecord] {
        Array(chapters.lazy.filter { !completed.contains($0.chapterID) }.prefix(3))
    }

    /// Returns after preparing the first cast, finishing the book, or encountering a chapter needing review.
    public func runGuidedBook(projectID: String,
                              onEvent: @escaping @Sendable (BuildProgressEvent) -> Void = { _ in },
                              onChapterReady: @escaping @Sendable (ChapterRecord) async -> Void = { _ in },
                              onJobCreated: (@Sendable (String, String) -> Void)? = nil) async throws -> AudiobookBuildReport? {
        guard var project = try await store.project(id: projectID), var state = project.options.guidedProduction else {
            throw EngineSDKError.invalidInput("本书没有分章制作记录")
        }
        let chapters = try ChapterSelection.select(from: try await listChapters(projectID: projectID), spec: nil)
        guard !chapters.isEmpty else { throw EngineSDKError.sourceNotImported(projectID) }
        var completed = Set(state.completedChapterIDs)
        guard state.phase != .complete, state.phase != .audition else { return nil }
        if let mode = state.dubbingMode, project.options.preferredAuditionTTSModelID == nil {
            let models = try await dubbingModels(for: mode, llmID: project.options.directorModelID ?? project.options.preferredLLMModelID)
            project.options.preferredAuditionTTSModelID = models.reference
            project.options.preferredMainTTSModelID = models.main
            try await store.saveProject(project)
        }
        if project.options.preferredAuditionTTSModelID == nil || project.options.preferredASRModelID == nil {
            if project.options.preferredAuditionTTSModelID == nil {
                guard let design = try await store.listModels(kind: .tts).first(where: { $0.providerID.contains("voice-design") }) else {
                    throw EngineSDKError.modelNotConfigured("制作角色样音需要 VoiceDesign，请在模型设置中配置后继续。")
                }
                project.options.preferredAuditionTTSModelID = try await buildModel(.tts, id: design.modelID)
            }
            project.options.preferredASRModelID = try await buildModel(.asr, id: project.options.preferredASRModelID)
            try await store.saveProject(project)
        }
        while !Task.isCancelled {
            let window = Self.nextCastWindow(chapters: chapters, completed: completed)
            guard !window.isEmpty else { break }
            let spec = window.map { String($0.chapterNumber) }.joined(separator: ",")
            _ = try await analyzeChapters(projectID: projectID, chapterSpec: spec, skipExistingScripts: true, onEvent: onEvent)
            try await prepareGuidedCast(project: project, window: window, onEvent: onEvent)
            try Task.checkCancellation()
            if state.phase == .preparing {
                state.phase = .audition
                project.options.guidedProduction = state
                try await store.saveProject(project)
                await runtime.unloadAllIdle()
                return nil
            }
            for chapter in window {
                try Task.checkCancellation()
                onEvent(.init(stage: .synthesizing, chapterID: chapter.chapterID, subphase: "chapter_recording", message: chapter.title))
                let report = try await resumeProjectBuild(projectID: projectID, format: state.format,
                    chapterSpec: String(chapter.chapterNumber), onEvent: onEvent, onJobCreated: onJobCreated)
                try Task.checkCancellation()
                guard report.export != nil else { return report }
                completed.insert(chapter.chapterID)
                state.completedChapterIDs.append(chapter.chapterID)
                project.options.guidedProduction = state
                try await store.saveProject(project)
                await onChapterReady(chapter)
            }
        }
        try Task.checkCancellation()
        state.phase = .complete
        project.options.guidedProduction = state
        try await store.saveProject(project)
        return nil
    }

    private func prepareGuidedCast(project: ProjectRecord, window: [ChapterRecord],
                                   onEvent: @Sendable (BuildProgressEvent) -> Void) async throws {
        let id = project.projectID
        var catalog = try await loadCharacters(projectID: id)
        let lines = try await manuscriptAuditions(projectID: id)
        let windowIDs = Set(window.map(\.chapterID))
        let cast = catalog.cards.filter { card in
            guard let line = lines[card.characterID] else { return false }
            return card.timbreAnchor == nil || windowIDs.contains(line.segment.chapterID)
        }
        for (index, card) in cast.enumerated() {
            try Task.checkCancellation()
            onEvent(.init(stage: .auditioning, completed: index, total: cast.count, message: "准备「\(card.canonicalName)」的样音"))
            if let anchor = card.timbreAnchor, try await store.verifyAssetIntegrity(assetID: anchor.assetID) {
                if let line = lines[card.characterID] {
                    _ = try await readingSample(project: project, card: card, line: line)
                }
            } else {
                let preview = try await previewCharacterVoice(projectID: id, characterID: card.characterID,
                    voiceDesignPrompt: SpeechRequestBuilder.normalizedDesignPrompt(for: card))
                _ = try await updateCharacterVoiceCard(projectID: id, characterID: card.characterID,
                    expectedCatalogRevision: catalog.revision, locked: card.locked, adoptPreview: preview)
                catalog = try await loadCharacters(projectID: id)
            }
            onEvent(.init(stage: .auditioning, subphase: "sample_ready", completed: index + 1, total: cast.count,
                          message: "「\(card.canonicalName)」可以试听了"))
        }
    }

    func readingSample(project: ProjectRecord, card: CharacterVoiceCard, line: ManuscriptAudition) async throws -> URL {
        let segment = line.segment
        let entry = try await resolveModelEntry(explicitID: project.options.speechModelID(for: segment), kind: .tts)
        let reference = try await ModelResourceManager.resolveVerifiedTimbreAnchorURL(for: card, artifactStore: store)
        let request = try SpeechRequestBuilder.buildSegmentSynthesisRequest(segment: segment, card: card,
            chapterNumber: line.chapterNumber, providerID: entry.providerID, verifiedAnchorPath: reference.fileURL.path)
        // Earlier samples only fingerprinted the anchor and could contain another speaker's words.
        // Exclude the filesystem path: the verified hash identifies the same reference after a move.
        var parameters = request.parameters
        parameters["ref_audio_path"] = reference.anchor.fileSHA256
        let encoded = try JSONSerialization.data(withJSONObject: [request.text, parameters], options: [.sortedKeys])
        let fingerprint = SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
        let provenance = AssetProvenance(sourceDocumentRevision: segment.sourceDocumentRevision,
            chapterID: segment.chapterID, segmentID: segment.segmentID, characterID: card.characterID,
            scriptRevision: segment.scriptRevision, providerID: entry.providerID, modelID: entry.modelID,
            modelRevision: entry.revision, inputFingerprint: fingerprint)
        let samples = try await store.listAssets(projectID: project.projectID, kind: .voiceAudition)
        if let cached = samples.last(where: { $0.provenance == provenance }),
           try await store.verifyAssetIntegrity(assetID: cached.assetID) {
            return try await store.resolveFileURL(for: cached.assetID)
        }
        let audio = try await interactiveSpeech.synthesize(request, using: entry)
        try Task.checkCancellation()
        let wav = try PCMCodec.encodeWAVData(samples: audio.pcmSamples, sampleRate: audio.sampleRate)
        let asset = try await store.commitBytes(wav, projectID: project.projectID, kind: .voiceAudition, fileExtension: "wav",
            sampleRate: audio.sampleRate, frameCount: audio.frameCount, provenance: provenance)
        return try await store.resolveFileURL(for: asset.assetID)
    }
}
