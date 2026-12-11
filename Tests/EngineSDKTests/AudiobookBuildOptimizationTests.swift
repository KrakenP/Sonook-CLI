import AudioCore
import AudioRenderKit
import ContentKit
@testable import EngineSDK
import Foundation
import Testing

@Suite("Single-Command Resume, Volume/Flat Export Layout & Soft/Strict Review Gating")
struct AudiobookBuildOptimizationTests {
    private func registerDummyModels(in engine: SonookEngine, root: URL) async throws {
        let specs: [(String, ModelKind, String)] = [
            ("dummy-llm", .llm, "mlx-swift-lm"),
            ("dummy-vd", .tts, "qwen3-tts-voice-design"),
            ("dummy-voxcpm2", .tts, "voxcpm2-mlx"),
            ("dummy-asr", .asr, "qwen3-asr-mlx")
        ]
        for (id, kind, provider) in specs {
            _ = try await engine.registerModel(modelID: id, kind: kind, providerID: provider, localPath: root.path, estimatedPeakMiB: 256)
        }
    }

    private func seedCompletedChapter(
        engine: SonookEngine,
        projectID: String,
        chapter: ChapterRecord,
        text: String,
        status: SegmentStatus,
        frequency: Double = 220,
        audit: SegmentQualityAudit? = nil
    ) async throws {
        let narrator = CharacterVoiceCard(
            characterID: "char_narrator",
            canonicalName: "旁白",
            voiceDesignPrompt: "旁白",
            locked: true
        )
        if try await engine.store.loadCatalog(projectID: projectID) == nil {
            try await engine.store.saveCatalog(CharacterVoiceCatalog(projectID: projectID, revision: 1, cards: [narrator]))
        }
        let samples = (0..<12_000).map { Float(sin(2.0 * .pi * frequency * Double($0) / 48_000.0) * 0.2) }
        let wav = try PCMCodec.encodeWAVData(samples: samples, sampleRate: 48_000)
        let dir = SegmentDirection(emotion: "calm", rate: 1.0, pauseAfterMs: 300)
        let fp = narrator.synthesisFingerprint(
            chapterIndex: chapter.chapterNumber,
            spokenText: text,
            direction: dir,
            providerID: "voxcpm2-mlx",
            modelID: "dummy-voxcpm2",
            modelRevision: "local"
        )
        let segID = "\(chapter.chapterID)_seg_0001"
        let asset = try await engine.store.commitBytes(
            wav,
            projectID: projectID,
            kind: .segmentWAV,
            fileExtension: "wav",
            sampleRate: 48_000,
            frameCount: samples.count,
            provenance: AssetProvenance(
                sourceDocumentRevision: chapter.sourceDocumentRevision,
                chapterID: chapter.chapterID,
                segmentID: segID,
                characterID: "char_narrator",
                scriptRevision: 1,
                providerID: "voxcpm2-mlx",
                modelID: "dummy-voxcpm2",
                modelRevision: "local",
                inputFingerprint: fp
            )
        )
        let seg = ScriptSegment(
            segmentID: segID,
            chapterID: chapter.chapterID,
            sourceDocumentRevision: chapter.sourceDocumentRevision,
            sourceSpan: chapter.sourceSpan,
            sourceText: text,
            spokenText: text,
            speakerID: "char_narrator",
            voiceProfileRevision: "char_narrator_rev_1",
            direction: dir,
            scriptRevision: 1,
            audioArtifactID: asset.assetID,
            status: status
        )
        try await engine.store.saveScript(
            ScriptDocument(
                chapterID: chapter.chapterID,
                sourceDocumentRevision: chapter.sourceDocumentRevision,
                scriptRevision: 1,
                segments: [seg]
            ),
            projectID: projectID
        )
        if let audit {
            let finalAudit = SegmentQualityAudit(
                segmentID: segID,
                wavAssetID: asset.assetID,
                rawTranscript: audit.rawTranscript,
                rawCER: audit.rawCER,
                adjustedCER: audit.adjustedCER,
                exemptions: audit.exemptions,
                nonExemptSubstitutions: audit.nonExemptSubstitutions,
                deletions: audit.deletions,
                insertions: audit.insertions,
                rmsDBFS: audit.rmsDBFS,
                verdictLabel: audit.verdictLabel,
                failureReasons: audit.failureReasons
            )
            let bytes = try JSONEncoder().encode(finalAudit)
            _ = try await engine.store.commitBytes(
                bytes,
                projectID: projectID,
                kind: .qualityReport,
                fileExtension: "json",
                sampleRate: nil,
                frameCount: nil,
                provenance: AssetProvenance(chapterID: chapter.chapterID, segmentID: segID)
            )
        }
    }

    private func exportFixture(in root: URL) async throws -> (SonookEngine, String, [ChapterRecord]) {
        let engine = try SonookEngine(workspaceRoot: root)
        let project = try await engine.createProject(name: "导出测试")
        let source = root.appendingPathComponent("book.txt")
        try Data("第一章 风声\n窗外起风了。\n\n第二章 雨声\n天上下雨了。\n".utf8).write(to: source)
        let imported = try await engine.importBook(projectID: project.projectID, fileURL: source)
        try #require(imported.chapters.count == 2)
        for chapter in imported.chapters {
            try await seedCompletedChapter(engine: engine, projectID: project.projectID, chapter: chapter,
                                           text: chapter.title, status: .verified)
        }
        return (engine, project.projectID, imported.chapters)
    }

    private func modificationDate(_ path: String) throws -> Date {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return try #require(attributes[.modificationDate] as? Date)
    }

    @Test("Unchanged chapter exports skip assembly and preserve both files", arguments: ExportFormat.allCases)
    func reuseUnchangedChapters(format: ExportFormat) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, project, _) = try await exportFixture(in: root)
        let first = try await engine.exportBookTargets(projectID: project, format: format)
        try #require(first.count == 2)
        let paths = first.flatMap { [$0.outputPath, $0.timelinePath] }
        for path in paths {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -10)], ofItemAtPath: path)
        }
        let dates = try paths.map(modificationDate)
        let second = try await engine.exportBookTargets(projectID: project, format: format, progress: { message in
            #expect(!message.contains("[Export] Assembling") && !message.contains("[Export] Encoding"))
        })
        try #require(second.count == 2)
        for (original, reused) in zip(first, second) {
            let freshData = try JSONEncoder().encode(original)
            let freshJSON = try #require(JSONSerialization.jsonObject(with: freshData) as? [String: Any])
            #expect(freshJSON["reused_existing"] == nil)
            #expect(try JSONDecoder().decode(BookExportReport.self, from: freshData).reusedExisting == nil)
            let reuseJSON = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(reused)) as? [String: Any])
            #expect(reused.reusedExisting == true && reuseJSON["reused_existing"] as? Bool == true)
            #expect(original.renderFingerprint == reused.renderFingerprint)
            #expect(original.drySegmentAssetSHA256s == reused.drySegmentAssetSHA256s)
            #expect(original.verifiedM4B == reused.verifiedM4B)
        }
        #expect(try paths.map(modificationDate) == dates)
    }

    @Test("Replacing a segment only re-encodes its chapter")
    func changedChapterReencoded() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, project, chapters) = try await exportFixture(in: root)
        let first = try await engine.exportBookTargets(projectID: project, format: .m4a)
        try #require(first.count == 2)
        for report in first {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -10)], ofItemAtPath: report.outputPath)
        }
        let dates = try first.map { try modificationDate($0.outputPath) }
        try await seedCompletedChapter(engine: engine, projectID: project, chapter: chapters[0], text: chapters[0].title,
                                       status: .verified, frequency: 440)
        let second = try await engine.exportBookTargets(projectID: project, format: .m4a)
        try #require(second.count == 2)
        #expect(second[0].reusedExisting == nil && first[0].renderFingerprint != second[0].renderFingerprint)
        #expect(try modificationDate(second[0].outputPath) > dates[0])
        #expect(second[1].reusedExisting == true && first[1].renderFingerprint == second[1].renderFingerprint)
        #expect(try modificationDate(second[1].outputPath) == dates[1])
    }

    @Test("Damaged chapter audio is repaired even with a matching timeline", arguments: ExportFormat.allCases)
    func repairCorruptExport(format: ExportFormat) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, project, _) = try await exportFixture(in: root)
        let first = try await engine.exportBook(projectID: project, format: format, chapterSpec: "1")
        let url = URL(fileURLWithPath: first.outputPath)
        // Overwrite in place at the same byte length so the media probe has to reject it.
        let handle = try FileHandle(forWritingTo: url)
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data(repeating: 0xFF, count: Int(size)))
        try handle.close()
        let repaired = try await engine.exportBook(projectID: project, format: format, chapterSpec: "1")
        #expect(repaired.reusedExisting == nil && repaired.renderFingerprint == first.renderFingerprint)
        let duration = try #require(await BookExporter.inspectExistingDurationSeconds(at: url))
        #expect(abs(duration - first.durationSeconds) < 0.5)
        #expect(try !PCMCodec.readMonoSamples(from: url).samples.isEmpty)
    }

    @Test("A shared timeline cannot authorize stale audio in another format")
    func formatChangeReencodes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, project, chapters) = try await exportFixture(in: root)
        func export(_ format: ExportFormat) async throws -> BookExportReport {
            try await engine.exportBook(projectID: project, format: format,
                destinationURL: root.appendingPathComponent("chapter").appendingPathExtension(format.rawValue), chapterSpec: "1")
        }
        let m4a = try await export(.m4a)
        let wav = try await export(.wav)
        #expect(m4a.timelinePath == wav.timelinePath && wav.reusedExisting == nil)
        #expect(try await export(.m4a).reusedExisting == true)
        #expect(try await export(.wav).reusedExisting == true)
        try await seedCompletedChapter(engine: engine, projectID: project, chapter: chapters[0], text: chapters[0].title,
                                       status: .verified, frequency: 440)
        let updatedWAV = try await export(.wav)
        let updatedM4A = try await export(.m4a)
        #expect(updatedM4A.reusedExisting == nil && updatedWAV.reusedExisting == nil)
        #expect(updatedM4A.renderFingerprint == updatedWAV.renderFingerprint && updatedM4A.renderFingerprint != m4a.renderFingerprint)
    }

    @Test("Restoring default gaps and book metadata replaces non-default M4B exports")
    func reuseRequiresDefaultRenderOptions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, project, _) = try await exportFixture(in: root)
        let url = root.appendingPathComponent("all.m4b")
        func export(gap: Int = 1200, author: String? = nil, title: String? = nil) async throws -> BookExportReport {
            try await engine.exportBook(projectID: project, format: .m4b, destinationURL: url, title: title, author: author, chapterGapMs: gap)
        }
        let standard = try await export()
        #expect(try await export().reusedExisting == true)
        let custom = try await export(gap: 300)
        #expect(custom.reusedExisting == nil && custom.durationSeconds < standard.durationSeconds)
        let restored = try await export()
        #expect(restored.reusedExisting == nil && restored.durationSeconds == standard.durationSeconds)
        #expect(try await export(author: "作者").reusedExisting == nil)
        #expect(try await export().reusedExisting == nil)
        #expect(try await export(title: "新书名").reusedExisting == nil)
        #expect(try await export(title: "新书名").reusedExisting == true)
    }

    @Test("Existing unambiguous legacy timelines still allow reuse", arguments: ExportFormat.allCases)
    func reuseLegacyExport(format: ExportFormat) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, project, _) = try await exportFixture(in: root)
        let first = try await engine.exportBook(projectID: project, format: format, chapterSpec: "1")
        let sidecar = URL(fileURLWithPath: first.timelinePath)
        var legacy = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
        legacy.removeValue(forKey: "exported_files")
        try JSONSerialization.data(withJSONObject: legacy).write(to: sidecar)
        let second = try await engine.exportBook(projectID: project, format: format, chapterSpec: "1")
        #expect(second.reusedExisting == true)
    }

    @Test("Repeated single-command build reuses existing project, exports volume folders, and skips all model loads")
    func idempotentResumeAndVolumePerChapterExport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sonook-opt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let engine = try SonookEngine(workspaceRoot: root)
        try await registerDummyModels(in: engine, root: root)

        let sourceURL = root.appendingPathComponent("青灯补卷.md")
        let md = """
        # 《青灯补卷》全本

        ## 第一卷：临溪夜雨

        ### 第一章 南巷旧铺
        深秋的雨一直下。

        ### 第二章 朱砂死印
        油灯的火苗晃了一下。

        ## 第二卷：沧水走蛟

        ### 第三章 沧水渡口
        渡口起雾了。
        """
        try Data(md.utf8).write(to: sourceURL)

        // Pre-create project with imported chapters & cached verified segments (simulating a finished prior run).
        let proj = try await engine.createProject(name: "青灯补卷")
        let imported = try await engine.importBook(projectID: proj.projectID, fileURL: sourceURL)
        #expect(imported.chapters.count == 3)
        for (ch, text) in zip(imported.chapters, ["深秋的雨一直下。", "油灯的火苗晃了一下。", "渡口起雾了。"]) {
            try await seedCompletedChapter(engine: engine, projectID: proj.projectID, chapter: ch, text: text, status: .verified)
        }

        // Now run single-command buildAudiobook twice -> MUST reuse proj.projectID and produce volume subdirectories!
        let sidecarDir = root.appendingPathComponent("青灯补卷_sonook", isDirectory: true)
        let opts = AudiobookBuildOptions(
            format: .wav,
            exportMode: .perChapter,
            resumeExistingProject: true,
            strictReview: false,
            sidecarOutputDirectory: sidecarDir
        )
        let report1 = try await engine.buildAudiobook(sourceFileURL: sourceURL, projectName: "青灯补卷", options: opts)
        #expect(report1.projectID == proj.projectID)
        #expect(report1.resumedExistingProject == true)
        #expect(report1.status == .completed)
        #expect(report1.exports?.count == 3)

        let expectedPaths = [
            sidecarDir.appendingPathComponent("01_第一卷_临溪夜雨/001_第一章_南巷旧铺.wav").path,
            sidecarDir.appendingPathComponent("01_第一卷_临溪夜雨/002_第二章_朱砂死印.wav").path,
            sidecarDir.appendingPathComponent("02_第二卷_沧水走蛟/003_第三章_沧水渡口.wav").path
        ]
        #expect(report1.exports?.map(\.outputPath) == expectedPaths)
        for path in expectedPaths {
            #expect(FileManager.default.fileExists(atPath: path))
        }

        // Second run still reuses the exact same project without creating duplicates.
        let report2 = try await engine.buildAudiobook(sourceFileURL: sourceURL, projectName: "青灯补卷", options: opts)
        #expect(report2.projectID == proj.projectID)
        #expect(try await engine.listProjects().count == 1)

        // Merge-volume mode exports 2 volume files.
        let volDir = root.appendingPathComponent("青灯补卷_merged_vol", isDirectory: true)
        let volReport = try await engine.buildAudiobook(
            sourceFileURL: sourceURL,
            projectName: "青灯补卷",
            options: AudiobookBuildOptions(
                format: .wav,
                exportMode: .mergeVolume,
                resumeExistingProject: true,
                strictReview: false,
                outputURL: volDir
            )
        )
        #expect(volReport.projectID == proj.projectID)
        #expect(volReport.exports?.map(\.outputPath) == [
            volDir.appendingPathComponent("01_第一卷_临溪夜雨.wav").path,
            volDir.appendingPathComponent("02_第二卷_沧水走蛟.wav").path
        ])
    }

    @Test("Soft review allows minor ASR discrepancies in default mode while hard failures always block")
    func softVsStrictReviewGating() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sonook-gate-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let engine = try SonookEngine(workspaceRoot: root)
        try await registerDummyModels(in: engine, root: root)

        let sourceURL = root.appendingPathComponent("平铺小说.txt")
        try Data("第一章 南巷旧铺\n油灯的火苗轻轻晃了一下。\n\n第二章 朱砂死印\n天下修行分五大境。\n".utf8).write(to: sourceURL)

        let proj = try await engine.createProject(name: "平铺小说")
        let imported = try await engine.importBook(projectID: proj.projectID, fileURL: sourceURL)
        #expect(imported.chapters.count == 2)
        #expect(imported.chapters.allSatisfy { $0.volumeNumber == nil })

        // Chapter 1: minor ASR difference (8% CER, intact WAV) -> soft review!
        let minorAudit = SegmentQualityAudit(
            segmentID: "ch_001_seg_0001", wavAssetID: "", rawTranscript: "油灯的火苗轻轻黄了一下",
            rawCER: 0.08, adjustedCER: 0.08, exemptions: [], nonExemptSubstitutions: 1,
            deletions: 0, insertions: 0, rmsDBFS: -18.0, verdictLabel: "needs_review", failureReasons: ["highCER"]
        )
        try await seedCompletedChapter(engine: engine, projectID: proj.projectID, chapter: imported.chapters[0],
                                       text: "油灯的火苗轻轻晃了一下。", status: .needsReview, audit: minorAudit)

        // Chapter 2: hard defect (silent + 80% CER) -> hard blocking!
        let hardAudit = SegmentQualityAudit(
            segmentID: "ch_002_seg_0001", wavAssetID: "", rawTranscript: "",
            rawCER: 1.0, adjustedCER: 1.0, exemptions: [], nonExemptSubstitutions: 0,
            deletions: 8, insertions: 0, rmsDBFS: -90.0, verdictLabel: "retryable_failure", failureReasons: ["silent"]
        )
        try await seedCompletedChapter(engine: engine, projectID: proj.projectID, chapter: imported.chapters[1],
                                       text: "天下修行分五大境。", status: .needsReview, audit: hardAudit)

        let outDir = root.appendingPathComponent("平铺小说_sonook", isDirectory: true)

        // Ch 1 in default non-strict mode: succeeds & exports flat chapter file, recording softReviewSegmentIDs!
        let softReport = try await engine.buildAudiobook(
            sourceFileURL: sourceURL,
            projectName: "平铺小说",
            options: AudiobookBuildOptions(
                chapterSpec: "1", format: .wav, exportMode: .perChapter,
                resumeExistingProject: true, strictReview: false, sidecarOutputDirectory: outDir
            )
        )
        #expect(softReport.status == .completed)
        #expect(softReport.softReviewSegmentIDs == ["ch_001_seg_0001"])
        #expect(softReport.export?.outputPath == outDir.appendingPathComponent("001_第一章_南巷旧铺.wav").path)
        #expect(FileManager.default.fileExists(atPath: outDir.appendingPathComponent("verify-report.json").path))

        // Ch 1 in strict mode: blocked!
        let strictReport = try await engine.buildAudiobook(
            sourceFileURL: sourceURL,
            projectName: "平铺小说",
            options: AudiobookBuildOptions(
                chapterSpec: "1", format: .wav, exportMode: .perChapter,
                resumeExistingProject: true, strictReview: true, sidecarOutputDirectory: outDir
            )
        )
        #expect(strictReport.status == .needsReview)
        #expect(strictReport.blockingSegmentIDs == ["ch_001_seg_0001"])
        #expect(strictReport.export == nil && strictReport.exports == nil && strictReport.outputDirectory == nil)

        // Ch 2 (hard silent defect) even in non-strict mode: MUST STILL BLOCK!
        let hardReport = try await engine.buildAudiobook(
            sourceFileURL: sourceURL,
            projectName: "平铺小说",
            options: AudiobookBuildOptions(
                chapterSpec: "2", format: .wav, exportMode: .perChapter,
                resumeExistingProject: true, strictReview: false, sidecarOutputDirectory: outDir
            )
        )
        #expect(hardReport.status == .needsReview)
        #expect(hardReport.blockingSegmentIDs == ["ch_002_seg_0001"])
        #expect(hardReport.export == nil && hardReport.exports == nil && hardReport.outputDirectory == nil)

        // Short 2-char onomatopoeia ("沙沙") with intact audio & ASR homophone mismatch (CER=1.0) is soft review, not hard-blocking.
        let sfxSeg = ScriptSegment(
            segmentID: "ch_001_seg_sfx", chapterID: "ch_001", sourceDocumentRevision: "rev",
            sourceSpan: try SourceSpan(start: 0, endExclusive: 6), sourceText: "沙沙", spokenText: "沙沙",
            speakerID: "char_narrator", voiceProfileRevision: "1", scriptRevision: 1,
            audioArtifactID: "ast_sfx", status: .needsReview
        )
        let sfxAudit = SegmentQualityAudit(
            segmentID: "ch_001_seg_sfx", wavAssetID: "ast_sfx", rawTranscript: "啥啥",
            rawCER: 1.0, adjustedCER: 1.0, exemptions: [], nonExemptSubstitutions: 2,
            deletions: 0, insertions: 0, rmsDBFS: -22.0, verdictLabel: "needs_review", failureReasons: ["highCER"]
        )
        #expect(SonookEngine.isHardBlockingSegment(segment: sfxSeg, assetIntact: true, audit: sfxAudit) == false)
    }

    @Test("resumeProjectBuild resumes a project without a generation job and exports cached audio")
    func resumeProjectBuildWithoutExistingJob() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sonook-resume-proj-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let workspace = root.appendingPathComponent("workspace")
        let storage = root.appendingPathComponent("storage")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: workspace, withDestinationURL: storage)
        let engine = try SonookEngine(workspaceRoot: workspace)
        try await registerDummyModels(in: engine, root: root)

        let sourceURL = root.appendingPathComponent("断点续跑测试.md")
        try Data("## 第一卷 春\n### 第一章 起程\n夜雨落瓦。\n## 第二卷 秋\n### 第二章 渡江\n江面起雾。\n### 第三章 归乡\n秋雨又至。\n".utf8).write(to: sourceURL)

        let proj = try await engine.createProject(name: "断点续跑测试")
        let imported = try await engine.importBook(projectID: proj.projectID, fileURL: sourceURL)
        for (ch, text) in zip(imported.chapters, ["夜雨落瓦。", "江面起雾。", "秋雨又至。"]) {
            try await seedCompletedChapter(engine: engine, projectID: proj.projectID, chapter: ch, text: text, status: .verified)
        }
        // Confirm no generation job exists yet (simulating resume straight from project state).
        #expect(try await engine.listJobs(projectID: proj.projectID).isEmpty)

        let directory = SonookWorkspaceLayout.audiobooksDirectory(workspaceRoot: workspace, project: proj)
        let stems = ["01_第一卷_春/001_第一章_起程", "02_第二卷_秋/002_第二章_渡江", "02_第二卷_秋/003_第三章_归乡"]
        let direct = try await engine.exportBookTargets(projectID: proj.projectID, format: .m4a, chapterSpec: "1-2")
        #expect(direct.map(\.outputPath) == stems.prefix(2).map { directory.appendingPathComponent($0 + ".m4a").path })
        for (chapter, export) in zip(imported.chapters, direct) {
            let reader = try await engine.loadReaderChapter(projectID: proj.projectID, chapterID: chapter.chapterID)
            #expect(reader.audioFilePath == export.outputPath && reader.timelinePath == export.timelinePath)
            #expect(reader.audioDurationSeconds == export.durationSeconds && reader.segments.first?.startSeconds == 0)
        }
        let lastChapter = try #require(imported.chapters.last)
        let firstAudio = try #require(direct.first?.outputPath)
        for preference in [nil, URL(fileURLWithPath: firstAudio)] {
            let unexported = try await engine.loadReaderChapter(projectID: proj.projectID, chapterID: lastChapter.chapterID,
                                                                preferredAudioURL: preference)
            #expect(unexported.audioFilePath == nil && unexported.timelinePath == nil)
        }

        let report = try await engine.resumeProjectBuild(projectID: proj.projectID, format: .wav)
        #expect(report.projectID == proj.projectID)
        #expect(report.status == .completed)
        #expect(report.resumedExistingProject == true)
        #expect(report.chapterCount == 3 && report.outputDirectory == directory.path)
        let exports = try #require(report.exports)
        #expect(exports.map(\.outputPath) == stems.map { directory.appendingPathComponent($0 + ".wav").path })
        #expect(report.export == exports.first)
        for (chapter, export) in zip(imported.chapters, exports) {
            let audio = URL(fileURLWithPath: export.outputPath)
            #expect(try PCMCodec.readMonoSamples(from: audio).samples.count > 0)
            #expect(export.timelinePath == audio.deletingPathExtension().appendingPathExtension("timeline.json").path)
            let timeline = try JSONDecoder().decode(RenderedBookTimeline.self,
                from: Data(contentsOf: URL(fileURLWithPath: export.timelinePath)))
            #expect(timeline.entries.map(\.chapterID) == [chapter.chapterID])
        }
    }

    @Test func hardExportGatePreservesAudioAndTextDefects() throws {
        let reference = "借位三境、借位四境"
        let homophones = "戒位三静，戒位四静。"
        let span = try SourceSpan(start: 0, endExclusive: reference.utf8.count)
        func blocked(_ transcript: String, intact: Bool = true, status: SegmentStatus = .needsReview,
                     deletions: Int = 0, insertions: Int = 0, reasons: [QualityReason] = []) -> Bool {
            let segment = ScriptSegment(
                segmentID: "s", chapterID: "ch", sourceDocumentRevision: "rev", sourceSpan: span,
                sourceText: reference, spokenText: reference, speakerID: "reader",
                voiceProfileRevision: "1", scriptRevision: 1, audioArtifactID: "wav", status: status
            )
            let audit = SegmentQualityAudit(
                segmentID: "s", wavAssetID: "wav", rawTranscript: transcript, rawCER: 0.5, adjustedCER: 0.5,
                exemptions: [], nonExemptSubstitutions: 4, deletions: deletions, insertions: insertions,
                rmsDBFS: -18, verdictLabel: "needs_review", failureReasons: reasons.map(\.rawValue)
            )
            return SonookEngine.isHardBlockingSegment(segment: segment, assetIntact: intact, audit: audit)
        }
        #expect(!blocked(homophones))
        #expect(blocked("细雨落在青石路上"))
        #expect(blocked(""))
        #expect(blocked(" \n "))
        #expect(blocked(homophones, intact: false))
        #expect(blocked(homophones, status: .pending))
        #expect(blocked(homophones, status: .failed))
        #expect(blocked(homophones, deletions: 3))
        #expect(blocked(homophones, insertions: 4))
        for reason: QualityReason in [.truncated, .silent, .clipping, .internalSilence] {
            #expect(blocked(homophones, reasons: [reason]))
        }
    }

    @Test(arguments: [false, true])
    func buildAndResumeExportEveryReadyChapter(strictReview: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try SonookEngine(workspaceRoot: root)
        try await registerDummyModels(in: engine, root: root)
        let source = root.appendingPathComponent("卷宗.txt")
        try Data("第一章 起程\n雨停了。\n第二章 渡江\n细雨落在青石路上。\n第三章 归乡\n玉京旧印。\n".utf8).write(to: source)
        let project = try await engine.createProject(name: "卷宗")
        let id = project.projectID
        let chapters = try await engine.importBook(projectID: id, fileURL: source).chapters
        try #require(chapters.count == 3)
        try await seedCompletedChapter(engine: engine, projectID: id, chapter: chapters[0], text: "雨停了。", status: .verified)
        for (chapter, reference, transcript) in [(chapters[1], "细雨落在青石路上。", "黄河奔流千里入海。"),
                                                  (chapters[2], "玉京旧印。", "遇金就硬。")] {
            let audit = SegmentQualityAudit(segmentID: "", wavAssetID: "", rawTranscript: transcript,
                rawCER: 1, adjustedCER: 1, exemptions: [], nonExemptSubstitutions: ChineseCERCalculator.normalize(reference).count,
                deletions: 0, insertions: 0, rmsDBFS: -18, verdictLabel: "needs_review", failureReasons: ["highCER"])
            try await seedCompletedChapter(engine: engine, projectID: id, chapter: chapter, text: reference,
                                           status: .needsReview, audit: audit)
        }

        let sidecar = root.appendingPathComponent("custom", isDirectory: true)
        let directory = try await engine.projectAudiobooksDirectory(projectID: id)
        #expect(directory == SonookWorkspaceLayout.audiobooksDirectory(workspaceRoot: root, project: project))
        let built = try await engine.buildAudiobook(sourceFileURL: source, projectName: project.name,
            options: .init(format: .wav, strictReview: strictReview, publishPack: true, sidecarOutputDirectory: sidecar))
        let resumed = try await engine.resumeProjectBuild(projectID: id, format: .wav, strictReview: strictReview)
        for (report, output) in [(built, sidecar), (resumed, directory)] {
            let stems = strictReview ? ["001_第一章_起程"] : ["001_第一章_起程", "003_第三章_归乡"]
            let blocked = strictReview ? [chapters[1], chapters[2]] : [chapters[1]]
            #expect(report.status == .needsReview && report.publication == nil)
            #expect(report.blockingSegmentIDs == blocked.map { $0.chapterID + "_seg_0001" })
            #expect(report.outputDirectory == output.path)
            let exports = try #require(report.exports)
            #expect(report.export == exports.first)
            #expect(exports.map(\.outputPath) == stems.map { output.appendingPathComponent($0 + ".wav").path })
            let files = try FileManager.default.contentsOfDirectory(atPath: output.path)
            #expect(files.filter { $0.hasSuffix(".wav") }.sorted() == stems.map { $0 + ".wav" })
            #expect(files.filter { $0.hasSuffix(".timeline.json") }.sorted() == stems.map { $0 + ".timeline.json" })
            for item in exports {
                #expect(try !PCMCodec.readMonoSamples(from: URL(fileURLWithPath: item.outputPath)).samples.isEmpty)
            }
        }
        #expect(try await engine.listPublishedReleases(projectID: id).isEmpty)
        let manual = try await engine.exportBookTargets(projectID: id, format: .wav, chapterSpec: "3", allowSoftReview: true)
        #expect(manual.count == 1)
        for mode: BuildExportMode in [.mergeVolume, .singleFile] {
            let merged = try await engine.resumeProjectBuild(projectID: id, format: .wav, exportMode: mode, strictReview: strictReview)
            #expect(merged.status == .needsReview && merged.exports == nil && merged.outputDirectory == nil)
        }
    }
}
