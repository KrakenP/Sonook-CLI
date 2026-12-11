import AudioCore
@testable import EngineSDK
import Foundation
@testable import ModelRuntime
import os
import Testing
import WorkflowKit

private let firstLine = "雨停了。"
private let secondLine = "天亮了。"
private let metrics = InferenceMetrics(providerID: "fake", modelID: "fixture", modelRevision: "1", inferenceDurationMs: 1)

private struct FixtureTTS: BatchSpeechProvider {
    let isLoaded = true
    let capabilities = TTSCapabilities(parameters: [
        "seed": .anyValue, "control_instruction": .anyValue, "voice_design_prompt": .anyValue,
        "language": .anyValue, "temperature": .anyValue, "top_p": .anyValue
    ])
    let hasInternalSilence: @Sendable (String, UInt64) -> Bool
    let batches: OSAllocatedUnfairLock<[[String]]>
    func load() {}
    func unload() {}

    func canBatch(_ first: SpeechRequest, with next: SpeechRequest) -> Bool {
        first.parameters == next.parameters
    }

    func synthesizeBatch(_ requests: [SpeechRequest]) async throws -> [SynthesizedAudio] {
        batches.withLock { $0.append(requests.map(\.text)) }
        var results = [SynthesizedAudio]()
        for request in requests { results.append(try await synthesize(request)) }
        return results
    }

    func synthesizeAccepted(text: String, parameters: AcceptedParameters) throws -> SynthesizedAudio {
        let seed = try #require(parameters["seed"].flatMap(UInt64.init))
        let rate = 8_000
        // The level identifies the line to the fake ASR, even after writing and reading the WAV.
        let audible = Array(repeating: Float(text == firstLine ? 0.25 : 0.5), count: rate / 10)
        var samples = audible
        if hasInternalSilence(text, seed) {
            samples += Array(repeating: 0, count: 3 * rate)
        }
        samples += audible
        return try SynthesizedAudio(pcmSamples: samples, sampleRate: rate, metrics: metrics)
    }
}

private struct FixtureASR: ASRProvider {
    let isLoaded = true
    let capabilities = ASRCapabilities(parameters: ["language": .anyValue])
    func load() {}
    func unload() {}

    func transcribeAccepted(pcmSamples: [Float], sampleRate: Int, parameters: AcceptedParameters) -> TranscriptResult {
        TranscriptResult(text: pcmSamples.first == 0.25 ? firstLine : secondLine, metrics: metrics)
    }
}

private struct FixtureLLM: LLMProvider {
    let isLoaded = true
    let capabilities = LLMCapabilities(parameters: [
        "system_prompt": .anyValue, "max_tokens": .anyValue, "temperature": .anyValue, "enable_thinking": .anyValue
    ])
    func load() {}
    func unload() {}

    func generateAccepted(prompt: String, parameters: AcceptedParameters) -> LLMResponse {
        LLMResponse(text: """
            {"characters":[],"attributions":[{"index":0,"speaker":"旁白"},{"index":1,"speaker":"旁白"}]}
            """, metrics: metrics)
    }
}

private struct IntegrityBook {
    let engine: SonookEngine
    let projectID: String
    let source: URL
    let runtime: ModelResourceManager
    let lines: [String]
    let batches = OSAllocatedUnfairLock(initialState: [[String]]())

    init(root: URL, lines: [String], hasInternalSilence: @escaping @Sendable (String, UInt64) -> Bool) async throws {
        self.lines = lines
        engine = try SonookEngine(workspaceRoot: root)
        projectID = try await engine.createProject(name: "音频质检").projectID
        source = root.appendingPathComponent("book.txt")
        try Data(lines.joined(separator: "\n").utf8).write(to: source)
        runtime = ModelResourceManager { [batches] entry, _ in
            switch entry.kind {
            case .tts: return .tts(FixtureTTS(hasInternalSilence: hasInternalSilence, batches: batches))
            case .asr: return .asr(FixtureASR())
            case .llm: return .llm(FixtureLLM())
            case .sfx: throw ModelRuntimeError.unsupportedProvider(entry.providerID)
            }
        }
        for (id, kind) in [("llm", ModelKind.llm), ("tts", .tts), ("asr", .asr)] {
            _ = try await engine.registerModel(modelID: id, kind: kind, providerID: "fake-\(id)",
                                               localPath: root.path, estimatedPeakMiB: 256)
        }
    }

    func submitAudiobook() async throws -> JobSnapshot {
        let chapters = try await engine.importBook(projectID: projectID, fileURL: source).chapters
        let chapter = try #require(chapters.first)
        let card = CharacterVoiceCard(characterID: "reader", canonicalName: "朗读者")
        try await engine.store.saveCatalog(.init(projectID: projectID, cards: [card]))
        var offset = chapter.sourceSpan.start
        var segments: [ScriptSegment] = []
        for (index, line) in lines.enumerated() {
            let span = try SourceSpan(start: offset, endExclusive: offset + line.utf8.count)
            segments.append(.init(segmentID: "line_\(index + 1)", chapterID: chapter.chapterID,
                                  sourceDocumentRevision: chapter.sourceDocumentRevision, sourceSpan: span,
                                  sourceText: line, spokenText: line, speakerID: card.characterID,
                                  voiceProfileRevision: "1", scriptRevision: 1))
            offset = span.endExclusive + 1
        }
        try await engine.store.saveScript(.init(chapterID: chapter.chapterID, sourceDocumentRevision: chapter.sourceDocumentRevision,
                                                scriptRevision: 1, segments: segments), projectID: projectID)
        return try await engine.submitAudiobookGenerateJob(projectID: projectID, auditionTTSModelID: "tts",
                                                          mainTTSModelID: "tts", asrModelID: "asr", seed: 42, maxRepairRounds: 2)
    }

    func audiobookWorkflow(_ job: JobSnapshot, onEvent: (@Sendable (BuildProgressEvent) -> Void)? = nil,
                           log: @escaping @Sendable (String) -> Void = { _ in }) -> WorkflowEngine {
        let executor = AudiobookMLXNodeExecutor(store: engine.store, runtime: runtime, ignoreStopHook: false,
                                                stderrLog: log, nodes: job.nodes, onEvent: onEvent)
        return WorkflowEngine(store: engine.store, artifactStore: engine.store, executor: executor)
    }

    func node(_ id: String, in job: JobSnapshot) async throws -> JobNodeRecord {
        let snapshot = try #require(try await engine.jobSnapshot(jobID: job.job.jobID))
        return try #require(snapshot.nodes.first { $0.nodeID == id })
    }
}

@Suite struct ASRAudioIntegrityTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

    @Test func shiftedSeedRepairsAudioAndOpensExportGate() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let lines = [firstLine, secondLine]
        let repairSeed = SegmentAutoRepairPolicy().seed(forBaseSeed: 42, round: 1)
        let book = try await IntegrityBook(root: root, lines: lines) { _, seed in seed != repairSeed }
        let job = try await book.submitAudiobook()
        let events = OSAllocatedUnfairLock(initialState: [BuildProgressEvent]())
        let workflow = book.audiobookWorkflow(job, onEvent: { event in
            if event.subphase == "repair" { events.withLock { $0.append(event) } }
        })
        let report = try await workflow.run(jobID: job.job.jobID)
        #expect(report.failedNodeIDs.isEmpty)
        #expect(book.batches.withLock { $0 } == [lines, lines])
        let asr = try await book.node("04_asr_line_1", in: job)
        #expect(asr.status == .needsReview && asr.attemptCount == 1)
        let auditID = try #require(asr.outputAssetID)
        let auditData = try await book.engine.store.readVerifiedData(for: auditID)
        #expect(asr.outputPayloadJSON == String(decoding: auditData, as: UTF8.self))
        let audit = try JSONDecoder().decode(SegmentQualityAudit.self, from: auditData)
        #expect(audit.failureReasons == [QualityReason.internalSilence.rawValue])
        #expect(try await book.node("05_auto_repair_round_01", in: job).status == .completed)
        let verification = try await book.engine.verifyProject(projectID: book.projectID)
        #expect(verification.exportReady && verification.verifiedSegments == 2)
        let repaired = try #require(verification.chapters.first?.segments.first)
        #expect(repaired.status == .verified && repaired.audioAssetID != audit.wavAssetID)
        let progress = events.withLock { $0 }
        #expect(progress.allSatisfy { $0.stage == .synthesizing })
        // Two synthesis starts, two verification starts, round completion, then an empty second round.
        #expect(progress.map(\.completed) == [0, 1, 0, 1, 2, 0])
        #expect(progress.map(\.total) == [2, 2, 2, 2, 2, 0])
        #expect(progress.contains { $0.message.contains("重新校验 2/2") && $0.message.contains("已修好 1 个") })
    }

    @Test func exhaustedRepairsKeepBrokenAudioBlockedWithoutRetryingASR() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let book = try await IntegrityBook(root: root, lines: [firstLine]) { _, _ in true }
        let job = try await book.submitAudiobook()
        let workflow = book.audiobookWorkflow(job)
        let report = try await workflow.run(jobID: job.job.jobID)
        #expect(report.failedNodeIDs.isEmpty)
        let asr = try await book.node("04_asr_line_1", in: job)
        #expect(asr.status == .needsReview && asr.attemptCount == 1)
        for id in ["05_auto_repair_round_01", "05_auto_repair_round_02"] {
            let round = try await book.node(id, in: job)
            #expect(round.status == .completed)
            let payload = try #require(round.outputPayloadJSON)
            let counts = try JSONDecoder().decode([String: Int].self, from: Data(payload.utf8))
            #expect(counts["attempted"] == 1 && counts["repaired"] == 0)
        }
        let verification = try await book.engine.verifyProject(projectID: book.projectID)
        #expect(!verification.exportReady && verification.hardBlockingSegmentIDs == ["line_1"])
        #expect(verification.chapters.first?.segments.first?.status == .failed)
        #expect(try await workflow.resume(jobID: job.job.jobID).executedNodeIDs.isEmpty)
    }

    @Test(arguments: [false, true])
    func cancellingRepairAtSegmentBoundariesPreservesAcceptedAudio(duringVerification: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let handle = OSAllocatedUnfairLock(initialState: Optional<Task<WorkflowRunReport, any Error>>.none)
        let book = try await IntegrityBook(root: root, lines: [firstLine, secondLine]) { line, seed in
            if !duringVerification && line == firstLine && seed != 42 { handle.withLock { $0?.cancel() } }
            return seed == 42
        }
        let job = try await book.submitAudiobook()
        let workflow = book.audiobookWorkflow(job, log: { message in
            if duringVerification && message.contains("Repair r1 line_1:") { handle.withLock { $0?.cancel() } }
        })
        let start = AsyncStream<Void>.makeStream()
        let task = Task {
            var iterator = start.stream.makeAsyncIterator()
            _ = await iterator.next()
            return try await workflow.run(jobID: job.job.jobID)
        }
        handle.withLock { $0 = task }
        start.continuation.yield(())
        start.continuation.finish()

        let stopped = try await task.value
        #expect(stopped.cancelled && stopped.failedNodeIDs.isEmpty)
        #expect(try await book.node("05_auto_repair_round_01", in: job).status == .cancelled)
        let verification = try await book.engine.verifyProject(projectID: book.projectID)
        let segments = try #require(verification.chapters.first?.segments)
        #expect(segments.map(\.status) == (duringVerification ? [.verified, .failed] : [.failed, .failed]))
        let resumed = try await workflow.resume(jobID: job.job.jobID)
        #expect(resumed.failedNodeIDs.isEmpty)
        let final = try await book.engine.verifyProject(projectID: book.projectID)
        #expect(final.exportReady)
        if duringVerification {
            #expect(final.chapters.first?.segments.first?.audioAssetID == segments.first?.audioAssetID)
        }
    }

    @Test func chapterRenderRejectsFailedAudioAfterOtherSegmentsFinishASR() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let book = try await IntegrityBook(root: root, lines: [firstLine, secondLine]) { line, _ in line == firstLine }
        let job = try await book.engine.submitChapterMLXJob(projectID: book.projectID, inputFilePath: book.source,
            llmModelID: "llm", auditionTTSModelID: "tts", mainTTSModelID: "tts", asrModelID: "asr", allowNeedsReviewInRender: true)
        let executor = RealMLXChapterNodeExecutor(store: book.engine.store, runtime: book.runtime)
        let workflow = WorkflowEngine(store: book.engine.store, artifactStore: book.engine.store, executor: executor)
        let report = try await workflow.run(jobID: job.job.jobID)
        #expect(report.failedNodeIDs == ["06_render_chapter"])
        let first = try await book.node("05_asr_seg_0001", in: job)
        #expect(first.status == .needsReview && first.attemptCount == 1)
        #expect(first.lastError?.contains(QualityReason.internalSilence.rawValue) == true)
        let reportID = try #require(first.outputAssetID)
        let data = try await book.engine.store.readVerifiedData(for: reportID)
        #expect(first.outputPayloadJSON == String(decoding: data, as: UTF8.self))
        #expect(try await book.node("05_asr_seg_0002", in: job).status == .completed)
        let render = try await book.node("06_render_chapter", in: job)
        #expect(render.status == .failed && render.attemptCount == 1 && render.outputAssetID == nil)
        #expect(render.lastError?.contains("seg_0001") == true)
        #expect(try await book.engine.store.listAssets(projectID: book.projectID, kind: .chapterRender).isEmpty)
    }
}
