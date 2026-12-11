import AudioCore
import AudioRenderKit
import ContentKit
import Darwin
import DirectorKit
import Foundation
import ModelRuntime
import NarrativeKit
import SpeechKit
import StorageKit
import WorkflowKit

extension SonookEngine {
    // MARK: - Book Import & Chapters

    public func importBook(
        projectID: String,
        fileURL: URL,
        explicitFormat: SourceFormat? = nil,
        explicitEncoding: ExplicitTextEncoding? = nil
    ) async throws -> BookImportReport {
        guard try await store.project(id: projectID) != nil else {
            throw EngineSDKError.projectNotFound(projectID)
        }
        let input = try BookImportInput(fileURL: fileURL, projectID: projectID, format: explicitFormat, encoding: explicitEncoding)
        return try await persistBook(input, projectID: projectID)
    }

    struct BookImportInput {
        let fileURL: URL
        let rawData: Data
        let revision = "doc_\(UUID().uuidString.prefix(8).lowercased())"
        let book: ImportedBook

        init(fileURL: URL, projectID: String, format: SourceFormat? = nil, encoding: ExplicitTextEncoding? = nil) throws {
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                throw EngineSDKError.invalidInput("Source file not found: \(fileURL.path)")
            }
            self.fileURL = fileURL
            rawData = try Data(contentsOf: fileURL)
            book = try ContentImporter.importData(rawData, fileName: fileURL.lastPathComponent, projectID: projectID,
                                                  sourceDocumentRevision: revision, explicitFormat: format, explicitEncoding: encoding)
        }
    }

    func persistBook(_ input: BookImportInput, projectID: String) async throws -> BookImportReport {
        let imported = input.book
        let fileURL = input.fileURL
        let revision = input.revision
        let rawExt = fileURL.pathExtension.isEmpty ? imported.format.rawValue : fileURL.pathExtension.lowercased()
        let rawAsset = try await store.commitBytes(
            input.rawData,
            projectID: projectID,
            kind: .sourceDocument,
            fileExtension: rawExt,
            sampleRate: nil,
            frameCount: nil,
            provenance: AssetProvenance(sourceDocumentRevision: revision)
        )
        let normAsset = try await store.commitBytes(
            imported.normalizedUTF8Data,
            projectID: projectID,
            kind: .sourceDocument,
            fileExtension: "txt",
            sampleRate: nil,
            frameCount: nil,
            provenance: AssetProvenance(sourceDocumentRevision: revision)
        )

        let docRecord = SourceDocumentRecord(
            sourceDocumentRevision: revision,
            projectID: projectID,
            format: imported.format,
            originalFileName: fileURL.lastPathComponent,
            rawAssetID: rawAsset.assetID,
            rawSHA256: rawAsset.fileSHA256,
            normalizedAssetID: normAsset.assetID,
            normalizedSHA256: imported.normalizedSHA256,
            detectedEncoding: imported.detectedEncoding,
            parserVersion: imported.parserVersion,
            totalUTF8Bytes: imported.normalizedUTF8Data.count,
            chapterCount: imported.chapters.count,
            importedAtISO8601: ISO8601DateFormatter().string(from: Date())
        )
        let lock = try await lockChapterPublication()
        defer { lock.closeFile() }
        let chapters = try numberImportedChapters(imported.chapters, projectID: projectID)
        try await store.saveSourceDocument(docRecord, chapters: chapters)
        return BookImportReport(sourceDocument: docRecord, chapters: chapters)
    }

    public func listChapters(projectID: String) async throws -> [ChapterRecord] {
        guard try await store.project(id: projectID) != nil else {
            throw EngineSDKError.projectNotFound(projectID)
        }
        return try productionChapters(projectID: projectID)
    }

    public func listScripts(projectID: String, chapterID: String? = nil) async throws -> [ScriptDocument] {
        guard try await store.project(id: projectID) != nil else {
            throw EngineSDKError.projectNotFound(projectID)
        }
        if let chapterID {
            guard let script = try await store.loadScript(projectID: projectID, chapterID: chapterID) else {
                throw EngineSDKError.scriptNotAnalyzed(chapterID)
            }
            return [script]
        }
        return try await store.listScripts(projectID: projectID)
    }

    // MARK: - Deterministic Narrative Analysis & Verbatim Directing

    public func analyzeChapters(
        projectID: String,
        chapterSpec: String? = nil,
        llmModelID: String? = nil,
        maxCharacters: Int = 0,
        seed: UInt64 = 42,
        skipExistingScripts: Bool = false,
        progress: @escaping @Sendable (String) -> Void = { _ in },
        onEvent: (@Sendable (BuildProgressEvent) -> Void)? = nil
    ) async throws -> BookAnalysisReport {
        guard let project = try await store.project(id: projectID) else {
            throw EngineSDKError.projectNotFound(projectID)
        }
        guard let sourceDoc = try currentBookSource(projectID: projectID) else {
            throw EngineSDKError.sourceNotImported(projectID)
        }
        let allChapters = try await store.listChapters(projectID: projectID, sourceDocumentRevision: sourceDoc.sourceDocumentRevision)
        let selectedChapters = try ChapterSelection.select(from: allChapters, spec: chapterSpec)

        let llmEntry = try await resolveModelEntry(
            explicitID: llmModelID ?? project.options.preferredLLMModelID,
            kind: .llm
        )

        let director: ModelRegistryEntry
        if let id = project.options.directorModelID, id != llmEntry.modelID {
            director = try await resolveModelEntry(explicitID: id, kind: .llm)
        } else {
            director = llmEntry
        }

        var catalog = try await store.loadCatalog(projectID: projectID)

        // When resuming an existing project (`skipExistingScripts == true`), reuse intact analyzed scripts
        // for the exact same sourceDocumentRevision and avoid loading the LLM at all if nothing needs analysis.
        var cachedSummariesByChapterID: [String: ChapterAnalysisSummary] = [:]
        var chaptersToAnalyze: [ChapterRecord] = []
        if skipExistingScripts {
            for chapter in selectedChapters {
                if let existing = try await store.loadScript(projectID: projectID, chapterID: chapter.chapterID),
                   existing.sourceDocumentRevision == chapter.sourceDocumentRevision,
                   !existing.segments.isEmpty {
                    let dialogueCount = existing.segments.filter { $0.speakerID != "char_narrator" }.count
                    let reviewCount = existing.segments.filter {
                        AttributionReviewFlags.hasUnresolvedFlag(in: $0.attributionEvidence)
                    }.count
                    cachedSummariesByChapterID[chapter.chapterID] = ChapterAnalysisSummary(
                        chapterID: chapter.chapterID,
                        chapterNumber: chapter.chapterNumber,
                        title: chapter.title,
                        segmentCount: existing.segments.count,
                        dialogueSegmentCount: dialogueCount,
                        autoAttributedCount: existing.segments.count - reviewCount,
                        needsReviewCount: reviewCount,
                        coverageRatio: 1.0,
                        scriptAssetID: "cached",
                        proposedStagesCount: 0
                    )
                } else {
                    chaptersToAnalyze.append(chapter)
                }
            }
            if chaptersToAnalyze.isEmpty, let existingCatalog = catalog {
                let ordered = selectedChapters.compactMap { cachedSummariesByChapterID[$0.chapterID] }
                onEvent?(.init(stage: .analyzing, completed: selectedChapters.count, total: selectedChapters.count,
                               message: "已复用 \(ordered.count) 章分析结果（跳过 LLM）"))
                progress("[Analyze] Reusing cached scripts for all \(ordered.count) selected chapter(s).")
                return BookAnalysisReport(
                    projectID: projectID,
                    llmModelID: llmEntry.modelID,
                    seed: seed,
                    catalogRevision: existingCatalog.revision,
                    characterCount: existingCatalog.cards.count,
                    chapters: ordered
                )
            }
        } else {
            chaptersToAnalyze = selectedChapters
        }

        let normalizedUTF8 = try await store.readVerifiedData(for: sourceDoc.normalizedAssetID)
        let initialMemories = try await store.chapterMemoriesUpTo(projectID: projectID, maxChapterNumber: Int.max)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]

        // Keep LLM resident across all selected chapters for maximum speed & zero thrashing,
        // while checkpointing catalog + script + chapter memory incrementally after EVERY chapter.
        let initialCatalog = catalog
        let storeRef = store
        let cachedMap = cachedSummariesByChapterID
        let analysisBatch: (CharacterVoiceCatalog, [ChapterAnalysisSummary])
        let analyze: @Sendable (NarrativeModels) async throws -> (CharacterVoiceCatalog, [ChapterAnalysisSummary]) = { models in
            var rollingCatalog = initialCatalog
            var rollingMemories = initialMemories
            var batchSummaries: [ChapterAnalysisSummary] = []

            for (index, chapter) in selectedChapters.enumerated() {
                try Task.checkCancellation()
                if let cached = cachedMap[chapter.chapterID] {
                    batchSummaries.append(cached)
                    onEvent?(.init(stage: .analyzing, chapterID: chapter.chapterID, subphase: "chapter_analyzed", completed: index + 1, total: selectedChapters.count,
                                   message: "第 \(chapter.chapterNumber) 章已复用分析缓存"))
                    continue
                }
                onEvent?(.init(stage: .analyzing, completed: index, total: selectedChapters.count,
                               message: "正在分析第 \(chapter.chapterNumber) 章"))
                progress("[Analyze] Segmenting \(chapter.chapterID) (\(chapter.title))...")
                let (slice, directedUnits) = try DirectorSegmenter.segmentChapter(
                    chapter: chapter,
                    normalizedDocumentUTF8: normalizedUTF8,
                    maxCharacters: maxCharacters
                )
                let narrativeUnits = directedUnits.map {
                    NarrativeUnitInput(
                        index: $0.index,
                        segmentID: $0.segmentID,
                        sourceText: $0.sourceText,
                        spokenText: $0.spokenText,
                        isQuotedDialogue: $0.isQuotedDialogue
                    )
                }
                let spoilerFreeMemories = rollingMemories.filter { $0.chapterNumber < chapter.chapterNumber }
                progress("[Analyze] Running deterministic LLM (\(llmEntry.modelID), seed=\(seed), priorMemories=\(spoilerFreeMemories.count)) on \(chapter.chapterID) (\(directedUnits.count) units)...")
                let output = try await NarrativeAnalyzer.analyzeChapter(
                    projectID: projectID,
                    chapterNumber: chapter.chapterNumber,
                    chapterText: slice.text,
                    units: narrativeUnits,
                    existingCatalog: rollingCatalog,
                    models: models,
                    seed: seed,
                    chapterID: chapter.chapterID,
                    sourceDocumentRevision: chapter.sourceDocumentRevision,
                    priorMemories: spoilerFreeMemories,
                    maxRosterSize: 20,
                    selectDubbingEngine: project.options.guidedProduction?.dubbingMode == .smart,
                    stderrLog: progress
                )
                rollingCatalog = output.catalog
                if let newMemory = output.chapterMemory {
                    rollingMemories.removeAll { $0.chapterID == newMemory.chapterID }
                    rollingMemories.append(newMemory)
                }

                let directorAnalysis = NarrativeAnalysisResult(
                    catalog: output.catalog,
                    attributions: output.attributions.map {
                        AttributedUnit(
                            index: $0.index,
                            speakerID: $0.speakerID,
                            emotion: $0.emotion,
                            styleInstruction: $0.styleInstruction,
                            dubbingEngine: $0.dubbingEngine,
                            pauseAfterMs: $0.pauseAfterMs,
                            confidence: $0.confidence,
                            evidence: $0.evidence,
                            needsReviewReason: $0.needsReviewReason
                        )
                    },
                    proposedStages: output.proposedStagesByCharacterID,
                    autoAttributedCount: output.autoAttributedCount,
                    needsReviewCount: output.needsReviewCount
                )

                let priorRevision = try await storeRef.loadScript(projectID: projectID, chapterID: chapter.chapterID)?.scriptRevision ?? 0
                guard priorRevision < Int.max else { throw EngineSDKError.invalidInput("Chapter script revision overflow") }
                let (scriptDoc, coverage) = try ScriptDirector.buildScript(
                    chapter: chapter,
                    slice: slice,
                    units: directedUnits,
                    analysis: directorAnalysis,
                    scriptRevision: priorRevision + 1
                )

                // Persist incrementally after each chapter so a late failure never loses completed chapters!
                try await storeRef.saveCatalog(output.catalog)
                try await storeRef.saveScript(scriptDoc, projectID: projectID)
                if let chapterMemory = output.chapterMemory {
                    try await storeRef.saveChapterMemory(chapterMemory)
                }
                let scriptBytes = try enc.encode(scriptDoc)
                let scriptAsset = try await storeRef.commitBytes(
                    scriptBytes,
                    projectID: projectID,
                    kind: .scriptSnapshot,
                    fileExtension: "json",
                    sampleRate: nil,
                    frameCount: nil,
                    provenance: AssetProvenance(
                        sourceDocumentRevision: scriptDoc.sourceDocumentRevision,
                        chapterID: scriptDoc.chapterID,
                        scriptRevision: scriptDoc.scriptRevision,
                        providerID: llmEntry.providerID,
                        modelID: llmEntry.modelID,
                        modelRevision: llmEntry.revision,
                        directorModelID: director.modelID, directorModelRevision: director.revision
                    )
                )
                let dialogueCount = scriptDoc.segments.filter { $0.speakerID != "char_narrator" }.count
                let proposedCount = output.proposedStagesByCharacterID.values.reduce(0) { $0 + $1.count }
                batchSummaries.append(ChapterAnalysisSummary(
                    chapterID: chapter.chapterID,
                    chapterNumber: chapter.chapterNumber,
                    title: chapter.title,
                    segmentCount: scriptDoc.segments.count,
                    dialogueSegmentCount: dialogueCount,
                    autoAttributedCount: output.autoAttributedCount,
                    needsReviewCount: output.needsReviewCount,
                    coverageRatio: coverage.coverageRatio,
                    scriptAssetID: scriptAsset.assetID,
                    proposedStagesCount: proposedCount
                ))
                onEvent?(.init(stage: .analyzing, chapterID: chapter.chapterID, subphase: "chapter_analyzed", completed: index + 1, total: selectedChapters.count,
                               message: "第 \(chapter.chapterNumber) 章完成，\(scriptDoc.segments.count) 个片段，已识别 \(output.catalog.cards.count) 个角色"))
            }
            let finalCatalog = rollingCatalog ?? CharacterVoiceCatalog(projectID: projectID, revision: 1, cards: [NarrativeAnalyzer.defaultNarratorCard()])
            return (finalCatalog, batchSummaries)
        }
        do {
            if director.modelID == llmEntry.modelID {
                analysisBatch = try await runtime.withLLMLease(entry: llmEntry) { provider in
                    try await analyze(NarrativeModels(provider: provider))
                }
            } else {
                let runtime = self.runtime
                analysisBatch = try await analyze(NarrativeModels { role, request in
                    let entry = role == .analysis ? llmEntry : director
                    return try await runtime.withLLMLease(entry: entry) { provider in
                        try await NarrativeModels.generate(request, with: provider)
                    }
                })
            }
        } catch {
            await runtime.unloadAllIdle()
            throw error
        }

        await runtime.unloadAllIdle()
        if let peak = await runtime.measuredPeakBytes(for: llmEntry.modelID) {
            try? await store.updateMeasuredPeakBytes(modelID: llmEntry.modelID, peakBytes: peak)
        }

        catalog = analysisBatch.0

        return BookAnalysisReport(
            projectID: projectID,
            llmModelID: llmEntry.modelID,
            seed: seed,
            catalogRevision: analysisBatch.0.revision,
            characterCount: analysisBatch.0.cards.count,
            chapters: analysisBatch.1
        )
    }

    /// Installs an external human/studio reference WAV + verbatim transcript as `char_narrator`'s immutable timbre anchor.
    /// Idempotent when the same WAV content and transcript are already bound.
    public func applyExternalNarratorAnchor(
        projectID: String,
        wavURL: URL,
        referenceText: String
    ) async throws {
        guard try await store.project(id: projectID) != nil else {
            throw EngineSDKError.projectNotFound(projectID)
        }
        let cleanedText = referenceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedText.isEmpty else {
            throw EngineSDKError.invalidInput("--narrator-ref-text must not be empty")
        }
        guard FileManager.default.fileExists(atPath: wavURL.path) else {
            throw EngineSDKError.invalidInput("Narrator reference audio not found: \(wavURL.path)")
        }

        let (samples, sr) = try PCMCodec.readMonoSamples(from: wavURL)
        guard !samples.isEmpty, sr > 0 else {
            throw EngineSDKError.invalidInput("Narrator reference audio contains no PCM samples: \(wavURL.path)")
        }
        let wavData = try PCMCodec.encodeWAVData(samples: samples, sampleRate: sr)
        let asset = try await store.commitBytes(
            wavData,
            projectID: projectID,
            kind: .voiceAudition,
            fileExtension: "wav",
            sampleRate: sr,
            frameCount: samples.count,
            provenance: AssetProvenance(
                characterID: "char_narrator",
                providerID: "external-reference",
                modelID: wavURL.lastPathComponent,
                modelRevision: "user"
            )
        )

        var catalog = try await store.loadCatalog(projectID: projectID)
            ?? CharacterVoiceCatalog(projectID: projectID, revision: 1, cards: [NarrativeAnalyzer.defaultNarratorCard()])
        var cards = catalog.cards
        let durationSec = Double(samples.count) / Double(sr)
        let newAnchor = VoiceTimbreAnchor(
            anchorID: "anc_char_narrator_ext_\(asset.fileSHA256.prefix(8))",
            assetID: asset.assetID,
            fileSHA256: asset.fileSHA256,
            generatorProviderID: "external-reference",
            generatorModelID: wavURL.lastPathComponent,
            designPrompt: SpeechRequestBuilder.narratorCalmPrompt,
            auditionText: cleanedText,
            sampleRate: sr,
            durationSeconds: durationSec,
            createdAtISO8601: ISO8601DateFormatter().string(from: Date())
        )
        if let idx = cards.firstIndex(where: { $0.characterID == "char_narrator" }) {
            if let existing = cards[idx].timbreAnchor,
               existing.fileSHA256 == newAnchor.fileSHA256,
               existing.auditionText == newAnchor.auditionText {
                return
            }
            cards[idx].timbreAnchor = newAnchor
            cards[idx].revision += 1
        } else {
            var narrator = NarrativeAnalyzer.defaultNarratorCard()
            narrator.timbreAnchor = newAnchor
            cards.insert(narrator, at: 0)
        }
        catalog = CharacterVoiceCatalog(projectID: projectID, revision: catalog.revision + 1, cards: cards)
        try await store.saveCatalog(catalog)
    }

    // MARK: - Character Voice Cards & Workspace Output Paths

    public func projectOutputDirectory(projectID: String) async throws -> URL {
        guard let project = try await store.project(id: projectID) else {
            throw EngineSDKError.projectNotFound(projectID)
        }
        return SonookWorkspaceLayout.projectOutputDirectory(workspaceRoot: workspaceRoot, project: project)
    }

    public func projectAudiobooksDirectory(projectID: String) async throws -> URL {
        guard let project = try await store.project(id: projectID) else {
            throw EngineSDKError.projectNotFound(projectID)
        }
        return SonookWorkspaceLayout.audiobooksDirectory(workspaceRoot: workspaceRoot, project: project)
    }

    public func defaultCharactersMarkdownURL(projectID: String) async throws -> URL {
        guard let project = try await store.project(id: projectID) else {
            throw EngineSDKError.projectNotFound(projectID)
        }
        return SonookWorkspaceLayout.defaultCharactersMarkdownURL(workspaceRoot: workspaceRoot, project: project)
    }

    public func saveVerificationReport(
        _ report: ProjectVerificationReport,
        to destinationURL: URL? = nil
    ) async throws -> URL {
        guard let project = try await store.project(id: report.projectID) else {
            throw EngineSDKError.projectNotFound(report.projectID)
        }
        let allChapters = try productionChapters(projectID: report.projectID)
        let targetURL = destinationURL ?? SonookWorkspaceLayout.defaultVerifyReportURL(
            workspaceRoot: workspaceRoot,
            project: project,
            chapterNumbers: report.chapters.map(\.chapterNumber),
            totalChapterCount: allChapters.count
        )
        try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(report).write(to: targetURL, options: .atomic)
        return targetURL
    }

    public func loadCharacters(projectID: String) async throws -> CharacterVoiceCatalog {
        guard try await store.project(id: projectID) != nil else {
            throw EngineSDKError.projectNotFound(projectID)
        }
        guard let catalog = try await store.loadCatalog(projectID: projectID) else {
            return CharacterVoiceCatalog(projectID: projectID, revision: 1, cards: [])
        }
        return catalog
    }

    public func exportCharactersMarkdown(projectID: String, to destinationURL: URL? = nil) async throws -> String {
        let catalog = try await loadCharacters(projectID: projectID)
        let md = try catalog.renderMarkdown()
        if let url = destinationURL {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(md.utf8).write(to: url, options: .atomic)
        }
        return md
    }

    public func importCharactersMarkdown(projectID: String, from sourceURL: URL) async throws -> CharacterVoiceCatalog {
        guard try await store.project(id: projectID) != nil else {
            throw EngineSDKError.projectNotFound(projectID)
        }
        let raw = try String(contentsOf: sourceURL, encoding: .utf8)
        let parsed = try CharacterVoiceCatalog.parseMarkdown(raw)
        guard parsed.projectID == projectID else {
            throw EngineSDKError.invalidInput("Markdown catalog project_id '\(parsed.projectID)' does not match target project '\(projectID)'")
        }
        try await store.saveCatalog(parsed)
        return parsed
    }

    // MARK: - Multi-Chapter Audiobook Generation DAG

    public func submitAudiobookGenerateJob(
        projectID: String,
        chapterSpec: String? = nil,
        auditionTTSModelID: String? = nil,
        mainTTSModelID: String? = nil,
        asrModelID: String? = nil,
        seed: UInt64 = 42,
        stopAfterCompletedNodes: Int? = nil,
        maxRepairRounds: Int = 2,
        priority: TaskPriority = .background
    ) async throws -> JobSnapshot {
        guard let project = try await store.project(id: projectID) else {
            throw EngineSDKError.projectNotFound(projectID)
        }
        let selectedChapters = try selectedProductionChapters(projectID: projectID, spec: chapterSpec)

        let auditionEntry = try await resolveModelEntry(
            explicitID: auditionTTSModelID ?? project.options.preferredAuditionTTSModelID,
            kind: .tts,
            preferProviderContaining: "voice-design"
        )
        let mainEntry = try await resolveModelEntry(
            explicitID: mainTTSModelID ?? project.options.preferredMainTTSModelID,
            kind: .tts,
            preferProviderContaining: "voxcpm2"
        )
        let asrEntry = try await resolveModelEntry(
            explicitID: asrModelID ?? project.options.preferredASRModelID,
            kind: .asr
        )

        var scriptsByChapter: [(ChapterRecord, ScriptDocument)] = []
        var chapterNumbersByID: [String: Int] = [:]
        for ch in selectedChapters {
            let script = try await productionScript(ch)
            scriptsByChapter.append((ch, script))
            chapterNumbersByID[ch.chapterID] = ch.chapterNumber
        }

        let now = ISO8601DateFormatter().string(from: Date())
        let jobID = "job_\(UUID().uuidString.prefix(8).lowercased())"
        let cfg = AudiobookMLXJobConfig(
            chapterIDs: selectedChapters.map(\.chapterID),
            chapterNumbersByID: chapterNumbersByID,
            auditionTTSModelID: auditionEntry.modelID,
            mainTTSModelID: mainEntry.modelID,
            asrModelID: asrEntry.modelID,
            dubbingMode: project.options.guidedProduction?.dubbingMode,
            seed: seed,
            stopAfterCompletedNodes: stopAfterCompletedNodes,
            maxRepairRounds: maxRepairRounds
        )

        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let cfgJSON = String(decoding: try enc.encode(cfg), as: UTF8.self)

        let job = JobRecord(
            jobID: jobID,
            projectID: projectID,
            workflowKind: "audiobook-mlx",
            status: .pending,
            priority: priority,
            configJSON: cfgJSON,
            createdAtISO8601: now
        )

        var nodes: [JobNodeRecord] = []
        var edges: [JobEdgeRecord] = []

        nodes.append(JobNodeRecord(
            nodeID: "01_audition_cast",
            jobID: jobID,
            kind: "mlx_book_audition_cast",
            priority: priority,
            inputFingerprint: "book_audition|\(projectID)|\(auditionEntry.modelID)|\(seed)",
            createdAtISO8601: now
        ))

        let totalSegments = scriptsByChapter.reduce(0) { $0 + $1.1.segments.count }
        nodes.append(JobNodeRecord(
            nodeID: "03_tts_stage_barrier",
            jobID: jobID,
            kind: "mlx_stage_barrier",
            priority: priority,
            inputFingerprint: "book_tts_barrier|\(selectedChapters.map(\.chapterID).joined(separator: ","))|\(totalSegments)",
            createdAtISO8601: now
        ))

        var allASRNodeIDs: [String] = []
        for (ch, script) in scriptsByChapter {
            for seg in script.segments {
                let ttsNodeID = "02_tts_\(seg.segmentID)"
                let asrNodeID = "04_asr_\(seg.segmentID)"
                let payloadJSON = String(decoding: try enc.encode(["chapter_id": ch.chapterID, "segment_id": seg.segmentID]), as: UTF8.self)

                nodes.append(JobNodeRecord(
                    nodeID: ttsNodeID,
                    jobID: jobID,
                    kind: "mlx_book_tts_segment",
                    priority: priority,
                    inputFingerprint: "book_tts|\(seg.segmentID)|\(seg.sourceSpan.start)-\(seg.sourceSpan.endExclusive)|\(cfg.speechModelID(for: seg))|\(seed)",
                    payloadJSON: payloadJSON,
                    maxAttempts: 2,
                    createdAtISO8601: now
                ))
                edges.append(JobEdgeRecord(jobID: jobID, fromNodeID: "01_audition_cast", toNodeID: ttsNodeID, requiresVerified: true))
                edges.append(JobEdgeRecord(jobID: jobID, fromNodeID: ttsNodeID, toNodeID: "03_tts_stage_barrier", requiresVerified: true))

                nodes.append(JobNodeRecord(
                    nodeID: asrNodeID,
                    jobID: jobID,
                    kind: "mlx_book_asr_segment",
                    priority: priority,
                    inputFingerprint: "book_asr|\(seg.segmentID)|\(asrEntry.modelID)",
                    payloadJSON: payloadJSON,
                    maxAttempts: 2,
                    createdAtISO8601: now
                ))
                edges.append(JobEdgeRecord(jobID: jobID, fromNodeID: "03_tts_stage_barrier", toNodeID: asrNodeID, requiresVerified: true))
                allASRNodeIDs.append(asrNodeID)
            }
        }

        // Stage 4: Bounded post-ASR batch auto-repair rounds (requiresVerified: false so needs_review ASR nodes trigger repair!).
        let clampedRepairRounds = max(0, maxRepairRounds)
        if clampedRepairRounds > 0 && !allASRNodeIDs.isEmpty {
            var previousRepairNodeID: String?
            for round in 1...clampedRepairRounds {
                let repairNodeID = String(format: "05_auto_repair_round_%02d", round)
                nodes.append(JobNodeRecord(
                    nodeID: repairNodeID,
                    jobID: jobID,
                    kind: "mlx_book_auto_repair_round",
                    priority: priority,
                    inputFingerprint: "book_repair|\(projectID)|\(mainEntry.modelID)|\(asrEntry.modelID)|\(seed)|r\(round)",
                    payloadJSON: "{\"round\":\(round)}",
                    maxAttempts: 2,
                    createdAtISO8601: now
                ))
                if let prev = previousRepairNodeID {
                    edges.append(JobEdgeRecord(jobID: jobID, fromNodeID: prev, toNodeID: repairNodeID, requiresVerified: false))
                } else {
                    for asrNodeID in allASRNodeIDs {
                        edges.append(JobEdgeRecord(jobID: jobID, fromNodeID: asrNodeID, toNodeID: repairNodeID, requiresVerified: false))
                    }
                }
                previousRepairNodeID = repairNodeID
            }
        }

        try Task.checkCancellation()
        try await store.createJob(job, nodes: nodes, edges: edges)
        return try await store.jobSnapshot(jobID: jobID)!
    }

    // MARK: - Single-Segment Regeneration & Human Approval

    public func regenerateSegment(
        projectID: String,
        segmentID: String,
        mainTTSModelID: String? = nil,
        asrModelID: String? = nil,
        seed: UInt64 = 42,
        emotion: String? = nil,
        styleInstruction: String? = nil,
        pauseAfterMs: Int? = nil,
        allowNeedsReviewSwap: Bool = false,
        progress: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> SegmentRegenerationResult {
        guard let project = try await store.project(id: projectID) else {
            throw EngineSDKError.projectNotFound(projectID)
        }
        guard let located = try await store.locateSegment(projectID: projectID, segmentID: segmentID) else {
            throw EngineSDKError.segmentNotFound(segmentID)
        }
        let chapterRecord = try productionChapters(projectID: projectID).first { $0.chapterID == located.chapterID }
        let chapterNumber = chapterRecord?.chapterNumber ?? 1

        let mainEntry = try await resolveModelEntry(
            explicitID: mainTTSModelID ?? project.options.speechModelID(for: located.segment),
            kind: .tts,
            preferProviderContaining: "voxcpm2"
        )
        let asrEntry = try await resolveModelEntry(
            explicitID: asrModelID ?? project.options.preferredASRModelID,
            kind: .asr
        )

        var directionOverride: SegmentDirection?
        if emotion != nil || styleInstruction != nil || pauseAfterMs != nil {
            var dir = located.segment.direction
            if let emotion { dir.emotion = emotion }
            if let styleInstruction { dir.styleInstruction = styleInstruction }
            if let pauseAfterMs { dir.pauseAfterMs = pauseAfterMs }
            directionOverride = dir
        }

        var expectedPitchHz: Double?
        if located.segment.speakerID == "char_narrator",
           let catalog = try await store.loadCatalog(projectID: projectID),
           let anchor = catalog.resolveCharacter(namedOrAliased: "char_narrator")?.timbreAnchor,
           let anchorURL = try? await store.resolveFileURL(for: anchor.assetID),
           let (anchorSamples, anchorSR) = try? PCMCodec.readMonoSamples(from: anchorURL) {
            expectedPitchHz = AudioIntegrityChecker.estimateMedianPitchHz(pcmSamples: anchorSamples, sampleRate: anchorSR)
        }

        let req = SegmentRegenerationRequest(
            projectID: projectID,
            segmentID: segmentID,
            chapterNumber: chapterNumber,
            providerID: mainEntry.providerID,
            modelID: mainEntry.modelID,
            modelRevision: mainEntry.revision,
            asrProviderID: asrEntry.providerID,
            asrModelID: asrEntry.modelID,
            asrModelRevision: asrEntry.revision,
            seed: seed,
            directionOverride: directionOverride,
            allowNeedsReviewSwap: allowNeedsReviewSwap,
            expectedPitchHz: expectedPitchHz
        )

        let speech = interactiveSpeech
        progress("[Regenerate] Synthesizing single segment \(segmentID) (\(located.chapterID)) with \(mainEntry.modelID) (seed=\(seed))...")
        let result = try await SingleSegmentRegenerator.regenerate(
            request: req,
            store: store,
            encodeWAV: { samples, sr in
                try PCMCodec.encodeWAVData(samples: samples, sampleRate: sr)
            },
            synthesize: { speechReq in
                try await speech.synthesize(speechReq, using: mainEntry)
            },
            transcribe: { asrReq in
                progress("[Regenerate] Verifying single segment \(segmentID) with \(asrEntry.modelID)...")
                return try await speech.transcribe(asrReq, using: asrEntry)
            }
        )
        await runtime.unloadAllIdle()
        progress("[Regenerate] Done \(segmentID): swapped=\(result.swapped), status=\(result.newStatus.rawValue), adjCER=\(String(format: "%.2f%%", result.audit.adjustedCER * 100))")
        return result
    }

    public func approveSegment(
        projectID: String,
        segmentID: String,
        note: String
    ) async throws -> SegmentApprovalRecord {
        guard try await store.project(id: projectID) != nil else {
            throw EngineSDKError.projectNotFound(projectID)
        }
        guard let located = try await store.locateSegment(projectID: projectID, segmentID: segmentID) else {
            throw EngineSDKError.segmentNotFound(segmentID)
        }
        guard let assetID = located.segment.audioArtifactID else {
            throw EngineSDKError.invalidInput("Segment \(segmentID) has no synthesized audio asset to approve.")
        }
        guard try await store.verifyAssetIntegrity(assetID: assetID) else {
            throw EngineSDKError.invalidInput("Segment \(segmentID) audio asset \(assetID) failed SHA-256 integrity check.")
        }
        let record = SegmentApprovalRecord(
            projectID: projectID,
            chapterID: located.chapterID,
            segmentID: segmentID,
            approvedAssetID: assetID,
            reviewerNote: note,
            approvedAtISO8601: ISO8601DateFormatter().string(from: Date())
        )
        try await store.saveSegmentApproval(record)
        return record
    }

    // MARK: - Verification & Formal Multi-Chapter Export (WAV / M4A / M4B + Optional Ambient Bed)

    public func verifyProject(
        projectID: String,
        chapterSpec: String? = nil,
        m4bURL: URL? = nil
    ) async throws -> ProjectVerificationReport {
        try await inspectBook(projectID: projectID, chapterSpec: chapterSpec, m4bURL: m4bURL).report
    }

    /// Classifies whether an unapproved, non-verified segment has a hard defect (missing/corrupted/failed/silent/truncated/severe omission/severe CER)
    /// versus a minor ASR discrepancy or attribution spot-check item.
    public static func isHardBlockingSegment(
        segment: ScriptSegment,
        assetIntact: Bool,
        audit: SegmentQualityAudit?
    ) -> Bool {
        guard assetIntact, segment.status != .pending, segment.status != .failed else { return true }
        guard let audit else { return false }
        let hardReasons: Set<String> = [
            QualityReason.truncated.rawValue,
            QualityReason.silent.rawValue,
            QualityReason.clipping.rawValue,
            QualityReason.internalSilence.rawValue
        ]
        if audit.failureReasons.contains(where: { hardReasons.contains($0) }) {
            return true
        }
        guard segment.status != .verified else { return false }
        let normalizedRefLen = max(1, ChineseCERCalculator.normalize(segment.spokenText, normalizeNumerals: true).count)
        if audit.deletions >= 3 && Double(audit.deletions) / Double(normalizedRefLen) > 0.15 {
            return true
        }
        if audit.insertions >= 4 && Double(audit.insertions) / Double(normalizedRefLen) > 0.20 {
            return true
        }
        // Intact short interjections such as "沙沙" only need a spot-check for high CER.
        guard normalizedRefLen >= 4 else { return false }
        let threshold = normalizedRefLen >= 6 ? 0.35 : 0.50
        guard audit.adjustedCER > threshold else { return false }
        guard !audit.rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
        let syllableCER = ChineseHomophoneMatcher.syllableCER(reference: segment.spokenText, hypothesis: audit.rawTranscript)
        return min(audit.adjustedCER, syllableCER) > threshold
    }

    typealias InspectedBook = (report: ProjectVerificationReport, chapters: [(chapter: ChapterRecord, script: ScriptDocument)], totalChapterCount: Int)

    private func inspectBook(projectID: String, chapterSpec: String?, m4bURL: URL? = nil, allowSoftReview: Bool = false) async throws -> InspectedBook {
        guard try await store.project(id: projectID) != nil else {
            throw EngineSDKError.projectNotFound(projectID)
        }
        let allChapters = try productionChapters(projectID: projectID)
        guard !allChapters.isEmpty else { throw EngineSDKError.sourceNotImported(projectID) }
        let selectedChapters = try ChapterSelection.select(from: allChapters, spec: chapterSpec)
        let audits = try await store.loadQualityAudits(
            projectID: projectID,
            chapterID: selectedChapters.count == 1 ? selectedChapters[0].chapterID : nil
        )
        var chapters: [(chapter: ChapterRecord, script: ScriptDocument)] = []
        var chapterReports: [ChapterVerificationReport] = []
        var allBlocking: [String] = []
        var allHardBlocking: [String] = []
        var allSoftReview: [String] = []
        var totalSegs = 0
        var totalVerified = 0
        var totalApproved = 0

        for ch in selectedChapters {
            guard var script = try await store.loadScript(projectID: projectID, chapterID: ch.chapterID),
                  script.sourceDocumentRevision == ch.sourceDocumentRevision else {
                let marker = "\(ch.chapterID):unanalyzed"
                chapterReports.append(ChapterVerificationReport(
                    chapterID: ch.chapterID,
                    chapterNumber: ch.chapterNumber,
                    title: ch.title,
                    volumeNumber: ch.volumeNumber,
                    volumeTitle: ch.volumeTitle,
                    totalSegments: 0,
                    verifiedCount: 0,
                    approvedCount: 0,
                    needsReviewCount: 0,
                    pendingOrFailedCount: 0,
                    exportReady: false,
                    softExportReady: false,
                    blockingSegmentIDs: [marker],
                    hardBlockingSegmentIDs: [marker],
                    softReviewSegmentIDs: [],
                    segments: []
                ))
                allBlocking.append(marker)
                allHardBlocking.append(marker)
                continue
            }

            let approvals = try await store.segmentApprovals(projectID: projectID, chapterID: ch.chapterID)
            let approvalBySegID = Dictionary(uniqueKeysWithValues: approvals.map { ($0.segmentID, $0) })

            var entries: [SegmentVerificationEntry] = []
            var chBlocking: [String] = []
            var chHardBlocking: [String] = []
            var chSoftReview: [String] = []
            var chVerified = 0
            var chApproved = 0
            var chNeedsReview = 0
            var chPendingOrFailed = 0

            for index in script.segments.indices {
                let seg = script.segments[index]
                let intact: Bool
                if let aid = seg.audioArtifactID {
                    intact = (try? await store.verifyAssetIntegrity(assetID: aid)) ?? false
                } else {
                    intact = false
                }
                let audit = seg.audioArtifactID.flatMap { audits.byAssetID[$0] } ?? audits.bySegmentID[seg.segmentID]
                let approved = seg.audioArtifactID != nil && approvalBySegID[seg.segmentID]?.approvedAssetID == seg.audioArtifactID
                let eligible = intact && (seg.status == .verified || approved)
                let hardBlocking = !eligible && Self.isHardBlockingSegment(segment: seg, assetIntact: intact, audit: audit)

                if seg.status == .verified && intact {
                    chVerified += 1
                } else if approved && intact {
                    chApproved += 1
                    // This render-only snapshot admits the exact approved asset to AudioPackWriter.
                    script.segments[index].status = .verified
                } else if seg.status == .needsReview {
                    chNeedsReview += 1
                    if allowSoftReview && !hardBlocking && intact {
                        // Render-only snapshot admits soft-review segments for single-command export
                        // while preserving persisted `.needsReview` status in storage and verify-report.json.
                        script.segments[index].status = .verified
                    }
                } else {
                    chPendingOrFailed += 1
                }

                if !eligible {
                    chBlocking.append(seg.segmentID)
                    if hardBlocking {
                        chHardBlocking.append(seg.segmentID)
                    } else {
                        chSoftReview.append(seg.segmentID)
                    }
                }

                entries.append(SegmentVerificationEntry(
                    segmentID: seg.segmentID,
                    speakerID: seg.speakerID,
                    status: seg.status,
                    audioAssetID: seg.audioArtifactID,
                    assetIntact: intact,
                    explicitlyApproved: approved,
                    exportEligible: eligible,
                    adjustedCER: audit?.adjustedCER,
                    failureReasons: audit?.failureReasons ?? [],
                    hardBlocking: hardBlocking
                ))
            }

            if script.segments.isEmpty {
                let emptyMarker = "\(ch.chapterID):empty"
                chBlocking.append(emptyMarker)
                chHardBlocking.append(emptyMarker)
            }
            chapters.append((ch, script))
            totalSegs += script.segments.count
            totalVerified += chVerified
            totalApproved += chApproved
            allBlocking.append(contentsOf: chBlocking)
            allHardBlocking.append(contentsOf: chHardBlocking)
            allSoftReview.append(contentsOf: chSoftReview)

            chapterReports.append(ChapterVerificationReport(
                chapterID: ch.chapterID,
                chapterNumber: ch.chapterNumber,
                title: ch.title,
                volumeNumber: ch.volumeNumber,
                volumeTitle: ch.volumeTitle,
                totalSegments: script.segments.count,
                verifiedCount: chVerified,
                approvedCount: chApproved,
                needsReviewCount: chNeedsReview,
                pendingOrFailedCount: chPendingOrFailed,
                exportReady: chBlocking.isEmpty && !script.segments.isEmpty,
                softExportReady: chHardBlocking.isEmpty && !script.segments.isEmpty,
                blockingSegmentIDs: chBlocking,
                hardBlockingSegmentIDs: chHardBlocking,
                softReviewSegmentIDs: chSoftReview,
                segments: entries
            ))
        }

        let inspectedM4B: M4BVerificationReport?
        if let m4bURL {
            inspectedM4B = try await M4BChapterReader.inspect(url: m4bURL)
        } else {
            inspectedM4B = nil
        }

        let report = ProjectVerificationReport(
            projectID: projectID,
            exportReady: allBlocking.isEmpty && totalSegs > 0,
            softExportReady: allHardBlocking.isEmpty && totalSegs > 0,
            totalSegments: totalSegs,
            verifiedSegments: totalVerified,
            approvedSegments: totalApproved,
            blockingSegmentIDs: allBlocking,
            hardBlockingSegmentIDs: allHardBlocking,
            softReviewSegmentIDs: allSoftReview,
            chapters: chapterReports,
            inspectedM4B: inspectedM4B
        )
        return (report, chapters, allChapters.count)
    }

    public func exportBook(
        projectID: String,
        format: ExportFormat,
        destinationURL: URL? = nil,
        chapterSpec: String? = nil,
        title: String? = nil,
        author: String? = nil,
        narrator: String? = nil,
        ambientFileURL: URL? = nil,
        ambientGainDB: Double = -24.0,
        ambientDuckingDB: Double = -8.0,
        chapterGapMs: Int = 1200,
        soundscapeEnabled: Bool = false,
        soundLibraryDirectory: URL? = nil,
        sfxHelperExecutable: URL? = nil,
        sfxLicenseTag: String? = nil,
        allowSoftReview: Bool = false,
        progress: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> BookExportReport {
        guard let project = try await store.project(id: projectID) else {
            throw EngineSDKError.projectNotFound(projectID)
        }
        let inspected = try await inspectBookForExport(projectID: projectID, chapterSpec: chapterSpec, ambientFileURL: ambientFileURL,
            soundscapeEnabled: soundscapeEnabled, soundLibraryDirectory: soundLibraryDirectory,
            sfxHelperExecutable: sfxHelperExecutable, sfxLicenseTag: sfxLicenseTag, allowSoftReview: allowSoftReview)
        let bookTitle = title ?? project.name
        let audioMode: ExportAudioMode = soundscapeEnabled ? .soundscape : (ambientFileURL == nil ? .dry : .ambient)
        let resolvedDestinationURL = destinationURL ?? SonookWorkspaceLayout.defaultAudiobookOutputURL(
            workspaceRoot: workspaceRoot,
            project: project,
            title: bookTitle,
            chapterNumbers: inspected.chapters.map(\.chapter.chapterNumber),
            totalChapterCount: inspected.totalChapterCount,
            audioMode: audioMode,
            format: format
        )
        let assetsRoot = workspaceRoot.appendingPathComponent(SonookWorkspaceLayout.assetsFolderName)
            .resolvingSymlinksInPath().standardizedFileURL
        let destination = resolvedDestinationURL.resolvingSymlinksInPath().standardizedFileURL
        let caseSensitive = try assetsRoot.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == true
        let insideAssets = destination.pathComponents.starts(with: assetsRoot.pathComponents) {
            caseSensitive ? $0 == $1 : $0.caseInsensitiveCompare($1) == .orderedSame
        }
        guard !insideAssets else {
            throw EngineSDKError.invalidInput("Export destination is inside immutable workspace assets")
        }
        let timelineURL = resolvedDestinationURL.deletingPathExtension().appendingPathExtension("timeline.json")

        let metadata = BookExportMetadata(
            title: bookTitle,
            author: author,
            narrator: narrator ?? "旁白",
            languageTag: "zh-Hans"
        )

        func report(for timeline: RenderedBookTimeline, dryHashes: [String: String], ambientAssetID: String? = nil,
                    verifiedM4B: M4BVerificationReport?, reusedExisting: Bool? = nil) -> BookExportReport {
            BookExportReport(projectID: projectID, format: format, outputPath: resolvedDestinationURL.path,
                timelinePath: timelineURL.path, sampleRate: timeline.sampleRate, durationSeconds: timeline.totalDurationSeconds,
                chapterCount: timeline.chapters.count, segmentCount: timeline.entries.count, ambientMixed: timeline.ambientMixed,
                ambientAssetID: ambientAssetID, renderFingerprint: timeline.renderFingerprint, drySegmentAssetSHA256s: dryHashes,
                verifiedM4B: verifiedM4B, reusedExisting: reusedExisting)
        }

        let previousTimeline = audioMode == .dry ? Self.readExportTimeline(at: timelineURL) : nil
        if let previousTimeline, author == nil, narrator == nil, chapterGapMs == 1200 || inspected.chapters.count <= 1,
           let existing = try await reusableBookExport(inspected, destination: resolvedDestinationURL, timeline: previousTimeline,
                                                       format: format, metadata: metadata) {
            progress("[Export] Reusing unchanged \(format.rawValue.uppercased()) at \(resolvedDestinationURL.path)")
            return report(for: previousTimeline, dryHashes: existing.dryHashes, verifiedM4B: existing.verifiedM4B, reusedExisting: true)
        }

        let render = try await renderBook(projectID: projectID, inspected: inspected, chapterGapMs: chapterGapMs,
            ambientFileURL: ambientFileURL, ambientGainDB: ambientGainDB, ambientDuckingDB: ambientDuckingDB,
            soundscapeEnabled: soundscapeEnabled, soundLibraryDirectory: soundLibraryDirectory,
            sfxHelperExecutable: sfxHelperExecutable, sfxLicenseTag: sfxLicenseTag, progress: progress)
        var timeline = render.timeline
        let directory = resolvedDestinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Inspect and identify our own encoding before publishing it, even if another export targets this path.
        let staged = directory.appendingPathComponent(".sonook-\(UUID().uuidString).\(format.rawValue)")
        defer { try? FileManager.default.removeItem(at: staged) }
        progress("[Export] Encoding \(format.rawValue.uppercased()) to \(resolvedDestinationURL.path)...")
        try await BookExporter.export(
            samples: render.samples,
            sampleRate: timeline.sampleRate,
            format: format,
            markers: timeline.chapters,
            metadata: metadata,
            to: staged
        )

        let verifiedM4B: M4BVerificationReport?
        if format == .m4b {
            verifiedM4B = try await M4BChapterReader.inspect(url: staged)
            progress("[Export] Verified M4B readback: \(verifiedM4B?.chapters.count ?? 0) embedded chapter(s).")
        } else {
            verifiedM4B = nil
        }

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var files: [String: ExportedAudioFile] = [:]
        if var previous = previousTimeline {
            let previousFiles = previous.exportedFiles
            previous.exportedFiles = nil
            if timeline == previous { files = previousFiles ?? [:] }
        }
        files[format.rawValue] = ExportedAudioFile(at: staged, format: format, metadata: metadata)
        timeline.exportedFiles = files
        let sidecar = try enc.encode(timeline)
        guard rename(staged.path, resolvedDestinationURL.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try sidecar.write(to: timelineURL, options: .atomic)
        return report(for: timeline, dryHashes: render.drySegmentHashes, ambientAssetID: render.ambientAssetID, verifiedM4B: verifiedM4B)
    }

    struct RenderedProduction {
        let samples: [Float]
        let timeline: RenderedBookTimeline
        let ambientAssetID: String?
        let drySegmentHashes: [String: String]
    }

    private static func readExportTimeline(at url: URL) -> RenderedBookTimeline? {
        guard let file = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              file.isRegularFile == true, (file.fileSize ?? 0) > 0,
              let data = try? Data(contentsOf: url),
              let timeline = try? JSONDecoder().decode(RenderedBookTimeline.self, from: data),
              timeline.schemaVersion == AudioCoreInfo.currentSchemaVersion else { return nil }
        return timeline
    }

    private func reusableBookExport(_ inspected: InspectedBook, destination: URL, timeline: RenderedBookTimeline,
                                    format: ExportFormat, metadata: BookExportMetadata) async throws
        -> (dryHashes: [String: String], verifiedM4B: M4BVerificationReport?)? {
        guard let output = ExportedAudioFile(at: destination, format: format, metadata: metadata),
              !timeline.ambientMixed, timeline.sampleRate > 0, timeline.totalFrames > 0,
              timeline.totalDurationSeconds == Double(timeline.totalFrames) / Double(timeline.sampleRate) else { return nil }

        if let recordedFiles = timeline.exportedFiles {
            guard output == recordedFiles[format.rawValue] else { return nil }
        } else {
            // Legacy timelines can identify their audio only when the basename is unambiguous.
            let stem = destination.deletingPathExtension()
            guard destination.pathExtension.lowercased() == format.rawValue,
                  !ExportFormat.allCases.contains(where: {
                      $0 != format && FileManager.default.fileExists(atPath: stem.appendingPathExtension($0.rawValue).path)
                  }) else { return nil }
            if format == .m4b, !(await M4BChapterReader.matchesDefaultMetadata(at: destination, title: metadata.title)) { return nil }
        }

        let chapters = inspected.chapters
        let titles = chapters.map(\.chapter.title)
        guard timeline.chapters.map(\.title) == titles,
              timeline.chapters.map(\.chapterID) == chapters.map(\.chapter.chapterID),
              timeline.entries.count == inspected.report.totalSegments else { return nil }

        var orderedHashes: [String] = []
        var dryHashes: [String: String] = [:]
        var masterSampleRate = 48_000
        for (index, item) in chapters.enumerated() {
            try Task.checkCancellation()
            let segments = item.script.segments
            for (offset, segment) in segments.enumerated() {
                let entry = timeline.entries[orderedHashes.count]
                let isLast = offset == segments.count - 1
                guard entry.chapterID == item.chapter.chapterID, entry.segmentID == segment.segmentID,
                      entry.speakerID == segment.speakerID, entry.sourceSpan == segment.sourceSpan,
                      entry.pauseAfterMs == (isLast ? 0 : (segment.direction.pauseAfterMs ?? 350)),
                      let id = segment.audioArtifactID, let record = try await store.asset(id: id) else { return nil }
                if orderedHashes.isEmpty { masterSampleRate = record.sampleRate ?? 48_000 }
                orderedHashes.append(record.fileSHA256)
                dryHashes[segment.segmentID] = record.fileSHA256
                // A prior non-default gap also has the same fingerprint when switching back to the default.
                if isLast && index + 1 < chapters.count {
                    let end = timeline.chapters[index].endFrameExclusive
                    guard let gapFrames = Int64(exactly: (Double(masterSampleRate) * 1200 / 1000).rounded(.towardZero)),
                          entry.endFrameExclusive >= 0, end >= entry.endFrameExclusive,
                          end - entry.endFrameExclusive == gapFrames else { return nil }
                }
            }
        }
        guard timeline.sampleRate == masterSampleRate,
              timeline.renderFingerprint == Self.renderFingerprint(for: inspected, sampleRate: masterSampleRate,
                                                                  segmentHashes: orderedHashes) else { return nil }

        let duration: Double
        let verifiedM4B: M4BVerificationReport?
        if format == .m4b {
            guard let readback = try? await M4BChapterReader.inspect(url: destination),
                  readback.chapters.map(\.title) == titles else { return nil }
            verifiedM4B = readback
            duration = readback.durationSeconds
        } else {
            guard let seconds = await BookExporter.inspectExistingDurationSeconds(at: destination) else { return nil }
            verifiedM4B = nil
            duration = seconds
        }
        let expected = timeline.totalDurationSeconds
        guard duration.isFinite, duration > 0, abs(duration - expected) <= max(0.5, expected * 0.02) else { return nil }
        return (dryHashes, verifiedM4B)
    }

    private static func renderFingerprint(for inspected: InspectedBook, sampleRate: Int, segmentHashes: [String],
                                          ambientTrack: AmbientTrackSpec? = nil) -> String {
        let config = ChapterRenderConfig(chapterID: inspected.chapters.map(\.chapter.chapterID).joined(separator: "+"),
                                         sampleRate: sampleRate, targetRMSDBFS: -20, ambientTrack: ambientTrack)
        return config.renderFingerprint(segmentAssetHashes: segmentHashes)
    }

    static func validateSoundscapeOptions(enabled: Bool, library: URL?, helper: URL?, license: String?) throws {
        guard enabled || (library == nil && helper == nil && license == nil) else {
            throw EngineSDKError.invalidInput("Sound library and SFX options require soundscape export")
        }
        guard license == nil || helper != nil else {
            throw EngineSDKError.invalidInput("An SFX license override requires an SFX helper")
        }
    }

    func inspectBookForExport(projectID: String, chapterSpec: String?, ambientFileURL: URL? = nil,
                              soundscapeEnabled: Bool, soundLibraryDirectory: URL?, sfxHelperExecutable: URL?,
                              sfxLicenseTag: String?, allowSoftReview: Bool = false) async throws -> InspectedBook {
        try Self.validateSoundscapeOptions(enabled: soundscapeEnabled, library: soundLibraryDirectory,
                                           helper: sfxHelperExecutable, license: sfxLicenseTag)
        guard !soundscapeEnabled || ambientFileURL == nil else {
            throw EngineSDKError.invalidInput("Choose a manual ambient bed or a planned soundscape for this export")
        }

        // Formal Export Gate: every segment MUST be verified OR explicitly approved with intact SHA-256 WAV
        // (unless single-command soft-review mode is active, in which case hard defects still strictly block).
        let inspected = try await inspectBook(projectID: projectID, chapterSpec: chapterSpec, allowSoftReview: allowSoftReview)
        if allowSoftReview {
            guard inspected.report.softExportReady else {
                throw EngineSDKError.exportGateBlocked(inspected.report.hardBlockingSegmentIDs)
            }
        } else {
            guard inspected.report.exportReady else {
                throw EngineSDKError.exportGateBlocked(inspected.report.blockingSegmentIDs)
            }
        }

        return inspected
    }

    func renderBook(projectID: String, inspected: InspectedBook, chapterGapMs: Int,
                    ambientFileURL: URL? = nil, ambientGainDB: Double = -24, ambientDuckingDB: Double = -8,
                    soundscapeEnabled: Bool, soundLibraryDirectory: URL?, sfxHelperExecutable: URL?,
                    sfxLicenseTag: String?, progress: @Sendable (String) -> Void) async throws -> RenderedProduction {
        var soundscapes: [(ChapterSoundscapePlan, ScriptDocument)] = []
        var chapterInputs: [ChapterAudioInput] = []
        var drySegmentHashes: [String: String] = [:]
        var orderedHashes: [String] = []
        var masterSampleRate = 48_000
        var hasSampleRate = false

        for (ch, script) in inspected.chapters {
            try Task.checkCancellation()
            if soundscapeEnabled {
                let plan = try await soundscape(for: ch, script: script)
                soundscapes.append((plan, script))
            }
            var segAudio: [(segment: ScriptSegment, samples: [Float], sampleRate: Int)] = []
            for seg in script.segments {
                guard let assetID = seg.audioArtifactID,
                      let rec = try await store.asset(id: assetID),
                      try await store.verifyAssetIntegrity(assetID: assetID) else {
                    throw EngineSDKError.exportGateBlocked([seg.segmentID])
                }
                let wavURL = try await store.resolveFileURL(for: assetID)
                let (samples, sr) = try PCMCodec.readMonoSamples(from: wavURL)
                if !hasSampleRate {
                    masterSampleRate = sr
                    hasSampleRate = true
                }
                drySegmentHashes[seg.segmentID] = rec.fileSHA256
                orderedHashes.append(rec.fileSHA256)
                segAudio.append((seg, samples, sr))
            }
            chapterInputs.append(ChapterAudioInput(chapterID: ch.chapterID, title: ch.title, segments: segAudio))
        }

        progress("[Export] Assembling \(chapterInputs.count) chapter(s) at \(masterSampleRate) Hz...")
        let (dryPCM, markers, entries) = try PCMCodec.assembleBookPCM(
            chapters: chapterInputs,
            sampleRate: masterSampleRate,
            chapterGapMs: chapterGapMs
        )

        var finalPCM = dryPCM
        var ambientSpec: AmbientTrackSpec?
        var ambientAssetID: String?

        if let ambientURL = ambientFileURL {
            guard FileManager.default.fileExists(atPath: ambientURL.path) else {
                throw EngineSDKError.invalidInput("Ambient audio file not found: \(ambientURL.path)")
            }
            let ambientBytes = try Data(contentsOf: ambientURL)
            let ambientExt = ambientURL.pathExtension.isEmpty ? "wav" : ambientURL.pathExtension.lowercased()
            let (ambientSamples, ambientSR) = try PCMCodec.readMonoSamples(from: ambientURL, targetSampleRate: masterSampleRate)
            let ambientAsset = try await store.commitBytes(
                ambientBytes,
                projectID: projectID,
                kind: .ambientBed,
                fileExtension: ambientExt,
                sampleRate: ambientSR,
                frameCount: ambientSamples.count,
                provenance: AssetProvenance(providerID: "user-ambient-bed", modelID: ambientURL.lastPathComponent)
            )
            ambientAssetID = ambientAsset.assetID
            let spec = AmbientTrackSpec(
                assetID: ambientAsset.assetID,
                presetName: ambientURL.deletingPathExtension().lastPathComponent,
                gainDB: ambientGainDB,
                duckingDB: ambientDuckingDB
            )
            ambientSpec = spec
            progress(String(format: "[Export] Mixing optional ambient bed '%@' (gain=%.1f dB, duck=%.1f dB)...", ambientURL.lastPathComponent, ambientGainDB, ambientDuckingDB))
            finalPCM = AmbientAudioMixer.mix(
                drySpeech: dryPCM,
                sampleRate: masterSampleRate,
                ambient: AmbientMixInput(ambientSamples: ambientSamples, ambientSampleRate: ambientSR, spec: spec)
            )
        }

        let renderFP = Self.renderFingerprint(for: inspected, sampleRate: masterSampleRate,
                                              segmentHashes: orderedHashes, ambientTrack: ambientSpec)

        var timeline = RenderedBookTimeline(
            sampleRate: masterSampleRate,
            totalFrames: Int64(finalPCM.count),
            totalDurationSeconds: Double(finalPCM.count) / Double(masterSampleRate),
            ambientMixed: ambientSpec != nil,
            renderFingerprint: renderFP,
            chapters: markers,
            entries: entries
        )
        if soundscapeEnabled {
            let render = try await renderSoundscape(projectID: projectID, drySpeech: dryPCM, timeline: timeline,
                chapters: soundscapes, libraryDirectory: soundLibraryDirectory, helperExecutable: sfxHelperExecutable,
                license: sfxLicenseTag, progress: progress)
            finalPCM = render.samples
            timeline = render.timeline
        }
        return RenderedProduction(samples: finalPCM, timeline: timeline,
                                  ambientAssetID: ambientAssetID, drySegmentHashes: drySegmentHashes)
    }

    // MARK: - Model Resolution Helper

    internal func resolveModelEntry(
        explicitID: String?,
        kind: ModelKind,
        preferProviderContaining: String? = nil
    ) async throws -> ModelRegistryEntry {
        if let id = explicitID, !id.isEmpty {
            guard let entry = try await store.model(id: id) else {
                throw EngineSDKError.modelNotConfigured("Model '\(id)' is not registered.")
            }
            guard entry.kind == kind else {
                throw EngineSDKError.invalidInput("Model '\(id)' has kind '\(entry.kind.rawValue)', expected '\(kind.rawValue)'.")
            }
            return entry
        }
        let candidates = try await store.listModels(kind: kind)
        if let hint = preferProviderContaining,
           let matched = candidates.first(where: { $0.providerID.contains(hint) }) {
            return matched
        }
        if let first = candidates.first {
            return first
        }
        throw EngineSDKError.modelNotConfigured("No \(kind.rawValue) model registered in workspace. Run `sonook model register` first.")
    }
}
