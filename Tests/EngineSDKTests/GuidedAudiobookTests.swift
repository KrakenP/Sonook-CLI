import AudioCore
import AudioRenderKit
@testable import EngineSDK
import Foundation
import XCTest

final class GuidedAudiobookTests: XCTestCase {
    func testLegacyOptionsAndGuidedCheckpointRoundTrip() throws {
        let old = try JSONDecoder().decode(ProductionOptions.self, from: Data("{}".utf8))
        XCTAssertNil(old.guidedProduction)
        var options = old
        options.preferredLLMModelID = "qwen4"
        options.guidedProduction = GuidedProduction(format: .m4a)
        options.guidedProduction?.phase = .recording
        options.guidedProduction?.completedChapterIDs = ["one"]
        XCTAssertEqual(try JSONDecoder().decode(ProductionOptions.self, from: JSONEncoder().encode(options)), options)
    }

    func testLongBookOnlyPreparesNextThreeUnfinishedChapters() throws {
        let span = try SourceSpan(start: 0, endExclusive: 1)
        let chapters = (1...100).map { index in
            ChapterRecord(projectID: "book", chapterID: "ch_\(index)", chapterNumber: index, title: String(index),
                          sourceDocumentRevision: "v1", sourceSpan: span)
        }
        let first = SonookEngine.nextCastWindow(chapters: chapters, completed: [])
        XCTAssertEqual(first.map(\.chapterNumber), [1, 2, 3])
        let later = SonookEngine.nextCastWindow(chapters: chapters, completed: Set(chapters.prefix(98).map(\.chapterID)))
        XCTAssertEqual(later.map(\.chapterNumber), [99, 100])
    }

    func testChapterDirectoryIsAvailableBeforeModelSetup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = try SonookEngine(workspaceRoot: root)
        let manuscript = root.appendingPathComponent("sample.txt")
        try "第一章 抵达\n车停了。\n第二章 重逢\n两人走向车站。".write(to: manuscript, atomically: true, encoding: .utf8)
        let book = try await engine.openGuidedBook(sourceURL: manuscript, title: "sample", llmID: "llm", directorID: "director", dubbingMode: .smart, format: .m4a)
        let chapters = try await engine.listChapters(projectID: book.projectID)
        XCTAssertEqual(chapters.filter { $0.chapterNumber > 0 }.map(\.chapterNumber), [1, 2])
        let reopened = try SonookEngine(workspaceRoot: root)
        let reused = try await reopened.openGuidedBook(sourceURL: manuscript, title: "sample", llmID: "different", directorID: "different", dubbingMode: .speed, format: .wav)
        XCTAssertEqual(reused.projectID, book.projectID)
        XCTAssertEqual(reused.options.preferredLLMModelID, "llm")
        XCTAssertEqual(reused.options.directorModelID, "director")
        let phase = try await engine.guidedState(book.projectID)?.phase
        XCTAssertEqual(phase, .preparing)
    }

    func testManuscriptAuditionsRequireTheSpeakersWordsAndSkipSoundEffects() throws {
        let span = try SourceSpan(start: 0, endExclusive: 4)
        let chapter = ChapterRecord(projectID: "book", chapterID: "one", chapterNumber: 1, title: "第一章 借伞",
                                    sourceDocumentRevision: "v1", sourceSpan: span)
        let catalog = CharacterVoiceCatalog(projectID: "book", cards: [
            .init(characterID: "char_narrator", canonicalName: "旁白"),
            .init(characterID: "q", canonicalName: "青雨", aliases: ["小青"]),
            .init(characterID: "b", canonicalName: "博文"),
            .init(characterID: "s", canonicalName: "门卫"),
            .init(characterID: "j", canonicalName: "客人")
        ])
        func segment(_ id: String, _ speaker: String, _ text: String, _ evidence: [String] = []) -> ScriptSegment {
            .init(segmentID: id, chapterID: "one", sourceDocumentRevision: "v1", sourceSpan: span, sourceText: text,
                  spokenText: text, speakerID: speaker, voiceProfileRevision: "1", scriptRevision: 1, attributionEvidence: evidence)
        }
        let script = ScriptDocument(chapterID: "one", sourceDocumentRevision: "v1", scriptRevision: 1, segments: [
            segment("heading", "char_narrator", "第一章 借伞"),
            segment("mentioned", "char_narrator", "博文的伞落在了门口。"),
            segment("tentative", "q", "这句还无法确认是谁说的。", ["needs_review:unresolved_dialogue_speaker"]),
            segment("narration", "q", "大家从街上走了过来。", ["[deterministic:narration]"]),
            segment("noise", "q", "沙……沙……"),
            segment("noise2", "s", "砰！咔嚓，噼里啪啦。"),
            segment("noise3", "s", "咕噜咕噜，哐啷哐啷！"),
            segment("gasp", "s", "啊……啊！"),
            segment("one", "q", "好。"),
            segment("speech", "小青", "啪！别忘了把雨伞带上。"),
            segment("short", "j", "当心！")
        ])
        let cast = ManuscriptCast.select(chapters: [chapter], scripts: [script], catalog: catalog)
        let chosen = cast.auditions
        XCTAssertEqual(cast.cards.map(\.characterID), ["char_narrator", "q", "j"])
        XCTAssertEqual(cast.characterCount, 2)
        XCTAssertEqual(cast.chapterCharacterCounts, ["one": 2])
        XCTAssertEqual(chosen["q"]?.segment.spokenText, "别忘了把雨伞带上。")
        XCTAssertEqual(chosen["char_narrator"]?.segment.segmentID, "mentioned")
        XCTAssertEqual(chosen["j"]?.segment.spokenText, "当心！")
        XCTAssertNil(chosen["b"])
        XCTAssertNil(chosen["s"])

        let intro = ScriptDocument(chapterID: "one", sourceDocumentRevision: "v1", scriptRevision: 1,
            segments: [segment("intro", "char_narrator", "青雨和博文都还没到。")])
        let narrationOnly = ManuscriptCast.select(chapters: [chapter], scripts: [intro], catalog: catalog)
        XCTAssertEqual(narrationOnly.cards.map(\.characterID), ["char_narrator"])
        XCTAssertEqual(narrationOnly.characterCount, 0)
        XCTAssertEqual(narrationOnly.chapterCharacterCounts, ["one": 0])

        let later = ChapterRecord(projectID: "book", chapterID: "two", chapterNumber: 2, title: "第二章 再会",
                                  sourceDocumentRevision: "v2", sourceSpan: span)
        func laterScript(_ revision: String) -> ScriptDocument {
            let line = ScriptSegment(segmentID: "reply", chapterID: "two", sourceDocumentRevision: revision,
                sourceSpan: span, sourceText: "走！", spokenText: "走！", speakerID: "博文", voiceProfileRevision: "1", scriptRevision: 1)
            return ScriptDocument(chapterID: "two", sourceDocumentRevision: revision, scriptRevision: 1, segments: [line])
        }
        let chapters = [chapter, later]
        let before = ManuscriptCast.select(chapters: chapters, scripts: [script, laterScript("old")], catalog: catalog)
        XCTAssertEqual(before.cards, cast.cards)
        let after = ManuscriptCast.select(chapters: chapters, scripts: [script, laterScript("v2")], catalog: catalog)
        XCTAssertEqual(after.cards.map(\.characterID), ["char_narrator", "q", "b", "j"])
        XCTAssertEqual(after.characterCount, 3)
        XCTAssertEqual(after.chapterCharacterCounts, ["one": 2, "two": 1])
        XCTAssertNil(after.auditions["b"], "One real word establishes a speaking role even if too short for a voice sample")
    }

    /// Explicit on-device playback check for an existing guided book. Only missing audition assets are generated.
    func testLocalExistingBookAuditions() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let workspace = env["SONOOK_TEST_AUDITION_WORKSPACE"], let id = env["SONOOK_TEST_AUDITION_PROJECT"] else {
            throw XCTSkip("Requires a local guided book with a prepared cast")
        }
        let engine = try SonookEngine(workspaceRoot: URL(fileURLWithPath: workspace))
        let record = try await engine.store.project(id: id)
        let book = try XCTUnwrap(record)
        let catalog = try await engine.loadCharacters(projectID: id)
        let scripts = try await engine.listScripts(projectID: id)
        let selected = try await engine.manuscriptAuditions(projectID: id)
        XCTAssertFalse(selected.isEmpty)
        let asr = try await engine.resolveModelEntry(explicitID: book.options.preferredASRModelID, kind: .asr)
        for card in catalog.cards {
            let url = try await engine.auditionAudioURL(forCharacterID: card.characterID, inProjectID: id)
            guard let line = selected[card.characterID] else {
                XCTAssertNil(url)
                continue
            }
            let audioURL = try XCTUnwrap(url)
            XCTAssertEqual(catalog.resolveCharacter(namedOrAliased: line.segment.speakerID)?.characterID, card.characterID)
            let (samples, rate) = try PCMCodec.readMonoSamples(from: audioURL)
            let readback = try await engine.interactiveSpeech.transcribe(.init(pcmSamples: samples, sampleRate: rate,
                parameters: ["language": "Chinese"]), using: asr)
            let raw = ChineseCERCalculator.calculate(reference: line.segment.spokenText, hypothesis: readback.text).cer
            let syllable = ChineseHomophoneMatcher.syllableCER(reference: line.segment.spokenText, hypothesis: readback.text)
            print("Audition readback \(card.characterID) CER \(raw), syllable CER \(syllable)")
            XCTAssertFalse(readback.text.isEmpty)
            XCTAssertLessThan(syllable, 0.25)
        }
        let afterCast = try await engine.loadCharacters(projectID: id)
        let afterScripts = try await engine.listScripts(projectID: id)
        XCTAssertEqual(afterCast, catalog)
        XCTAssertEqual(afterScripts, scripts)
    }

    func testLocalSelectableLanguageModelsDirectOriginalDialogue() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let small = env["SONOOK_TEST_TEXT_9B"], let large = env["SONOOK_TEST_QWEN4"],
              let path = env["SONOOK_TEST_MODEL_PAIR_WORKSPACE"] else { throw XCTSkip("Requires both local text model fixtures") }
        let root = URL(fileURLWithPath: path), engine = try SonookEngine(workspaceRoot: root)
        _ = try await engine.registerModel(modelID: "text-9b", kind: .llm, providerID: "mlx-swift-lm", localPath: small, estimatedPeakMiB: 6144)
        _ = try await engine.registerModel(modelID: "director-35b", kind: .llm, providerID: "omlx-qwen4-text", localPath: large, estimatedPeakMiB: 36000)
        let source = root.appendingPathComponent("post.txt")
        try "第一章 晴日\n许宁合上窗户，轻声说：“雨停了，我们出发吧。”".write(to: source, atomically: true, encoding: .utf8)
        for director in ["text-9b", "director-35b"] {
            let book = try await engine.openGuidedBook(sourceURL: source, title: director, llmID: "text-9b", directorID: director, dubbingMode: .smart, format: .m4a)
            _ = try await engine.analyzeChapters(projectID: book.projectID)
            let script = try await engine.listScripts(projectID: book.projectID).flatMap(\.segments)
            let dialogue = try XCTUnwrap(script.first { $0.spokenText.contains("我们出发吧") })
            XCTAssertNotEqual(dialogue.speakerID, "char_narrator")
            XCTAssertNotNil(dialogue.direction.dubbingEngine)
        }
    }

    func testLocalTwoChapterProduction() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let workspace = env["SONOOK_GUIDED_TEST_WORKSPACE"], let llm = env["SONOOK_TEST_QWEN4"],
              let tts = env["SONOOK_TEST_BREEZE"], let design = env["SONOOK_TEST_VOICEDESIGN"],
              let asr = env["SONOOK_TEST_ASR"] else { throw XCTSkip("Requires local model fixtures") }
        let root = URL(fileURLWithPath: workspace)
        let engine = try SonookEngine(workspaceRoot: root)
        for (id, kind, provider, folder, mib) in [
            ("qwen4", ModelKind.llm, "omlx-qwen4-text", llm, 36000),
            ("breeze", .tts, "breeze-tts-mlx", tts, 10000),
            ("design", .tts, "qwen3-tts-voice-design", design, 11000),
            ("asr", .asr, "qwen3-asr-mlx", asr, 4600)
        ] {
            _ = try await engine.registerModel(modelID: id, kind: kind, providerID: provider, localPath: folder, estimatedPeakMiB: mib)
        }
        let source = root.appendingPathComponent("山间来信.txt")
        try """
        第一章 来信
        清晨，沈青推开窗。沈青说：“小舟，门口有一封信。”
        第二章 回音
        沈青把信放到桌上。沈青说：“明天我们一起出发。”
        """.write(to: source, atomically: true, encoding: .utf8)
        let book = try await engine.openGuidedBook(sourceURL: source, title: "山间来信", llmID: "qwen4", speechID: "breeze", format: .m4a)
        let id = book.projectID
        let initial = try await engine.guidedState(id)
        if initial?.phase == .preparing { _ = try await engine.runGuidedBook(projectID: id) }
        let cast = try await engine.loadCharacters(projectID: id)
        XCTAssertTrue(cast.cards.contains(where: { $0.characterID == "char_narrator" && $0.timbreAnchor != nil }))
        let voices = try await engine.store.listAssets(projectID: id, kind: .voiceAudition)
        let sampled = Set(voices.filter { $0.provenance.modelID == "breeze" && $0.provenance.segmentID != nil }
            .compactMap { $0.provenance.characterID })
        let lines = try await engine.manuscriptAuditionTexts(projectID: id)
        XCTAssertEqual(sampled, Set(lines.keys))
        for card in cast.cards where !lines.keys.contains(card.characterID) {
            let sample = try await engine.auditionAudioURL(forCharacterID: card.characterID, inProjectID: id)
            XCTAssertNil(sample)
        }
        if try await engine.guidedState(id)?.phase == .audition {
            let speech = try await engine.store.listAssets(projectID: id, kind: .segmentWAV)
            XCTAssertTrue(speech.isEmpty)
            try await engine.approveGuidedVoices(projectID: id)
        }
        let reopened = try SonookEngine(workspaceRoot: root)
        _ = try await reopened.runGuidedBook(projectID: id)
        let finished = try await reopened.guidedState(id)
        XCTAssertEqual(finished?.phase, .complete)
        XCTAssertEqual(finished?.completedChapterIDs.count, 2)
        for chapter in try await reopened.listChapters(projectID: id) where chapter.chapterNumber > 0 {
            let result = try await reopened.loadReaderChapter(projectID: id, chapterID: chapter.chapterID)
            XCTAssertNotNil(result.audioFilePath)
        }
    }

    func testLateCharacterJoinsAfterFirstThreeExports() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let workspace = env["SONOOK_GUIDED_CAST_WINDOW_TEST_WORKSPACE"] else {
            throw XCTSkip("Requires a test library with the Mac default models registered")
        }
        let fixture = URL(fileURLWithPath: workspace)
        let models = try await SonookEngine(workspaceRoot: fixture).listModels()
        let root = fixture.appendingPathComponent(UUID().uuidString)
        let engine = try SonookEngine(workspaceRoot: root)
        for model in models { try await engine.store.upsertModel(model) }
        let manuscript = root.appendingPathComponent("山脚书屋.txt")
        try """
        第一章 开门
        晨光落在木门上，苏禾拉开门闩。苏禾说：“今天应该是个晴天。”
        第二章 午后
        阳光穿过竹帘。苏禾说：“把这本书放在窗边吧。”
        第三章 风声
        风吹动柜台上的纸。苏禾说：“傍晚记得把窗关好。”
        第四章 来客
        远方的邮差林舟第一次走进书屋。林舟说：“苏禾，你的包裹到了。”
        """.write(to: manuscript, atomically: true, encoding: .utf8)
        let book = try await engine.openGuidedBook(sourceURL: manuscript, title: "山脚书屋",
            llmID: "Qwen4-35B-A3B-oQ4e-mtp", speechID: "Breeze-TTS-2-mlx-8bit", format: .m4a)
        let id = book.projectID
        _ = try await engine.runGuidedBook(projectID: id)
        let initialScripts = try await engine.store.listScripts(projectID: id)
        XCTAssertEqual(initialScripts.count, 3)
        let initialCast = try await engine.loadCharacters(projectID: id)
        XCTAssertNil(initialCast.resolveCharacter(namedOrAliased: "林舟"))
        try await engine.approveGuidedVoices(projectID: id)
        _ = try await engine.runGuidedBook(projectID: id, onChapterReady: { chapter in
            do {
                let cast = try await engine.loadCharacters(projectID: id)
                let reader = try await engine.loadReaderChapter(projectID: id, chapterID: chapter.chapterID)
                XCTAssertNotNil(reader.audioFilePath)
                if chapter.chapterNumber <= 3 {
                    XCTAssertNil(cast.resolveCharacter(namedOrAliased: "林舟"))
                } else {
                    let late = try XCTUnwrap(cast.resolveCharacter(namedOrAliased: "林舟"))
                    let sample = try await engine.auditionAudioURL(forCharacterID: late.characterID, inProjectID: id)
                    XCTAssertNotNil(sample)
                }
            } catch { XCTFail(error.localizedDescription) }
        })
        let state = try await engine.guidedState(id)
        XCTAssertEqual(state?.phase, .complete)
        XCTAssertEqual(state?.completedChapterIDs.count, 4)
    }
}

extension GuidedAudiobookTests {
    func testDubbingTableAndLegacyJobDecoding() throws {
        let span = try SourceSpan(start: 0, endExclusive: 3)
        var line = ScriptSegment(segmentID: "one", chapterID: "c", sourceDocumentRevision: "r",
            sourceSpan: span, sourceText: "雨", spokenText: "雨", speakerID: "cast", voiceProfileRevision: "v", scriptRevision: 1)
        let expected: [DubbingMode: [DubbingEngine]] = [
            .smart: [.vox, .breeze, .vox], .quality: [.breeze, .breeze, .breeze],
            .balanced: [.breeze, .breeze, .vox], .speed: [.vox, .vox, .vox]
        ]
        for mode in DubbingMode.allCases {
            line.speakerID = "cast"
            line.direction.dubbingEngine = .vox
            let ordinary = mode.engine(for: line)
            line.direction.dubbingEngine = .breeze
            let emotional = mode.engine(for: line)
            line.speakerID = "char_narrator"
            XCTAssertEqual([ordinary, emotional, mode.engine(for: line)], expected[mode])
        }
        let old = AudiobookMLXJobConfig(chapterIDs: ["c"], chapterNumbersByID: ["c":1],
            auditionTTSModelID: "design", mainTTSModelID: "main", asrModelID: "asr")
        let restored = try JSONDecoder().decode(AudiobookMLXJobConfig.self, from: JSONEncoder().encode(old))
        XCTAssertNil(restored.dubbingMode)
        XCTAssertEqual(restored.speechModelID(for: line), "main")
    }

    func testLocalDubbingPresetsRecordAndResumeUsingBreezeReferences() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["SONOOK_DUBBING_TEST_WORKSPACE"], let llm = env["SONOOK_TEST_QWEN4"],
              let breeze = env["SONOOK_TEST_BREEZE"], let vox = env["SONOOK_TEST_VOX"],
              let asr = env["SONOOK_TEST_ASR"] else { throw XCTSkip("Requires local dubbing checkpoints") }
        let root = URL(fileURLWithPath: path)
        let engine = try SonookEngine(workspaceRoot: root)
        for (id, kind, provider, folder, mib) in [
            ("qwen4", ModelKind.llm, "omlx-qwen4-text", llm, 36000),
            ("breeze", .tts, "breeze-tts-mlx", breeze, 10000), ("vox", .tts, "voxcpm2-mlx", vox, 11000),
            ("asr", .asr, "qwen3-asr-mlx", asr, 4600)
        ] {
            _ = try await engine.registerModel(modelID: id, kind: kind, providerID: provider, localPath: folder, estimatedPeakMiB: mib)
        }
        let source = root.appendingPathComponent("雨夜.txt")
        try """
        第一章 雨夜
        沈青推开门说：“茶还热着，你先坐下。”
        沈青捏着那封信，眼泪掉下来。她喉头哽住，哭着问：“他真的……再也回不来了吗？”
        """.write(to: source, atomically: true, encoding: .utf8)
        for mode in DubbingMode.allCases {
            let book = try await engine.openGuidedBook(sourceURL: source, title: "雨夜-" + mode.rawValue, llmID: "qwen4", dubbingMode: mode, format: .m4a)
            let id = book.projectID
            if book.options.guidedProduction?.phase == .preparing { _ = try await engine.runGuidedBook(projectID: id) }
            let cast = try await engine.loadCharacters(projectID: id)
            let scripts = try await engine.listScripts(projectID: id)
            let lines = scripts.flatMap(\.segments)
            let namedSpeaker = try XCTUnwrap(cast.resolveCharacter(namedOrAliased: "沈青"))
            let dialogue = lines.filter { $0.sourceText.contains("“") }
            XCTAssertEqual(dialogue.count, 2)
            XCTAssertTrue(dialogue.allSatisfy { $0.speakerID == namedSpeaker.characterID })
            for speaker in Set(lines.map(\.speakerID)) {
                XCTAssertEqual(cast.cards.first(where: { $0.characterID == speaker })?.timbreAnchor?.generatorModelID, "breeze")
            }
            if mode == .smart {
                let ordinary = try XCTUnwrap(dialogue.first { $0.sourceText.contains("茶还热着") })
                let tearful = try XCTUnwrap(dialogue.first { $0.sourceText.contains("再也回不来了") })
                XCTAssertEqual(ordinary.direction.dubbingEngine, .vox)
                XCTAssertEqual(tearful.direction.dubbingEngine, .breeze)
            }
            if try await engine.guidedState(id)?.phase == .audition { try await engine.approveGuidedVoices(projectID: id) }
            let resumed = try SonookEngine(workspaceRoot: root)
            _ = try await resumed.runGuidedBook(projectID: id)
            let state = try await resumed.guidedState(id)
            XCTAssertEqual(state?.dubbingMode, mode)
            XCTAssertEqual(state?.phase, .complete)
            let recorded = try await resumed.listScripts(projectID: id)
            for doc in recorded {
                for seg in doc.segments {
                    let audioID = try XCTUnwrap(seg.audioArtifactID)
                    let asset = try await resumed.store.asset(id: audioID)
                    XCTAssertEqual(asset?.provenance.modelID, mode.engine(for: seg).rawValue)
                }
                let reader = try await resumed.loadReaderChapter(projectID: id, chapterID: doc.chapterID)
                XCTAssertNotNil(reader.audioFilePath)
            }
        }
    }
}
