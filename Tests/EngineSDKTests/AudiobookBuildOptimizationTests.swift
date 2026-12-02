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
        let samples = (0..<12_000).map { Float(sin(2.0 * .pi * 220.0 * Double($0) / 48_000.0) * 0.2) }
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

        let engine = try SonookEngine(workspaceRoot: root)
        try await registerDummyModels(in: engine, root: root)

        let sourceURL = root.appendingPathComponent("断点续跑测试.txt")
        try Data("第一章 起程\n夜雨落瓦。\n\n第二章 渡江\n江面起雾。\n".utf8).write(to: sourceURL)

        let proj = try await engine.createProject(name: "断点续跑测试")
        let imported = try await engine.importBook(projectID: proj.projectID, fileURL: sourceURL)
        for (ch, text) in zip(imported.chapters, ["夜雨落瓦。", "江面起雾。"]) {
            try await seedCompletedChapter(engine: engine, projectID: proj.projectID, chapter: ch, text: text, status: .verified)
        }
        // Confirm no generation job exists yet (simulating resume straight from project state).
        #expect(try await engine.listJobs(projectID: proj.projectID).isEmpty)

        let report = try await engine.resumeProjectBuild(projectID: proj.projectID, format: .wav)
        #expect(report.projectID == proj.projectID)
        #expect(report.status == .completed)
        #expect(report.resumedExistingProject == true)
        #expect(report.chapterCount == 2)
        let exportPath = try #require(report.export?.outputPath)
        #expect(FileManager.default.fileExists(atPath: exportPath))
    }
}
