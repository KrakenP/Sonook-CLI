import AudioCore
import ContentKit
import CryptoKit
import Foundation
import SpeechKit

public enum BuildExportMode: String, Codable, Equatable, Sendable {
    case perChapter = "per_chapter"
    case mergeVolume = "merge_volume"
    case singleFile = "single_file"
}

private extension ProjectVerificationReport {
    func autoExportChapterSpecs(mode: BuildExportMode, allowSoftReview: Bool) -> [String] {
        guard mode == .perChapter || (allowSoftReview ? softExportReady : exportReady) else { return [] }
        return chapters.filter { allowSoftReview ? $0.softExportReady : $0.exportReady }
            .map { String($0.chapterNumber) }
    }
}

public struct AudiobookBuildOptions: Sendable {
    public var chapterSpec: String?
    public var format: ExportFormat
    public var exportMode: BuildExportMode
    public var resumeExistingProject: Bool
    public var strictReview: Bool
    public var soundscapeEnabled: Bool
    public var soundLibraryDirectory: URL?
    public var sfxHelperExecutable: URL?
    public var sfxLicenseTag: String?
    public var publishPack: Bool
    public var outputURL: URL?
    public var seed: UInt64
    public var maxRepairRounds: Int
    public var sidecarOutputDirectory: URL?
    public var narratorReferenceAudioURL: URL?
    public var narratorReferenceText: String?

    public init(
        chapterSpec: String? = nil,
        format: ExportFormat = .m4a,
        exportMode: BuildExportMode = .perChapter,
        resumeExistingProject: Bool = true,
        strictReview: Bool = false,
        soundscapeEnabled: Bool = false,
        soundLibraryDirectory: URL? = nil,
        sfxHelperExecutable: URL? = nil,
        sfxLicenseTag: String? = nil,
        publishPack: Bool = false,
        outputURL: URL? = nil,
        seed: UInt64 = 42,
        maxRepairRounds: Int = 2,
        sidecarOutputDirectory: URL? = nil,
        narratorReferenceAudioURL: URL? = nil,
        narratorReferenceText: String? = nil
    ) {
        self.chapterSpec = chapterSpec
        self.format = format
        self.exportMode = exportMode
        self.resumeExistingProject = resumeExistingProject
        self.strictReview = strictReview
        self.soundscapeEnabled = soundscapeEnabled
        self.soundLibraryDirectory = soundLibraryDirectory
        self.sfxHelperExecutable = sfxHelperExecutable
        self.sfxLicenseTag = sfxLicenseTag
        self.publishPack = publishPack
        self.outputURL = outputURL
        self.seed = seed
        self.maxRepairRounds = maxRepairRounds
        self.sidecarOutputDirectory = sidecarOutputDirectory
        self.narratorReferenceAudioURL = narratorReferenceAudioURL
        self.narratorReferenceText = narratorReferenceText
    }
}

public struct AudiobookBuildReport: Encodable, Sendable {
    public let schemaVersion = 1
    public let projectID: String
    public let jobID: String
    public let status: JobStatus
    public let blockingSegmentIDs: [String]
    public let softReviewSegmentIDs: [String]?
    public let guidance: [String]
    public let export: BookExportReport?
    public let exports: [BookExportReport]?
    public let publication: PublishAudioPackReport?
    public let outputDirectory: String?
    public let charactersPath: String?
    public let verifyReportPath: String?
    public let chapterCount: Int?
    public let characterCount: Int?
    public let resumedExistingProject: Bool?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version", projectID = "project_id", jobID = "job_id"
        case blockingSegmentIDs = "blocking_segment_ids"
        case softReviewSegmentIDs = "soft_review_segment_ids"
        case status, guidance, export, exports, publication
        case outputDirectory = "output_directory", charactersPath = "characters_path", verifyReportPath = "verify_report_path"
        case chapterCount = "chapter_count", characterCount = "character_count"
        case resumedExistingProject = "resumed_existing_project"
    }
}

extension SonookEngine {
    func buildModel(_ kind: ModelKind, preferring hint: String? = nil, id: String? = nil) async throws -> String {
        let entry = try await resolveModelEntry(explicitID: id, kind: kind, preferProviderContaining: hint)
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: entry.localPath, isDirectory: &directory), directory.boolValue else {
            throw EngineSDKError.modelNotConfigured("Missing local model \(entry.modelID). Run `sonook model register` first.")
        }
        return entry.modelID
    }

    /// Older workspaces recorded model choices on script assets and generation jobs.
    private func productionModels(for project: ProjectRecord?) async throws -> (String, String, String, String) {
        var options = project?.options ?? ProductionOptions()
        if let project {
            if options.preferredLLMModelID == nil {
                options.preferredLLMModelID = try await store.listAssets(projectID: project.projectID, kind: .scriptSnapshot)
                    .last(where: { $0.provenance.modelID != nil })?.provenance.modelID
            }
            if options.preferredMainTTSModelID == nil || options.preferredAuditionTTSModelID == nil || options.preferredASRModelID == nil,
               let job = try await store.listJobs(projectID: project.projectID).last(where: { $0.workflowKind == "audiobook-mlx" }) {
                let config = try JSONDecoder().decode(AudiobookMLXJobConfig.self, from: Data(job.configJSON.utf8))
                options.preferredMainTTSModelID = options.preferredMainTTSModelID ?? config.mainTTSModelID
                options.preferredAuditionTTSModelID = options.preferredAuditionTTSModelID ?? config.auditionTTSModelID
                options.preferredASRModelID = options.preferredASRModelID ?? config.asrModelID
            }
        }
        let llm = try await buildModel(.llm, id: options.preferredLLMModelID)
        let audition = try await buildModel(.tts, preferring: "voice-design", id: options.preferredAuditionTTSModelID)
        let tts = try await buildModel(.tts, preferring: "voxcpm2", id: options.preferredMainTTSModelID)
        let asr = try await buildModel(.asr, id: options.preferredASRModelID)
        return (llm, audition, tts, asr)
    }

    private func validateBuildOutputs(source: URLResourceValues, files: [URL], directories: [URL]) throws {
        guard !files.isEmpty || !directories.isEmpty else { return }
        // A new output can already alias another planned path through a symlinked parent
        // or case-insensitive volume, even before either file has a resource identifier.
        func pathKey(_ url: URL) throws -> String {
            guard url.isFileURL else { throw EngineSDKError.invalidInput("Expected a local output path") }
            var ancestor = url.standardizedFileURL
            var missing: [String] = []
            while !FileManager.default.fileExists(atPath: ancestor.path), ancestor.path != "/" {
                missing.append(ancestor.lastPathComponent)
                ancestor.deleteLastPathComponent()
            }
            let resolved = missing.reversed().reduce(ancestor.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }
            let sensitive = try ancestor.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames
            return sensitive == false ? resolved.path.lowercased() : resolved.path
        }
        let assets = try pathKey(workspaceRoot.appendingPathComponent(SonookWorkspaceLayout.assetsFolderName))
        func outputKey(_ url: URL) throws -> String {
            let key = try pathKey(url)
            guard key != assets, !key.hasPrefix(assets + "/") else {
                throw EngineSDKError.invalidInput("Export destination is inside immutable workspace assets")
            }
            return key
        }
        var paths = Set<String>()
        for directory in directories {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), !isDirectory.boolValue {
                throw EngineSDKError.invalidInput("Expected an output directory at \(directory.path)")
            }
            paths.insert(try outputKey(directory))
        }
        var existingOutputs: [URLResourceValues] = []
        for url in files {
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL
            guard paths.insert(try outputKey(url)).inserted else {
                throw EngineSDKError.invalidInput("Build outputs overlap at \(url.path)")
            }
            guard FileManager.default.fileExists(atPath: resolved.path) else { continue }
            let existing = try resolved.resourceValues(forKeys: [.isRegularFileKey, .fileResourceIdentifierKey])
            guard existing.isRegularFile == true else { throw EngineSDKError.invalidInput("Expected an output file at \(url.path)") }
            if let id = existing.fileResourceIdentifier {
                guard !id.isEqual(source.fileResourceIdentifier) else {
                    throw EngineSDKError.invalidInput("The output would overwrite the source file")
                }
                guard !existingOutputs.contains(where: { id.isEqual($0.fileResourceIdentifier) }) else {
                    throw EngineSDKError.invalidInput("Build outputs overlap at \(url.path)")
                }
                existingOutputs.append(existing)
            }
        }
    }

    /// Builds a new verbatim audiobook project. Blocked builds retain their job and assets for review.
    public func buildAudiobook(
        sourceFileURL: URL, projectName: String, chapterSpec: String? = nil, format: ExportFormat = .m4a,
        soundscapeEnabled: Bool = false, soundLibraryDirectory: URL? = nil,
        sfxHelperExecutable: URL? = nil, sfxLicenseTag: String? = nil, publishPack: Bool = false,
        outputURL: URL? = nil, seed: UInt64 = 42, maxRepairRounds: Int = 2,
        sidecarOutputDirectory: URL? = nil, progress: @escaping @Sendable (String) -> Void = { _ in },
        onEvent: (@Sendable (BuildProgressEvent) -> Void)? = nil
    ) async throws -> AudiobookBuildReport {
        try await buildAudiobook(sourceFileURL: sourceFileURL, projectName: projectName, chapterSpec: chapterSpec,
            format: format, soundscapeEnabled: soundscapeEnabled, soundLibraryDirectory: soundLibraryDirectory,
            sfxHelperExecutable: sfxHelperExecutable, sfxLicenseTag: sfxLicenseTag, publishPack: publishPack,
            outputURL: outputURL, seed: seed, maxRepairRounds: maxRepairRounds, sidecarOutputDirectory: sidecarOutputDirectory,
            progress: progress, onEvent: onEvent, onJobCreated: nil)
    }

    /// Calls `onJobCreated` once the generation job is durable and before running its first node.
    // Preserve unqualified method references and trailing closures bound to the original overload.
    @_disfavoredOverload
    public func buildAudiobook(
        sourceFileURL: URL, projectName: String, chapterSpec: String? = nil, format: ExportFormat = .m4a,
        soundscapeEnabled: Bool = false, soundLibraryDirectory: URL? = nil,
        sfxHelperExecutable: URL? = nil, sfxLicenseTag: String? = nil, publishPack: Bool = false,
        outputURL: URL? = nil, seed: UInt64 = 42, maxRepairRounds: Int = 2,
        sidecarOutputDirectory: URL? = nil, progress: @escaping @Sendable (String) -> Void = { _ in },
        onEvent: (@Sendable (BuildProgressEvent) -> Void)? = nil,
        onJobCreated: (@Sendable (_ projectID: String, _ jobID: String) -> Void)? = nil
    ) async throws -> AudiobookBuildReport {
        let options = AudiobookBuildOptions(
            chapterSpec: chapterSpec,
            format: format,
            exportMode: outputURL == nil ? .perChapter : .singleFile,
            resumeExistingProject: false,
            strictReview: true,
            soundscapeEnabled: soundscapeEnabled,
            soundLibraryDirectory: soundLibraryDirectory,
            sfxHelperExecutable: sfxHelperExecutable,
            sfxLicenseTag: sfxLicenseTag,
            publishPack: publishPack,
            outputURL: outputURL,
            seed: seed,
            maxRepairRounds: maxRepairRounds,
            sidecarOutputDirectory: sidecarOutputDirectory
        )
        return try await buildAudiobook(
            sourceFileURL: sourceFileURL,
            projectName: projectName,
            options: options,
            progress: progress,
            onEvent: onEvent,
            onJobCreated: onJobCreated
        )
    }

    /// Unified audiobook build entry supporting per-chapter/per-volume/single-file layout,
    /// idempotent project resume, soft-vs-strict review gating, and optional external narrator reference audio.
    @_disfavoredOverload
    public func buildAudiobook(
        sourceFileURL: URL,
        projectName: String,
        options: AudiobookBuildOptions,
        progress: @escaping @Sendable (String) -> Void = { _ in },
        onEvent: (@Sendable (BuildProgressEvent) -> Void)? = nil,
        onJobCreated: (@Sendable (_ projectID: String, _ jobID: String) -> Void)? = nil
    ) async throws -> AudiobookBuildReport {
        try Task.checkCancellation()
        guard !projectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw EngineSDKError.invalidInput("An audiobook title is required")
        }
        guard options.maxRepairRounds >= 0 else {
            throw EngineSDKError.invalidInput("Maximum repair rounds must be nonnegative")
        }
        if (options.narratorReferenceAudioURL == nil) != (options.narratorReferenceText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            throw EngineSDKError.invalidInput("--narrator-ref-audio and --narrator-ref-text must be provided together")
        }
        try Self.validateSoundscapeOptions(enabled: options.soundscapeEnabled, library: options.soundLibraryDirectory,
                                           helper: options.sfxHelperExecutable, license: options.sfxLicenseTag)
        let fileKeys: Set<URLResourceKey> = [.isRegularFileKey, .fileResourceIdentifierKey]
        guard sourceFileURL.isFileURL else { throw EngineSDKError.invalidInput("Expected a local source file") }
        let source = try sourceFileURL.resolvingSymlinksInPath().resourceValues(forKeys: fileKeys)
        guard source.isRegularFile == true else { throw EngineSDKError.invalidInput("Expected a source file") }

        let effectiveSidecarDir: URL?
        if options.exportMode == .singleFile {
            effectiveSidecarDir = options.sidecarOutputDirectory
        } else {
            effectiveSidecarDir = options.outputURL ?? options.sidecarOutputDirectory
        }
        let cards = effectiveSidecarDir?.appendingPathComponent(SonookWorkspaceLayout.charactersMarkdownFileName)
        let verify = effectiveSidecarDir?.appendingPathComponent("verify-report.json")
        let releases = options.publishPack ? effectiveSidecarDir?.appendingPathComponent("releases", isDirectory: true) : nil
        let baseDirectories = [effectiveSidecarDir, releases].compactMap { $0 }
        let singleFileOutputURL = (options.exportMode == .singleFile) ? options.outputURL : nil

        func sidecarFiles(_ audioFiles: [URL]) -> [URL] {
            var all: [URL] = []
            for audio in audioFiles {
                all.append(audio)
                all.append(audio.deletingPathExtension().appendingPathExtension("timeline.json"))
            }
            if let cards { all.append(cards) }
            if let verify { all.append(verify) }
            return all
        }
        try validateBuildOutputs(source: source, files: sidecarFiles(singleFileOutputURL.map { [$0] } ?? []), directories: baseDirectories)



        @Sendable func emit(_ event: BuildProgressEvent) {
            progress(event.message)
            onEvent?(event)
        }

        emit(.init(stage: .importing, message: "正在读取原文"))
        let rawData = try Data(contentsOf: sourceFileURL)
        let rawSHA256 = SHA256.hash(data: rawData).map { String(format: "%02x", $0) }.joined()
        try Task.checkCancellation()

        // Idempotent resume: match the most recent existing audiobook project for the same source file & name.
        let matchedExisting: (project: ProjectRecord, sourceDoc: SourceDocumentRecord, chapters: [ChapterRecord])? =
            options.resumeExistingProject
            ? try await findReusableProject(projectName: projectName, rawSHA256: rawSHA256)
            : nil

        let (llm, audition, tts, asr) = try await productionModels(for: matchedExisting?.project)

        let project: ProjectRecord
        let id: String
        let allChapters: [ChapterRecord]
        let resumedExisting = (matchedExisting != nil)

        if let existing = matchedExisting {
            project = existing.project
            id = project.projectID
            if existing.sourceDoc.parserVersion == ContentImporter.parserVersion {
                allChapters = existing.chapters
                emit(.init(stage: .importing, message: "已续跑已有工程 \(id)（\(allChapters.count) 章，跳过重复导入）"))
            } else {
                let input = try BookImportInput(fileURL: sourceFileURL, projectID: id)
                try Task.checkCancellation()
                let imported = try await persistBook(input, projectID: id)
                allChapters = imported.chapters
                emit(.init(stage: .importing, message: "已续跑工程 \(id) 并更新卷章结构（\(allChapters.count) 章）"))
            }
        } else {
            project = Self.newProject(name: projectName, options: ProductionOptions(preferredLLMModelID: llm,
                preferredAuditionTTSModelID: audition, preferredMainTTSModelID: tts, preferredASRModelID: asr))
            id = project.projectID
            let input = try BookImportInput(fileURL: sourceFileURL, projectID: id)
            let selectedPreview = try ChapterSelection.select(from: input.book.chapters, spec: options.chapterSpec)
            let planned = planExportTargets(
                exportMode: options.exportMode,
                allChapters: input.book.chapters,
                selected: selectedPreview,
                projectName: projectName,
                outputDir: effectiveSidecarDir ?? SonookWorkspaceLayout.audiobooksDirectory(workspaceRoot: workspaceRoot, project: project),
                explicitSingleFileURL: singleFileOutputURL,
                audioMode: options.soundscapeEnabled ? .soundscape : .dry,
                format: options.format
            )
            try validateBuildOutputs(
                source: source,
                files: sidecarFiles(planned.map(\.destinationURL)),
                directories: baseDirectories + planned.map { $0.destinationURL.deletingLastPathComponent() }
            )
            try Task.checkCancellation()
            if let effectiveSidecarDir {
                try FileManager.default.createDirectory(at: effectiveSidecarDir, withIntermediateDirectories: true)
            }
            try await store.saveProject(project)
            try Task.checkCancellation()
            let imported = try await persistBook(input, projectID: id)
            allChapters = imported.chapters
            let volCount = Set(allChapters.compactMap(\.volumeNumber)).count
            let volNote = volCount > 0 ? "（\(volCount) 卷）" : ""
            emit(.init(stage: .importing, message: "已导入 \(allChapters.count) 章\(volNote)，\(imported.sourceDocument.totalUTF8Bytes) UTF-8 字节"))
        }

        let selected = try ChapterSelection.select(from: allChapters, spec: options.chapterSpec)
        let exportRootDir = effectiveSidecarDir ?? SonookWorkspaceLayout.audiobooksDirectory(workspaceRoot: workspaceRoot, project: project)
        let plannedTargets = planExportTargets(
            exportMode: options.exportMode,
            allChapters: allChapters,
            selected: selected,
            projectName: projectName,
            outputDir: exportRootDir,
            explicitSingleFileURL: singleFileOutputURL,
            audioMode: options.soundscapeEnabled ? .soundscape : .dry,
            format: options.format
        )
        try validateBuildOutputs(
            source: source,
            files: sidecarFiles(plannedTargets.map(\.destinationURL)),
            directories: baseDirectories + plannedTargets.map { $0.destinationURL.deletingLastPathComponent() }
        )
        if let effectiveSidecarDir {
            try FileManager.default.createDirectory(at: effectiveSidecarDir, withIntermediateDirectories: true)
        }

        emit(.init(stage: .analyzing, message: resumedExisting ? "正在核对章节分析缓存" : "正在加载本地分析模型"))
        let analysis = try await analyzeChapters(
            projectID: id,
            chapterSpec: options.chapterSpec,
            llmModelID: llm,
            seed: options.seed,
            skipExistingScripts: resumedExisting,
            progress: progress,
            onEvent: emit
        )

        if let refWavURL = options.narratorReferenceAudioURL, let refText = options.narratorReferenceText {
            try await applyExternalNarratorAnchor(projectID: id, wavURL: refWavURL, referenceText: refText)
            emit(.init(stage: .auditioning, message: "已绑定外部旁白参考音（\(refWavURL.lastPathComponent)）"))
        }

        if let cards { _ = try await exportCharactersMarkdown(projectID: id, to: cards) }
        try Task.checkCancellation()

        // If every selected segment already has an intact cached WAV matching the current synthesis fingerprint
        // and has already passed or completed ASR audit, skip launching a redundant generation DAG!
        let mainTTSEntry = try await resolveModelEntry(explicitID: tts, kind: .tts, preferProviderContaining: "voxcpm2")
        let canReuseGeneration: Bool
        if resumedExisting {
            canReuseGeneration = try await allSelectedSegmentsReusable(
                projectID: id,
                selectedChapters: selected,
                mainTTSEntry: mainTTSEntry
            )
        } else {
            canReuseGeneration = false
        }

        let jobID: String
        let jobStatus: JobStatus
        if canReuseGeneration {
            let latestJob = try await store.listJobs(projectID: id).last
            jobID = latestJob?.jobID ?? "cached"
            jobStatus = .completed
            emit(.init(stage: .synthesizing, message: "已复用全部 \(selected.count) 章音频合成缓存（跳过 TTS/ASR）"))
        } else {
            let job = try await submitAudiobookGenerateJob(
                projectID: id,
                chapterSpec: options.chapterSpec,
                auditionTTSModelID: audition,
                mainTTSModelID: tts,
                asrModelID: asr,
                seed: options.seed,
                maxRepairRounds: options.maxRepairRounds
            )
            jobID = job.job.jobID
            jobStatus = try await runBuildJob(job.job, onJobCreated: onJobCreated, progress: progress, onEvent: emit)
        }

        emit(.init(stage: .synthesizing, message: "正在核验片段与音频文件"))
        let verification = try await verifyProject(projectID: id, chapterSpec: options.chapterSpec)
        if let verify { _ = try await saveVerificationReport(verification, to: verify) }

        let finished = jobStatus == .completed || jobStatus == .needsReview
        let allowSoftReview = !options.strictReview
        let gatePassed = allowSoftReview ? verification.softExportReady : verification.exportReady
        let effectiveBlocking = allowSoftReview ? verification.hardBlockingSegmentIDs : verification.blockingSegmentIDs

        let readySpecs = Set(verification.autoExportChapterSpecs(mode: options.exportMode, allowSoftReview: allowSoftReview))
        let targets = options.exportMode == .perChapter ? plannedTargets.filter { readySpecs.contains($0.chapterSpec) } : plannedTargets
        let exportedReports = finished && !readySpecs.isEmpty ? try await exportBookTargets(
            targets, projectID: id, format: options.format,
            soundscapeEnabled: options.soundscapeEnabled, soundLibraryDirectory: options.soundLibraryDirectory,
            sfxHelperExecutable: options.sfxHelperExecutable, sfxLicenseTag: options.sfxLicenseTag,
            allowSoftReview: allowSoftReview, progress: progress, onEvent: emit
        ) : []

        let packURL = releases?.appendingPathComponent("\(SonookWorkspaceLayout.sanitizeFileNameComponent(projectName))__\(id).audiopack", isDirectory: true)
        try Task.checkCancellation()
        let publication = finished && gatePassed && options.publishPack ? try await publishAudioPack(
            projectID: id, chapterSpec: options.chapterSpec, outputURL: packURL,
            soundscapeEnabled: options.soundscapeEnabled,
            soundLibraryDirectory: options.soundLibraryDirectory, sfxHelperExecutable: options.sfxHelperExecutable,
            sfxLicenseTag: options.sfxLicenseTag, progress: progress
        ) : nil

        let outputDirectory = options.exportMode == .perChapter && finished
            ? (exportedReports.isEmpty ? nil : exportRootDir.path) : effectiveSidecarDir?.path
        return AudiobookBuildReport(
            projectID: id, jobID: jobID, status: finished ? (gatePassed ? .completed : .needsReview) : jobStatus,
            blockingSegmentIDs: effectiveBlocking,
            softReviewSegmentIDs: verification.softReviewSegmentIDs.isEmpty ? nil : verification.softReviewSegmentIDs,
            guidance: buildRecoveryGuidance(projectID: id, jobID: jobID, chapterSpec: options.chapterSpec,
                                            finished: finished, exportReady: gatePassed),
            export: exportedReports.first, exports: exportedReports.isEmpty ? nil : exportedReports,
            publication: publication, outputDirectory: outputDirectory, charactersPath: cards?.path, verifyReportPath: verify?.path,
            chapterCount: analysis.chapters.count, characterCount: analysis.characterCount, resumedExistingProject: resumedExisting
        )
    }

    /// Exports the selected chapters into the workspace or an explicit output directory.
    public func exportBookTargets(
        projectID: String,
        format: ExportFormat,
        exportMode: BuildExportMode = .perChapter,
        outputDirectory: URL? = nil,
        explicitSingleFileURL: URL? = nil,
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
        progress: @escaping @Sendable (String) -> Void = { _ in },
        onEvent: (@Sendable (BuildProgressEvent) -> Void)? = nil
    ) async throws -> [BookExportReport] {
        guard let project = try await store.project(id: projectID) else {
            throw EngineSDKError.projectNotFound(projectID)
        }
        let allChapters = try productionChapters(projectID: projectID)
        guard !allChapters.isEmpty else { throw EngineSDKError.sourceNotImported(projectID) }
        let selected = try ChapterSelection.select(from: allChapters, spec: chapterSpec)
        let exportRootDir = outputDirectory ?? SonookWorkspaceLayout.audiobooksDirectory(workspaceRoot: workspaceRoot, project: project)
        let plannedTargets = planExportTargets(
            exportMode: exportMode, allChapters: allChapters, selected: selected, projectName: title ?? project.name,
            outputDir: exportRootDir, explicitSingleFileURL: exportMode == .singleFile ? explicitSingleFileURL : nil,
            audioMode: soundscapeEnabled ? .soundscape : (ambientFileURL != nil ? .ambient : .dry), format: format
        )
        return try await exportBookTargets(
            plannedTargets, projectID: projectID, format: format, author: author, narrator: narrator,
            ambientFileURL: ambientFileURL, ambientGainDB: ambientGainDB, ambientDuckingDB: ambientDuckingDB,
            chapterGapMs: chapterGapMs, soundscapeEnabled: soundscapeEnabled, soundLibraryDirectory: soundLibraryDirectory,
            sfxHelperExecutable: sfxHelperExecutable, sfxLicenseTag: sfxLicenseTag, allowSoftReview: allowSoftReview,
            progress: progress, onEvent: onEvent
        )
    }

    // Builds pass the exact targets checked for collisions with the manuscript and sidecars.
    private func exportBookTargets(
        _ plannedTargets: [PlannedExportTarget], projectID: String, format: ExportFormat,
        author: String? = nil, narrator: String? = nil, ambientFileURL: URL? = nil,
        ambientGainDB: Double = -24, ambientDuckingDB: Double = -8, chapterGapMs: Int = 1200,
        soundscapeEnabled: Bool, soundLibraryDirectory: URL?, sfxHelperExecutable: URL?, sfxLicenseTag: String?,
        allowSoftReview: Bool, progress: @escaping @Sendable (String) -> Void,
        onEvent: (@Sendable (BuildProgressEvent) -> Void)?
    ) async throws -> [BookExportReport] {
        let total = plannedTargets.count
        onEvent?(.init(stage: .exporting, completed: 0, total: total, message: "正在导出 \(total) 个 \(format.rawValue.uppercased()) 文件"))
        var exportedReports: [BookExportReport] = []
        for (idx, target) in plannedTargets.enumerated() {
            try Task.checkCancellation()
            onEvent?(.init(stage: .exporting, completed: idx, total: total, message: "正在导出 \(target.label)"))
            let report = try await exportBook(
                projectID: projectID, format: format, destinationURL: target.destinationURL, chapterSpec: target.chapterSpec,
                title: target.metadataTitle, author: author, narrator: narrator, ambientFileURL: ambientFileURL,
                ambientGainDB: ambientGainDB, ambientDuckingDB: ambientDuckingDB, chapterGapMs: chapterGapMs,
                soundscapeEnabled: soundscapeEnabled, soundLibraryDirectory: soundLibraryDirectory,
                sfxHelperExecutable: sfxHelperExecutable, sfxLicenseTag: sfxLicenseTag,
                allowSoftReview: allowSoftReview, progress: progress
            )
            exportedReports.append(report)
        }
        onEvent?(.init(stage: .exporting, completed: total, total: total, message: "已完成导出"))
        return exportedReports
    }

    private struct PlannedExportTarget {
        let label: String
        let metadataTitle: String
        let chapterSpec: String
        let destinationURL: URL
    }

    private func planExportTargets(
        exportMode: BuildExportMode,
        allChapters: [ChapterRecord],
        selected: [ChapterRecord],
        projectName: String,
        outputDir: URL,
        explicitSingleFileURL: URL?,
        audioMode: ExportAudioMode,
        format: ExportFormat
    ) -> [PlannedExportTarget] {
        let hasVolumes = allChapters.contains { $0.volumeNumber != nil && $0.volumeTitle != nil }
        switch exportMode {
        case .perChapter:
            return selected.map { ch in
                let dest = SonookWorkspaceLayout.sidecarChapterOutputURL(
                    in: outputDir,
                    chapter: ch,
                    hasVolumes: hasVolumes,
                    audioMode: audioMode,
                    format: format
                )
                return PlannedExportTarget(
                    label: ch.title,
                    metadataTitle: "\(projectName) · \(ch.title)",
                    chapterSpec: String(ch.chapterNumber),
                    destinationURL: dest
                )
            }

        case .mergeVolume:
            guard hasVolumes else {
                let dest = SonookWorkspaceLayout.sidecarAudiobookOutputURL(
                    in: outputDir,
                    title: projectName,
                    chapterNumbers: selected.map(\.chapterNumber),
                    totalChapterCount: allChapters.count,
                    audioMode: audioMode,
                    format: format
                )
                let spec = selected.map { String($0.chapterNumber) }.joined(separator: ",")
                return [PlannedExportTarget(label: projectName, metadataTitle: projectName, chapterSpec: spec, destinationURL: dest)]
            }
            var groups: [(volNum: Int?, volTitle: String?, chapters: [ChapterRecord])] = []
            for ch in selected {
                if let last = groups.last, last.volNum == ch.volumeNumber, last.volTitle == ch.volumeTitle {
                    groups[groups.count - 1].chapters.append(ch)
                } else {
                    groups.append((ch.volumeNumber, ch.volumeTitle, [ch]))
                }
            }
            return groups.map { group in
                let spec = group.chapters.map { String($0.chapterNumber) }.joined(separator: ",")
                if let volNum = group.volNum, let volTitle = group.volTitle, !volTitle.isEmpty {
                    let dest = SonookWorkspaceLayout.sidecarVolumeOutputURL(
                        in: outputDir,
                        volumeNumber: volNum,
                        volumeTitle: volTitle,
                        audioMode: audioMode,
                        format: format
                    )
                    return PlannedExportTarget(
                        label: volTitle,
                        metadataTitle: "\(projectName) · \(volTitle)",
                        chapterSpec: spec,
                        destinationURL: dest
                    )
                } else {
                    let first = group.chapters[0]
                    let dest = SonookWorkspaceLayout.sidecarChapterOutputURL(
                        in: outputDir,
                        chapter: first,
                        hasVolumes: false,
                        audioMode: audioMode,
                        format: format
                    )
                    return PlannedExportTarget(
                        label: first.title,
                        metadataTitle: "\(projectName) · \(first.title)",
                        chapterSpec: spec,
                        destinationURL: dest
                    )
                }
            }

        case .singleFile:
            let dest = explicitSingleFileURL ?? SonookWorkspaceLayout.sidecarAudiobookOutputURL(
                in: outputDir,
                title: projectName,
                chapterNumbers: selected.map(\.chapterNumber),
                totalChapterCount: allChapters.count,
                audioMode: audioMode,
                format: format
            )
            let spec = selected.map { String($0.chapterNumber) }.joined(separator: ",")
            return [PlannedExportTarget(label: projectName, metadataTitle: projectName, chapterSpec: spec, destinationURL: dest)]
        }
    }

    func findReusableProject(projectName: String, rawSHA256: String) async throws
        -> (project: ProjectRecord, sourceDoc: SourceDocumentRecord, chapters: [ChapterRecord])? {
        let projects = try await store.listProjects()
            .filter { $0.projectType == .audiobook && $0.name == projectName }
            .sorted {
                if $0.createdAtISO8601 == $1.createdAtISO8601 { return $0.projectID > $1.projectID }
                return $0.createdAtISO8601 > $1.createdAtISO8601
            }
        for project in projects {
            guard let sourceDoc = try currentBookSource(projectID: project.projectID),
                  sourceDoc.rawSHA256 == rawSHA256 else {
                continue
            }
            let chapters = try productionChapters(projectID: project.projectID)
            if !chapters.isEmpty {
                return (project, sourceDoc, chapters)
            }
        }
        return nil
    }

    func referenceEntryForRouting(_ options: ProductionOptions?) async throws -> ModelRegistryEntry? {
        guard options?.guidedProduction?.dubbingMode != nil, let id = options?.preferredAuditionTTSModelID else { return nil }
        return try await resolveModelEntry(explicitID: id, kind: .tts)
    }

    private func allSelectedSegmentsReusable(
        projectID: String,
        selectedChapters: [ChapterRecord],
        mainTTSEntry: ModelRegistryEntry
    ) async throws -> Bool {
        guard let catalog = try await store.loadCatalog(projectID: projectID) else { return false }
        let options = try await store.project(id: projectID)?.options
        let breeze = try await referenceEntryForRouting(options)
        var reviewedAssets: Set<String>?
        for ch in selectedChapters {
            guard let script = try await store.loadScript(projectID: projectID, chapterID: ch.chapterID),
                  script.sourceDocumentRevision == ch.sourceDocumentRevision,
                  !script.segments.isEmpty else {
                return false
            }
            for seg in script.segments {
                guard seg.status == .verified || seg.status == .needsReview,
                      let assetID = seg.audioArtifactID,
                      let asset = try await store.asset(id: assetID),
                      try await store.verifyAssetIntegrity(assetID: assetID) else {
                    return false
                }
                guard let card = catalog.resolveCharacter(namedOrAliased: seg.speakerID) else {
                    return false
                }
                let entry = options?.guidedProduction?.dubbingMode?.engine(for: seg) == .breeze ? breeze ?? mainTTSEntry : mainTTSEntry
                let expectedFP = card.synthesisFingerprint(
                    chapterIndex: ch.chapterNumber,
                    spokenText: seg.spokenText,
                    direction: seg.direction,
                    providerID: entry.providerID,
                    modelID: entry.modelID,
                    modelRevision: entry.revision
                )
                guard asset.provenance.inputFingerprint == expectedFP else {
                    return false
                }
                if seg.status == .needsReview {
                    if reviewedAssets == nil {
                        let audits = try await store.loadQualityAudits(projectID: projectID,
                            chapterID: selectedChapters.count == 1 ? ch.chapterID : nil)
                        reviewedAssets = Set(audits.byAssetID.keys)
                    }
                    guard reviewedAssets?.contains(assetID) == true else { return false }
                }
            }
        }
        return true
    }

    public func resumeBuild(
        projectID: String, jobID: String, format: ExportFormat = .m4a,
        exportMode: BuildExportMode = .perChapter, chapterSpec: String? = nil,
        onEvent: (@Sendable (BuildProgressEvent) -> Void)? = nil
    ) async throws -> AudiobookBuildReport {
        try Task.checkCancellation()
        guard let project = try await store.project(id: projectID) else { throw EngineSDKError.projectNotFound(projectID) }
        guard let snapshot = try await jobSnapshot(jobID: jobID) else { throw EngineSDKError.jobNotFound(jobID) }
        guard snapshot.job.projectID == projectID else {
            throw EngineSDKError.invalidInput("Job '\(jobID)' does not belong to project '\(projectID)'")
        }
        let generation = try await withTaskCancellationHandler {
            try await resumeJob(jobID: jobID, progress: nil, onEvent: onEvent)
        } onCancel: {
            Task { _ = try? await self.cancelJob(jobID: jobID) }
        }
        try Task.checkCancellation()
        let status = generation.cancelled ? JobStatus.cancelled : generation.finalStatus
        let finished = status == .completed || status == .needsReview
        let verification = try await verifyProject(projectID: projectID, chapterSpec: chapterSpec)
        try Task.checkCancellation()
        let characterCount = try await store.loadCatalog(projectID: projectID)?.cards.count
        let exports = finished && verification.exportReady ? try await exportBookTargets(
            projectID: projectID, format: format, exportMode: exportMode, chapterSpec: chapterSpec, onEvent: onEvent
        ) : []
        let guidance = buildRecoveryGuidance(projectID: projectID, jobID: jobID, chapterSpec: chapterSpec,
                                             finished: finished, exportReady: verification.exportReady)
        return AudiobookBuildReport(projectID: projectID, jobID: jobID,
            status: finished ? (exports.isEmpty ? .needsReview : .completed) : status,
            blockingSegmentIDs: verification.blockingSegmentIDs,
            softReviewSegmentIDs: verification.softReviewSegmentIDs.isEmpty ? nil : verification.softReviewSegmentIDs,
            guidance: guidance, export: exports.first, exports: exports.isEmpty ? nil : exports, publication: nil,
            outputDirectory: exports.isEmpty ? nil : SonookWorkspaceLayout.audiobooksDirectory(workspaceRoot: workspaceRoot, project: project).path,
            charactersPath: nil, verifyReportPath: nil, chapterCount: verification.chapters.count,
            characterCount: characterCount, resumedExistingProject: true)
    }

    /// Resumes an existing audiobook project across all stages (chapter analysis, TTS/ASR generation, and export),
    /// reusing all completed chapter scripts, timbre anchors, and verified audio assets.
    public func resumeProjectBuild(
        projectID: String,
        format: ExportFormat = .m4a,
        exportMode: BuildExportMode = .perChapter,
        chapterSpec: String? = nil,
        strictReview: Bool = false,
        maxRepairRounds: Int = 2,
        seed: UInt64 = 42,
        progress: @escaping @Sendable (String) -> Void = { _ in },
        onEvent: (@Sendable (BuildProgressEvent) -> Void)? = nil,
        onJobCreated: (@Sendable (_ projectID: String, _ jobID: String) -> Void)? = nil
    ) async throws -> AudiobookBuildReport {
        try Task.checkCancellation()
        guard let project = try await store.project(id: projectID) else {
            throw EngineSDKError.projectNotFound(projectID)
        }
        let allChapters = try productionChapters(projectID: projectID)
        guard !allChapters.isEmpty else {
            throw EngineSDKError.sourceNotImported(projectID)
        }
        let selected = try ChapterSelection.select(from: allChapters, spec: chapterSpec)
        let (llm, audition, tts, asr) = try await productionModels(for: project)

        @Sendable func emit(_ event: BuildProgressEvent) {
            progress(event.message)
            onEvent?(event)
        }

        emit(.init(stage: .analyzing, message: "正在核对章节分析缓存，从上次断点继续"))
        let analysis = try await analyzeChapters(
            projectID: projectID,
            chapterSpec: chapterSpec,
            llmModelID: llm,
            seed: seed,
            skipExistingScripts: true,
            progress: progress,
            onEvent: emit
        )
        try Task.checkCancellation()

        let mainTTSEntry = try await resolveModelEntry(explicitID: tts, kind: .tts, preferProviderContaining: "voxcpm2")
        let canReuseGeneration = try await allSelectedSegmentsReusable(
            projectID: projectID,
            selectedChapters: selected,
            mainTTSEntry: mainTTSEntry
        )

        let jobID: String
        let jobStatus: JobStatus
        if canReuseGeneration {
            let latestJob = try await store.listJobs(projectID: projectID).last
            jobID = latestJob?.jobID ?? "cached"
            jobStatus = .completed
            emit(.init(stage: .synthesizing, message: "已复用全部 \(selected.count) 章音频合成缓存（跳过 TTS/ASR）"))
        } else if let reusableJob = try await findResumableAudiobookJob(projectID: projectID, chapterIDs: selected.map(\.chapterID)) {
            jobID = reusableJob.jobID
            onJobCreated?(projectID, jobID)
            emit(.init(stage: .synthesizing, message: "正在从上次合成检查点继续"))
            let generation = try await withTaskCancellationHandler {
                try await resumeJob(jobID: jobID, progress: progress, onEvent: emit)
            } onCancel: {
                Task { _ = try? await self.cancelJob(jobID: jobID) }
            }
            try Task.checkCancellation()
            jobStatus = generation.cancelled ? .cancelled : generation.finalStatus
        } else {
            let job = try await submitAudiobookGenerateJob(
                projectID: projectID,
                chapterSpec: chapterSpec,
                auditionTTSModelID: audition,
                mainTTSModelID: tts,
                asrModelID: asr,
                seed: seed,
                maxRepairRounds: maxRepairRounds
            )
            jobID = job.job.jobID
            jobStatus = try await runBuildJob(job.job, onJobCreated: onJobCreated, progress: progress, onEvent: emit)
        }

        emit(.init(stage: .synthesizing, message: "正在核验片段与音频文件"))
        let verification = try await verifyProject(projectID: projectID, chapterSpec: chapterSpec)
        try Task.checkCancellation()

        let finished = jobStatus == .completed || jobStatus == .needsReview
        let allowSoftReview = !strictReview
        let gatePassed = allowSoftReview ? verification.softExportReady : verification.exportReady
        let effectiveBlocking = allowSoftReview ? verification.hardBlockingSegmentIDs : verification.blockingSegmentIDs

        let readySpecs = verification.autoExportChapterSpecs(mode: exportMode, allowSoftReview: allowSoftReview)
        let exports = finished && !readySpecs.isEmpty ? try await exportBookTargets(
            projectID: projectID, format: format, exportMode: exportMode, chapterSpec: readySpecs.joined(separator: ","),
            allowSoftReview: allowSoftReview, progress: progress, onEvent: emit
        ) : []

        let guidance = buildRecoveryGuidance(
            projectID: projectID,
            jobID: jobID,
            chapterSpec: chapterSpec,
            finished: finished,
            exportReady: gatePassed
        )
        return AudiobookBuildReport(
            projectID: projectID,
            jobID: jobID,
            status: finished ? (gatePassed ? .completed : .needsReview) : jobStatus,
            blockingSegmentIDs: effectiveBlocking,
            softReviewSegmentIDs: verification.softReviewSegmentIDs.isEmpty ? nil : verification.softReviewSegmentIDs,
            guidance: guidance,
            export: exports.first,
            exports: exports.isEmpty ? nil : exports,
            publication: nil,
            outputDirectory: exports.isEmpty ? nil : SonookWorkspaceLayout.audiobooksDirectory(workspaceRoot: workspaceRoot, project: project).path,
            charactersPath: nil,
            verifyReportPath: nil,
            chapterCount: analysis.chapters.count,
            characterCount: analysis.characterCount,
            resumedExistingProject: true
        )
    }

    private func findResumableAudiobookJob(projectID: String, chapterIDs: [String]) async throws -> JobRecord? {
        let resumableStatuses: Set<JobStatus> = [.cancelled, .failed, .pending, .paused]
        let jobs = try await store.listJobs(projectID: projectID).reversed()
        let decoder = JSONDecoder()
        for job in jobs where job.workflowKind == "audiobook-mlx" && resumableStatuses.contains(job.status) {
            guard let data = job.configJSON.data(using: .utf8),
                  let cfg = try? decoder.decode(AudiobookMLXJobConfig.self, from: data),
                  cfg.chapterIDs == chapterIDs else {
                continue
            }
            return job
        }
        return nil
    }

    private func buildRecoveryGuidance(projectID: String, jobID: String, chapterSpec: String?, finished: Bool,
                                       exportReady: Bool) -> [String] {
        func quoted(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        let workspace = "--workspace \(quoted(workspaceRoot.path))"
        let selection = chapterSpec.map { " --chapters \(quoted($0))" } ?? ""
        let scope = "--project \(quoted(projectID))\(selection) \(workspace)"
        var guidance: [String] = []
        if !finished {
            guidance += ["sonook job status \(quoted(jobID)) \(workspace)", "sonook job resume \(quoted(jobID)) \(workspace)"]
        }
        if !exportReady {
            guidance += ["sonook review list \(scope)", "sonook review retry \(scope)",
                         "sonook review approve-all \(scope) --note '<review note>'"]
        }
        return guidance
    }

    func runBuildJob(_ job: JobRecord, onJobCreated: (@Sendable (String, String) -> Void)?,
                     progress: @escaping @Sendable (String) -> Void,
                     onEvent: @escaping @Sendable (BuildProgressEvent) -> Void) async throws -> JobStatus {
        let jobID = job.jobID
        return try await withTaskCancellationHandler {
            onJobCreated?(job.projectID, jobID)
            progress("[Build] Running generation job \(jobID)...")
            let generation = try await runJob(jobID: jobID, progress: progress, onEvent: onEvent)
            try Task.checkCancellation()
            return generation.cancelled ? .cancelled : generation.finalStatus
        } onCancel: {
            Task { _ = try? await self.cancelJob(jobID: jobID) }
        }
    }
}
