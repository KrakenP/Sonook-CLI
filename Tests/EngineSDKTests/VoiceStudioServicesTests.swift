import AudioCore
import AudioRenderKit
@testable import EngineSDK
import Foundation
import os
import Testing

private actor StudioSpeech: InteractiveSpeechProviding {
    private(set) var requests: [SpeechRequest] = []

    private var duringSynthesis: (@Sendable () async throws -> Void)?

    func performDuringSynthesis(_ action: @escaping @Sendable () async throws -> Void) {
        duringSynthesis = action
    }

    func synthesize(_ request: SpeechRequest, using entry: ModelRegistryEntry) async throws -> SynthesizedAudio {
        requests.append(request)
        try await duringSynthesis?()
        let samples = (0..<4800).map { Float(sin(Double($0) * 0.1)) * 0.2 }
        return try SynthesizedAudio(pcmSamples: samples, sampleRate: 24_000, metrics: metrics(entry))
    }

    func transcribe(_ request: ASRRequest, using entry: ModelRegistryEntry) -> TranscriptResult {
        TranscriptResult(text: "早上好。", metrics: metrics(entry))
    }

    private func metrics(_ entry: ModelRegistryEntry) -> InferenceMetrics {
        .init(providerID: entry.providerID, modelID: entry.modelID, modelRevision: entry.revision, inferenceDurationMs: 1)
    }
}

private struct StudioBook {
    let engine: SonookEngine
    let speech = StudioSpeech()
    let id: String
    let chapters: [ChapterRecord]
    let cards = [CharacterVoiceCard(characterID: "mei", canonicalName: "梅", voiceDesignPrompt: "轻快", locked: true),
                 CharacterVoiceCard(characterID: "char_narrator", canonicalName: "旁白", voiceDesignPrompt: "平静")]

    init(root: URL) async throws {
        engine = try SonookEngine(workspaceRoot: root, interactiveSpeech: speech)
        id = try await engine.createProject(name: "试音", preferredMainTTSModelID: "main").projectID
        let main = try await engine.registerModel(modelID: "main", kind: .tts, providerID: "fake-tts",
                                                   localPath: root.path, estimatedPeakMiB: 256)
        _ = try await engine.registerModel(modelID: "design", kind: .tts, providerID: "fake-voice-design",
                                           localPath: root.path, estimatedPeakMiB: 256)
        _ = try await engine.registerModel(modelID: "asr", kind: .asr, providerID: "fake-asr",
                                           localPath: root.path, estimatedPeakMiB: 256)
        let source = root.appendingPathComponent("book.txt")
        try Data("第一章\n早上好。风停了。\n第二章\n坐下吧。天晴了。".utf8).write(to: source)
        chapters = try await engine.importBook(projectID: id, fileURL: source).chapters
        try await engine.store.saveCatalog(.init(projectID: id, cards: cards))
        for ch in chapters {
            let first = ch.chapterNumber == 1
            let heading = first ? "第一章\n" : "第二章\n"
            let lines = first ? ["早上好。", "风停了。"] : ["坐下吧。", "天晴了。"]
            var offset = ch.sourceSpan.start + heading.utf8.count
            var segments: [ScriptSegment] = []
            for (index, line) in lines.enumerated() {
                let card = cards[index]
                let sid = "\(card.characterID)-\(ch.chapterNumber)"
                var segment = ScriptSegment(segmentID: sid, chapterID: ch.chapterID, sourceDocumentRevision: ch.sourceDocumentRevision,
                    sourceSpan: try SourceSpan(start: offset, endExclusive: offset + line.utf8.count), sourceText: line,
                    spokenText: line, speakerID: card.characterID, voiceProfileRevision: "1", scriptRevision: 1, status: .verified)
                offset += line.utf8.count
                let fingerprint = card.synthesisFingerprint(chapterIndex: ch.chapterNumber, spokenText: line,
                    direction: segment.direction, providerID: main.providerID, modelID: main.modelID, modelRevision: main.revision)
                let samples = Array(repeating: Float(ch.chapterNumber + index * 3) * 0.02, count: 2400)
                let wav = try PCMCodec.encodeWAVData(samples: samples, sampleRate: 24_000)
                let asset = try await engine.store.commitBytes(wav, projectID: id, kind: .segmentWAV, fileExtension: "wav",
                    sampleRate: 24_000, frameCount: samples.count, provenance: .init(sourceDocumentRevision: ch.sourceDocumentRevision,
                        chapterID: ch.chapterID, segmentID: sid, characterID: card.characterID, scriptRevision: 1,
                        providerID: main.providerID, modelID: main.modelID, modelRevision: main.revision, inputFingerprint: fingerprint))
                segment.audioArtifactID = asset.assetID
                segments.append(segment)
            }
            try await engine.store.saveScript(.init(chapterID: ch.chapterID, sourceDocumentRevision: ch.sourceDocumentRevision,
                scriptRevision: 1, segments: segments), projectID: id)
        }
    }

    func preview(for character: String = "mei") async throws -> VoiceAuditionPreview {
        try await engine.previewCharacterVoice(projectID: id, characterID: character, voiceDesignPrompt: "  清亮\n",
                                               auditionText: " 早安。 ", seed: 99)
    }

    func scripts() async throws -> [ScriptDocument] { try await engine.store.listScripts(projectID: id) }

    func resumeFixture(status: NodeStatus) async throws -> String {
        let id = UUID().uuidString
        let date = "2026-01-01T00:00:00Z"
        let cfg = AudiobookMLXJobConfig(chapterIDs: [chapters[0].chapterID], chapterNumbersByID: [chapters[0].chapterID: 1],
                                       auditionTTSModelID: "design", mainTTSModelID: "main", asrModelID: "asr")
        let config = String(decoding: try JSONEncoder().encode(cfg), as: UTF8.self)
        let checkpoint = try #require(try await scripts().first?.segments.first?.audioArtifactID)
        let completed = JobNodeRecord(nodeID: "done", jobID: id, kind: "mlx_stage_barrier", status: .completed,
            inputFingerprint: "done", attemptCount: 1, outputAssetID: checkpoint, createdAtISO8601: date)
        let next = JobNodeRecord(nodeID: "tts", jobID: id, kind: "mlx_book_tts_segment", status: status,
            inputFingerprint: "tts", payloadJSON: "{\"chapter_id\":\"\(chapters[0].chapterID)\",\"segment_id\":\"mei-1\"}",
            attemptCount: 1, maxAttempts: 1, leaseOwner: status == .running ? "interrupted-worker" : nil,
            leaseExpiresAtISO8601: status == .running ? date : nil, createdAtISO8601: date)
        let jobStatus = try #require(JobStatus(rawValue: status.rawValue))
        try await engine.store.createJob(.init(jobID: id, projectID: self.id, workflowKind: "audiobook-mlx",
            status: jobStatus, configJSON: config, createdAtISO8601: date),
            nodes: [completed, next], edges: [.init(jobID: id, fromNodeID: "done", toNodeID: "tts", requiresVerified: true)])
        return id
    }
}

@Suite struct VoiceStudioServicesTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

    @Test func guidedPlaybackReplacesOldWrongTakeAndNeverSubstitutesAnAnchor() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let book = try await StudioBook(root: root)
        let preview = try await book.preview(for: "mei")
        _ = try await book.engine.updateCharacterVoiceCard(projectID: book.id, characterID: "mei",
            expectedCatalogRevision: 1, adoptPreview: preview)
        var project = try #require(try await book.engine.store.project(id: book.id))
        project.options.guidedProduction = GuidedProduction(format: .m4a)
        try await book.engine.store.saveProject(project)
        let old = try await book.engine.store.commitBytes(Data("old sample".utf8), projectID: book.id, kind: .voiceAudition,
            fileExtension: "wav", sampleRate: 24_000, frameCount: 10,
            provenance: .init(chapterID: book.chapters[0].chapterID, segmentID: "char_narrator-1", characterID: "mei",
                              modelID: "main", inputFingerprint: preview.fileSHA256))
        let oldURL = try await book.engine.store.resolveFileURL(for: old.assetID)
        let url = try #require(try await book.engine.auditionAudioURL(forCharacterID: "mei", inProjectID: book.id))
        #expect(url != oldURL)
        #expect(await book.speech.requests.last?.text == "早上好。")
        let count = await book.speech.requests.count
        #expect(try await book.engine.auditionAudioURL(forCharacterID: "mei", inProjectID: book.id) == url)
        #expect(await book.speech.requests.count == count)
        for var script in try await book.engine.store.listScripts(projectID: book.id) {
            for i in script.segments.indices where script.segments[i].speakerID == "mei" {
                script.segments[i].spokenText = "沙……沙……"
            }
            try await book.engine.store.saveScript(script, projectID: book.id)
        }
        #expect(try await book.engine.auditionAudioURL(forCharacterID: "mei", inProjectID: book.id) == nil)
        await #expect(throws: EngineSDKError.self) {
            _ = try await book.engine.previewCharacterVoice(projectID: book.id, characterID: "mei", voiceDesignPrompt: "轻柔")
        }
        #expect(await book.speech.requests.count == count)
        #expect(try await book.engine.store.verifyAssetIntegrity(assetID: old.assetID))
    }

    @Test func previewUsesRequestedDirectionAndKeepsCatalogIntact() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let book = try await StudioBook(root: root)
        let before = try await book.engine.store.loadCatalog(projectID: book.id)
        let preview = try await book.preview(for: "char_narrator")
        #expect(preview.voiceDesignPrompt == "清亮" && preview.auditionText == "早安。" && preview.seed == 99)
        let request = try #require(await book.speech.requests.first)
        #expect(request.text == preview.auditionText && request.parameters["voice_design_prompt"] == preview.voiceDesignPrompt)
        #expect(request.parameters["seed"] == "99" && request.parameters["temperature"] == "0.35")
        let asset = try #require(try await book.engine.store.asset(id: preview.previewAssetID))
        #expect(asset.kind == .voiceAudition && asset.projectID == book.id && asset.provenance.characterID == preview.characterID)
        #expect(asset.provenance.modelRevision == "local" && preview.fileSHA256 == asset.fileSHA256)
        #expect(preview.providerID == "fake-voice-design" && preview.modelID == "design")
        let (samples, rate) = try PCMCodec.readMonoSamples(from: URL(fileURLWithPath: preview.previewFilePath))
        #expect(samples.count == 4800 && rate == preview.sampleRate && preview.durationSeconds == 0.2)
        let defaults = try await book.engine.previewCharacterVoice(projectID: book.id, characterID: "mei",
            voiceDesignPrompt: "温和", auditionText: "  ", auditionTTSModelID: "main")
        #expect(defaults.modelID == "main" && defaults.seed == 42 && !defaults.auditionText.isEmpty)
        await #expect(throws: EngineSDKError.self) {
            try await book.engine.previewCharacterVoice(projectID: book.id, characterID: "mei", voiceDesignPrompt: " \n")
        }
        #expect(await book.speech.requests.count == 2)
        #expect(try await book.engine.store.loadCatalog(projectID: book.id) == before)
    }

    @Test func lockEditAndNoOpPreserveEverySegmentAndRejectStaleRevision() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let book = try await StudioBook(root: root)
        let before = try await book.scripts()
        let report = try await book.engine.updateCharacterVoiceCard(projectID: book.id, characterID: "mei",
                                                                    expectedCatalogRevision: 1, locked: false)
        #expect(!report.card.locked && report.card.revision == 2 && report.catalogRevision == 2)
        #expect(report.affectedSegmentIDs.isEmpty && report.affectedChapterIDs.isEmpty)
        #expect(report.reusableSegmentCount == 4 && report.totalSegmentCount == 4)
        let noOp = try await book.engine.updateCharacterVoiceCard(projectID: book.id, characterID: "mei",
            expectedCatalogRevision: 2, voiceDesignPrompt: "\n ", locked: false)
        #expect(noOp == report)
        do {
            _ = try await book.engine.updateCharacterVoiceCard(projectID: book.id, characterID: "mei",
                                                                expectedCatalogRevision: 1, locked: true)
            Issue.record("Stale edit succeeded")
        } catch EngineSDKError.invalidInput(let message) {
            #expect(message == "Catalog revision mismatch: expected 1, actual 2")
        }
        #expect(try await book.scripts() == before)
    }

    @Test func adoptingPreviewInvalidatesOnlyItsCharacterAcrossChapters() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let book = try await StudioBook(root: root)
        let before = try await book.scripts()
        let assets = try await book.engine.store.listAssets(projectID: book.id, kind: .segmentWAV)
        let preview = try await book.preview()
        let report = try await book.engine.updateCharacterVoiceCard(projectID: book.id, characterID: "mei",
            expectedCatalogRevision: 1, voiceDesignPrompt: "忽略", adoptPreview: preview)
        let anchor = try #require(report.card.timbreAnchor)
        #expect(report.card.locked && report.card.voiceDesignPrompt == preview.voiceDesignPrompt)
        #expect(anchor.assetID == preview.previewAssetID && anchor.fileSHA256 == preview.fileSHA256)
        #expect(anchor.generatorProviderID == preview.providerID && anchor.generatorModelID == preview.modelID)
        #expect(anchor.designPrompt == preview.voiceDesignPrompt && anchor.auditionText == preview.auditionText)
        #expect(anchor.durationSeconds == preview.durationSeconds && anchor.sampleRate == preview.sampleRate)
        #expect(report.affectedSegmentIDs == ["mei-1", "mei-2"] && report.affectedChapterIDs == book.chapters.map(\.chapterID))
        #expect(report.reusableSegmentCount == 2 && report.totalSegmentCount == 4)
        let stored = try #require(try await book.engine.store.loadCatalog(projectID: book.id))
        #expect(stored.revision == 2 && stored.cards == [report.card, book.cards[1]])
        #expect(try await book.scripts() == before)
        #expect(try await book.engine.store.listAssets(projectID: book.id, kind: .segmentWAV) == assets)
        for asset in assets { #expect(try await book.engine.store.verifyAssetIntegrity(assetID: asset.assetID)) }
    }

    @Test func rejectsForeignPreviewForgedOwnershipAndDamagedAudio() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let book = try await StudioBook(root: root)
        let preview = try await book.preview()
        let other = try await book.engine.createProject(name: "另一本")
        try await book.engine.store.saveCatalog(.init(projectID: other.projectID, cards: book.cards))
        func reject(_ p: VoiceAuditionPreview, project: String, character: String) async {
            await #expect(throws: EngineSDKError.self) {
                try await book.engine.updateCharacterVoiceCard(projectID: project, characterID: character,
                                                               expectedCatalogRevision: 1, adoptPreview: p)
            }
        }
        await reject(preview, project: other.projectID, character: "mei")
        await reject(preview, project: book.id, character: "char_narrator")
        func forging(_ field: String, _ value: String) throws -> VoiceAuditionPreview {
            var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(preview)) as? [String: Any])
            json[field] = value
            return try JSONDecoder().decode(VoiceAuditionPreview.self, from: JSONSerialization.data(withJSONObject: json))
        }
        await reject(try forging("project_id", other.projectID), project: other.projectID, character: "mei")
        await reject(try forging("character_id", "char_narrator"), project: book.id, character: "char_narrator")
        await reject(try forging("file_sha256", "tampered"), project: book.id, character: "mei")
        try Data("corrupt".utf8).write(to: URL(fileURLWithPath: preview.previewFilePath))
        await reject(preview, project: book.id, character: "mei")
        for id in [book.id, other.projectID] {
            #expect(try await book.engine.store.loadCatalog(projectID: id) == .init(projectID: id, cards: book.cards))
        }
    }

    @Test func earlyCatalogEditsAndConcurrentRevisionCheck() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try SonookEngine(workspaceRoot: root)
        let peer = try SonookEngine(workspaceRoot: root)
        let id = try await engine.createProject(name: "新书").projectID
        let catalog = CharacterVoiceCatalog(projectID: id, cards: [.init(characterID: "c", canonicalName: "梅")])
        try await engine.store.saveCatalog(catalog)
        let edit = try await engine.updateCharacterVoiceCard(projectID: id, characterID: "c", expectedCatalogRevision: 1,
                                                             voiceDesignPrompt: "  沉静  ")
        #expect(edit.card.voiceDesignPrompt == "沉静" && edit.totalSegmentCount == 0 && edit.affectedSegmentIDs.isEmpty)
        let source = root.appendingPathComponent("book.txt")
        try Data("原文".utf8).write(to: source)
        _ = try await engine.importBook(projectID: id, fileURL: source)
        let revisions = try await withThrowingTaskGroup(of: Int.self) { group in
            for (editor, prompt) in [(engine, "轻快"), (peer, "温和")] {
                group.addTask {
                    do {
                        return try await editor.updateCharacterVoiceCard(projectID: id, characterID: "c",
                            expectedCatalogRevision: 2, voiceDesignPrompt: prompt).catalogRevision
                    } catch EngineSDKError.invalidInput(let message) {
                        #expect(message == "Catalog revision mismatch: expected 2, actual 3")
                        return 0
                    }
                }
            }
            var results: [Int] = []
            for try await result in group { results.append(result) }
            return results.sorted()
        }
        #expect(revisions == [0, 3])
    }

    @Test func rebuildReexportsInOrderAndRetainsVerifiedWAVOnQARejection() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let book = try await StudioBook(root: root)
        let old = try await book.engine.exportBook(projectID: book.id, format: .m4a)
        let audioURL = URL(fileURLWithPath: old.outputPath)
        let oldFrameCount = try PCMCodec.readMonoSamples(from: audioURL).samples.count
        let before = try await book.scripts().flatMap(\.segments)
        let preview = try await book.preview()
        _ = try await book.engine.updateCharacterVoiceCard(projectID: book.id, characterID: "mei",
                                                          expectedCatalogRevision: 1, adoptPreview: preview)
        let events = OSAllocatedUnfairLock(initialState: [BuildProgressEvent]())
        let report = try await book.engine.rebuildSegmentsAndReexport(projectID: book.id,
            segmentIDs: ["mei-2", "mei-1", "mei-2"], exportMode: .singleFile, seed: 16, onEvent: { event in events.withLock { $0.append(event) } })
        #expect(report.requestedSegmentIDs == ["mei-2", "mei-1"] && report.swappedSegmentIDs == ["mei-1"])
        #expect(report.needsReviewSegmentIDs == ["mei-2"] && report.preservedSegmentIDs == ["mei-2"])
        #expect(report.blockingSegmentIDs.isEmpty && report.exportReady)
        #expect(report.exportPath == old.outputPath && report.timelinePath == old.timelinePath)
        let timeline = try JSONDecoder().decode(RenderedBookTimeline.self, from: Data(contentsOf: URL(fileURLWithPath: old.timelinePath)))
        #expect(timeline.renderFingerprint != old.renderFingerprint)
        #expect(timeline.entries.map(\.segmentID) == before.map(\.segmentID))
        #expect(try PCMCodec.readMonoSamples(from: audioURL).samples.count > oldFrameCount)
        let received = events.withLock { $0 }
        #expect(received.map(\.stage) == [.synthesizing, .synthesizing, .exporting, .exporting, .exporting])
        #expect(received.compactMap(\.completed) == [0, 1, 0, 0, 1] && received.compactMap(\.total) == [2, 2, 1, 1, 1])
        #expect(received.compactMap(\.subphase) == ["rebuild", "rebuild"])
        let requests = await book.speech.requests.dropFirst()
        #expect(requests.map(\.text) == ["坐下吧。", "早上好。"])
        #expect(requests.allSatisfy { $0.parameters["ref_audio_path"] == preview.previewFilePath && $0.parameters["seed"] == "16" })
        let after = try await book.scripts().flatMap(\.segments)
        #expect(after.filter { $0.segmentID != "mei-1" } == before.filter { $0.segmentID != "mei-1" })
        #expect(after.first?.audioArtifactID != before.first?.audioArtifactID)
        for assetID in before.compactMap(\.audioArtifactID) {
            #expect(try await book.engine.store.verifyAssetIntegrity(assetID: assetID))
        }
    }

    @Test func rebuildOnlyReexportsChaptersWithSwappedSegments() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let book = try await StudioBook(root: root)
        let originals = try await book.engine.exportBookTargets(projectID: book.id, format: .wav)
        try #require(originals.count == 2)
        let untouched = [originals[1].outputPath, originals[1].timelinePath]
        let timestamp = Date(timeIntervalSince1970: 100)
        for path in untouched {
            try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: path)
        }
        let report = try await book.engine.rebuildSegmentsAndReexport(
            projectID: book.id, segmentIDs: ["mei-2", "mei-1"], format: .wav
        )
        #expect(report.swappedSegmentIDs == ["mei-1"] && report.preservedSegmentIDs == ["mei-2"])
        #expect(report.exportPath == originals[0].outputPath && report.timelinePath == originals[0].timelinePath)
        let timeline = try JSONDecoder().decode(RenderedBookTimeline.self,
            from: Data(contentsOf: URL(fileURLWithPath: originals[0].timelinePath)))
        #expect(timeline.renderFingerprint != originals[0].renderFingerprint)
        #expect(Set(timeline.entries.map(\.chapterID)) == [book.chapters[0].chapterID])
        for path in untouched {
            #expect(try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date == timestamp)
        }

        let retained = try await book.engine.rebuildSegmentsAndReexport(projectID: book.id, segmentIDs: ["mei-2"], format: .wav)
        #expect(retained.swappedSegmentIDs.isEmpty && retained.exportPath == originals[1].outputPath)
    }

    @Test func rebuildUsesSoftReviewGateForAllChapterFallback() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let book = try await StudioBook(root: root)
        var script = try #require(try await book.scripts().first)
        script.segments[0].status = .needsReview
        try await book.engine.store.saveScript(script, projectID: book.id)
        let strict = try await book.engine.rebuildSegmentsAndReexport(projectID: book.id, segmentIDs: [])
        #expect(!strict.exportReady && strict.blockingSegmentIDs == ["mei-1"] && strict.exportPath == nil)
        let soft = try await book.engine.rebuildSegmentsAndReexport(projectID: book.id, segmentIDs: [], allowSoftReview: true)
        #expect(soft.exportReady && soft.blockingSegmentIDs.isEmpty)
        for chapter in book.chapters {
            let reader = try await book.engine.loadReaderChapter(projectID: book.id, chapterID: chapter.chapterID)
            #expect(reader.audioFilePath != nil && reader.timelinePath != nil)
        }
    }

    @Test func rebuildCancellationKeepsCheckpointsAndBlockedExportHasNoPaths() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let book = try await StudioBook(root: root)
        let before = try await book.scripts()
        let task = Task {
            try await book.engine.rebuildSegmentsAndReexport(projectID: book.id, segmentIDs: ["mei-1", "mei-2"]) { event in
                if event.completed == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        let after = try await book.scripts()
        #expect(after[0].segments[0].audioArtifactID != before[0].segments[0].audioArtifactID)
        #expect(after[1] == before[1])
        var blocked = after[1]
        blocked.segments[0].status = .pending
        blocked.segments[0].audioArtifactID = nil
        try await book.engine.store.saveScript(blocked, projectID: book.id)
        let report = try await book.engine.rebuildSegmentsAndReexport(projectID: book.id, segmentIDs: ["mei-2"])
        #expect(report.swappedSegmentIDs == ["mei-2"] && report.needsReviewSegmentIDs == ["mei-2"])
        #expect(report.preservedSegmentIDs.isEmpty && report.blockingSegmentIDs == ["mei-2"])
        #expect(!report.exportReady && report.exportPath == nil && report.timelinePath == nil)
    }

    @Test(arguments: [false, true]) func rebuildNeverOverwritesConcurrentEdits(toTarget: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let book = try await StudioBook(root: root)
        let peer = try SonookEngine(workspaceRoot: root)
        let chapterID = book.chapters[0].chapterID
        let index = toTarget ? 0 : 1
        await book.speech.performDuringSynthesis {
            var script = try #require(try await peer.store.loadScript(projectID: book.id, chapterID: chapterID))
            script.segments[index].status = .needsReview
            try await peer.store.saveScript(script, projectID: book.id)
        }
        if toTarget {
            await #expect(throws: WorkflowStoreError.self) {
                try await book.engine.rebuildSegmentsAndReexport(projectID: book.id, segmentIDs: ["mei-1"])
            }
        } else {
            let report = try await book.engine.rebuildSegmentsAndReexport(projectID: book.id, segmentIDs: ["mei-1"])
            #expect(report.swappedSegmentIDs == ["mei-1"] && report.blockingSegmentIDs == ["char_narrator-1"])
        }
        let saved = try #require(try await peer.store.loadScript(projectID: book.id, chapterID: chapterID))
        #expect(saved.segments[index].status == .needsReview)
    }

    @Test(arguments: [NodeStatus.cancelled, .failed, .paused, .running]) func resumeExportsSelectedChapterFromCheckpoint(status: NodeStatus) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let book = try await StudioBook(root: root)
        let job = try await book.resumeFixture(status: status)
        let prior = try #require(try await book.engine.jobSnapshot(jobID: job))
        let events = OSAllocatedUnfairLock(initialState: [BuildProgressEvent]())
        let report = try await book.engine.resumeBuild(projectID: book.id, jobID: job, format: .wav, chapterSpec: "1") { event in
            events.withLock { $0.append(event) }
        }
        #expect(report.projectID == book.id && report.jobID == job && report.status == .completed)
        #expect(report.chapterCount == 1 && report.characterCount == 2 && report.blockingSegmentIDs.isEmpty)
        let export = try #require(report.export)
        let timeline = try JSONDecoder().decode(RenderedBookTimeline.self, from: Data(contentsOf: URL(fileURLWithPath: export.timelinePath)))
        #expect(URL(fileURLWithPath: export.outputPath).lastPathComponent == "001_第一章.wav")
        #expect(report.exports?.map(\.outputPath) == [export.outputPath])
        #expect(timeline.entries.map(\.segmentID) == ["mei-1", "char_narrator-1"])
        #expect(try PCMCodec.readMonoSamples(from: URL(fileURLWithPath: export.outputPath)).0.count > 0)
        let received = events.withLock { $0 }
        #expect(received.filter { $0.subphase == "tts" }.compactMap(\.completed) == [0, 1])
        #expect(received.last?.stage == .exporting)
        let resumed = try #require(try await book.engine.jobSnapshot(jobID: job))
        #expect(resumed.job.status == .completed && resumed.nodes.first == prior.nodes.first)
        #expect(resumed.nodes.last?.status == .completed)
    }

    @Test func cancellingResumeLeavesCompletedCheckpointIntact() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let book = try await StudioBook(root: root)
        let job = try await book.resumeFixture(status: .cancelled)
        let before = try #require(try await book.engine.jobSnapshot(jobID: job)?.nodes.first)
        let start = AsyncStream<Void>.makeStream()
        let handle = OSAllocatedUnfairLock(initialState: Optional<Task<AudiobookBuildReport, any Error>>.none)
        let task = Task {
            var iterator = start.stream.makeAsyncIterator()
            _ = await iterator.next()
            return try await book.engine.resumeBuild(projectID: book.id, jobID: job) { event in
                if event.stage == .synthesizing { handle.withLock { $0?.cancel() } }
            }
        }
        handle.withLock { $0 = task }
        start.continuation.yield(())
        start.continuation.finish()
        await #expect(throws: CancellationError.self) { try await task.value }
        let stopped = try #require(try await book.engine.jobSnapshot(jobID: job))
        #expect(stopped.job.cancelRequested && stopped.nodes.first == before)
        let assetID = try #require(before.outputAssetID)
        #expect(try await book.engine.store.verifyAssetIntegrity(assetID: assetID))
    }

    @Test func resumeValidatesOwnershipAndReportsExportBlockers() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let book = try await StudioBook(root: root)
        let job = try await book.resumeFixture(status: .cancelled)
        let prior = try await book.engine.jobSnapshot(jobID: job)
        let other = try await book.engine.createProject(name: "另一本")
        await #expect(throws: EngineSDKError.self) { try await book.engine.resumeBuild(projectID: other.projectID, jobID: job) }
        #expect(try await book.engine.jobSnapshot(jobID: job) == prior)
        var blocked = try #require(try await book.scripts().last)
        blocked.segments[1].status = .needsReview
        try await book.engine.store.saveScript(blocked, projectID: book.id)
        let report = try await book.engine.resumeBuild(projectID: book.id, jobID: job)
        #expect(report.status == .needsReview && report.export == nil && report.blockingSegmentIDs == ["char_narrator-2"])
    }
}
