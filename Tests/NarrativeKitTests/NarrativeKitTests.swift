import AudioCore
import Foundation
import NarrativeKit
import Testing

actor RecordingLLM: LLMProvider {
    let capabilities = LLMCapabilities(parameters: ["temperature": .anyValue, "seed": .anyValue, "enable_thinking": .anyValue,
                                                     "max_tokens": .anyValue, "system_prompt": .anyValue])
    private(set) var isLoaded = true
    private(set) var requests = [(prompt: String, parameters: [String: String])]()
    let profile: String
    let attribution: String
    var subsequentAttributions: [String]
    private var attributionCount = 0

    init(_ profile: String, attribution: String = #"{"attributions":[]}"#, subsequent: [String] = []) {
        self.profile = profile
        self.attribution = attribution
        self.subsequentAttributions = subsequent
    }

    func load() { isLoaded = true }
    func unload() { isLoaded = false }
    func generateAccepted(prompt: String, parameters: AcceptedParameters) -> LLMResponse {
        requests.append((prompt, parameters.values))
        let json: String
        if prompt.contains("coreference_notes") { json = profile }
        else {
            json = subsequentAttributions.indices.contains(attributionCount - 1) ? subsequentAttributions[attributionCount - 1] : attribution
            attributionCount += 1
        }
        let fence = String(repeating: "`", count: 3)
        return .init(text: "结果\n\(fence)json\n\(json)\n\(fence)", metrics: .init(providerID: "test", modelID: "fake",
                                                                                modelRevision: "1", inferenceDurationMs: 1))
    }
}

private let roster = CharacterVoiceCatalog(projectID: "p", cards: [NarrativeAnalyzer.defaultNarratorCard(),
    .init(characterID: "a", canonicalName: "张三", aliases: ["三哥"]),
    .init(characterID: "b", canonicalName: "李四"), .init(characterID: "c", canonicalName: "小叶")])

private func validate(_ lines: [(String, Bool, String?, Double)]) -> [NarrativeUnitAttribution] {
    let units = lines.enumerated().map { i, line in
        NarrativeUnitInput(index: i, segmentID: "s\(i)", sourceText: line.0, spokenText: line.0, isQuotedDialogue: line.1)
    }
    let predictions = lines.enumerated().compactMap { i, line -> NarrativeUnitAttribution? in
        guard let speaker = line.2 else { return nil }
        return .init(index: i, speakerID: speaker, emotion: "", styleInstruction: "", pauseAfterMs: 300, confidence: line.3, evidence: ["原始依据"])
    }
    return DialogueAttributionValidator.validate(units: units, attributions: predictions, catalog: roster)
}

@Test func vocativeExclusionAndAmbiguousAudience() {
    let lines = [("赶路吧。", true, "李四", 0.9), ("哎哎哎张三张三，快点！", true, "张三", 0.95)]
    let two = validate(lines)
    #expect(two[1].speakerID == "b" && two[1].needsReviewReason == nil)
    #expect(two[1].evidence == ["原始依据", "[validator:vocative_exclusion]"])
    let three = validate(lines + [("三哥、李四，等等！", true, "三哥", 0.95), ("我在桥头。", true, "小叶", 0.92)])
    #expect(three[1].speakerID == "a" && three[1].needsReviewReason == "vocative_speaker_conflict")
    #expect(three[2].needsReviewReason == "vocative_speaker_conflict")
    let mention = validate([("张三说过，明天开门。", true, "张三", 0.95)])
    #expect(mention[0].needsReviewReason == nil)
}

@Test func alternatingRepliesStopAtNarrationOrThirdSpeaker() {
    let four = [("明天出发？",true,"张三",0.95), ("好。",true,"李四",0.95),
                ("那就一起走？",true,"李四",0.95), ("当然。",true,"张三",0.95)]
    let result = validate(four)
    #expect(result.map(\.speakerID) == ["a","b","a","b"])
    #expect(result.suffix(2).allSatisfy { $0.evidence.contains("[validator:alternating_turn]") })
    let three = validate(four + [("我也来。",true,"小叶",0.95),("好，带上我。",true,"小叶",0.95)])
    #expect(three.map(\.speakerID) == ["a","b","a","b","c","c"])
    for narration in ["李四又道：", "李四接着说：", "李四补充道：", "李四举起手。"] {
        let result = validate(four + [(narration,false,"李四",0.9),("不，我改主意了。",true,"李四",0.9)])
        #expect(result.suffix(2).map(\.speakerID) == ["char_narrator","b"])
        #expect(result.last?.evidence == ["原始依据"])
    }
    // Direct vocative call in turn 0 followed by unattributed rebuttal + apology + refusal chains cleanly across 2 speakers.
    let vocativeChain = validate([
        ("哎哎哎张三张三，快拉我一把！", true, "李四", 0.95),
        ("拉你有什么用？一上去就倒。", true, "李四", 0.95),
        ("我的我的……下回换我掩护你！", true, "张三", 0.95),
        ("别别别……还是找别人吧。", true, "李四", 0.95)
    ])
    #expect(vocativeChain.map(\.speakerID) == ["b", "a", "b", "a"])
    #expect(vocativeChain.dropFirst().allSatisfy { $0.evidence.contains("[validator:alternating_turn]") })
}

@Test func unresolvedAndUncertainRemainReviewable() {
    let result = validate([("屋外雨声。", false,nil,0), ("是谁？",true,nil,0), ("是谁？",true,"路人",1),
                           ("是谁？",true,"旁白",1), ("是谁？",true,"char_narrator",1), ("我来。",true,"李四",0.59)])
    #expect(result[0].speakerID == "char_narrator" && result[0].needsReviewReason == nil)
    #expect(result[1...4].allSatisfy { $0.needsReviewReason == "unresolved_dialogue_speaker" && $0.confidence <= 0.45 })
    #expect(result[5].needsReviewReason == "low_confidence_attribution")
}

@Test func deterministicRequestsBatchesAndReviewCounts() async throws {
    let units = (0..<26).map {
        NarrativeUnitInput(index: $0, segmentID: "s\($0)", sourceText: "原文\($0)号", spokenText: "话",
                           isQuotedDialogue: [4, 6, 9, 10, 19, 20, 21].contains($0))
    }
    // The fake returns the same indices for both batches, including out-of-batch rows.
    let fake = RecordingLLM(#"{"coreference_notes":"","characters":[{"canonical_name":"阿七","voice_design_prompt":"清朗"}]}"#,
                            attribution: """
                                {"attributions":[{"index":4,"speaker":"阿七","confidence":1},{"index":6,"speaker":"阿七","confidence":1},
                                {"index":9,"speaker":"阿七","confidence":1},{"index":10,"speaker":"阿七","confidence":0.96},
                                {"index":19,"speaker":"阿七","confidence":1},{"index":20,"speaker":"阿七","confidence":0.3},
                                {"index":7,"speaker":"阿七","style_instruction":"错误旁白"},{"index":99,"speaker":"阿七"}]}
                                """)
    func analyze() async throws -> NarrativeChapterOutput {
        try await NarrativeAnalyzer.analyzeChapter(projectID: "p", chapterNumber: 1, chapterText: "原文", units: units,
                                                  existingCatalog: nil, llmProvider: fake, seed: 721)
    }
    let first = try await analyze()
    let second = try await analyze()
    #expect(second.catalog == first.catalog && second.attributions == first.attributions)
    #expect(second.proposedStagesByCharacterID == first.proposedStagesByCharacterID)
    #expect(second.autoAttributedCount == first.autoAttributedCount && second.needsReviewCount == first.needsReviewCount)
    #expect(second.chapterMemory?.summary == first.chapterMemory?.summary)
    #expect(first.autoAttributedCount == 24 && first.needsReviewCount == 2)
    #expect(first.attributions[20].needsReviewReason == "low_confidence_attribution")
    #expect(first.attributions[21].needsReviewReason == "unresolved_dialogue_speaker")
    #expect(first.attributions.map(\.index) == units.map(\.index))
    for unit in units where !unit.isQuotedDialogue {
        #expect(first.attributions[unit.index] == .init(index: unit.index, speakerID: "char_narrator", emotion: "calm",
                                                         styleInstruction: "平稳克制", pauseAfterMs: 360, confidence: 1,
                                                         evidence: ["[deterministic:narration]"]))
    }
    let requests = await fake.requests
    try #require(requests.count == 6)
    #expect(requests.allSatisfy { $0.parameters["temperature"] == "0.0" && $0.parameters["seed"] == "721" && $0.parameters["enable_thinking"] == "false" })
    let firstBatch = requests[1].prompt
    #expect(firstBatch.contains("本批仅需输出以下 [对白] 编号（共 4 条）：4,6,9,10"))
    #expect(firstBatch.contains("上文衔接参考（无需输出）：\n[1] 原文1号\n[2] 原文2号\n[3] 原文3号"))
    #expect(firstBatch.contains("[4] [对白·需输出] 原文4号\n[5] [旁白·仅上下文] 原文5号\n[6] [对白·需输出] 原文6号"))
    #expect(firstBatch.contains("下文衔接参考（无需输出）：\n[11] 原文11号\n[12] 原文12号\n[13] 原文13号"))
    #expect(!firstBatch.contains("原文0号") && !firstBatch.contains("原文14号"))
    let secondBatch = requests[2].prompt
    #expect(secondBatch.contains("本批仅需输出以下 [对白] 编号（共 3 条）：19,20,21"))
    #expect(secondBatch.contains("原文16号") && !secondBatch.contains("原文15号"))
    #expect(secondBatch.contains("原文24号") && !secondBatch.contains("原文25号"))

    // Verify pure-narration chapters skip LLM attribution batches entirely (1 profile call only).
    let narrationOnlyUnits = (0..<12).map {
        NarrativeUnitInput(index: $0, segmentID: "n\($0)", sourceText: "叙述\($0)", spokenText: "叙述\($0)", isQuotedDialogue: false)
    }
    let narrFake = RecordingLLM(#"{"coreference_notes":"","characters":[]}"#)
    let narrOut = try await NarrativeAnalyzer.analyzeChapter(projectID: "p", chapterNumber: 1, chapterText: "叙述", units: narrationOnlyUnits,
                                                             existingCatalog: nil, llmProvider: narrFake, seed: 42)
    #expect(await narrFake.requests.count == 1)
    #expect(narrOut.autoAttributedCount == 12 && narrOut.needsReviewCount == 0)
    #expect(narrOut.attributions.allSatisfy { $0.speakerID == "char_narrator" })
}

@Test func adaptiveDialogueWindowsRespectLimitsAndAlwaysIncludeAnOversizedDialogue() async throws {
    let cases: [(positions: [Int], lengths: [Int: Int], targets: [[Int]])] = [
        (Array(0..<13), [:], [Array(0..<12), [12]]),
        ([0, 31, 32], [:], [[0, 31], [32]]),
        ([0, 1, 2, 11, 20], [:], [[0, 1, 2, 11], [20]]), // Eight narration units before and after turn four.
        ([0, 1, 2, 3, 11, 19], [:], [[0, 1, 2, 3, 11, 19]]), // Seven-unit gaps do not accumulate.
        ([0, 2, 3], [1: 1798], [[0, 2], [3]]),
        ([0, 1, 2], [1: 1801], [[0], [1], [2]])
    ]
    for example in cases {
        let last = try #require(example.positions.last)
        let units = (0...last).map { pos in
            let text = String(repeating: "字", count: example.lengths[pos] ?? 1)
            return NarrativeUnitInput(index: 100 + pos, segmentID: "s\(pos)", sourceText: text, spokenText: text,
                                      isQuotedDialogue: example.positions.contains(pos))
        }
        let fake = RecordingLLM(#"{"characters":[]}"#)
        _ = try await NarrativeAnalyzer.analyzeChapter(projectID: "p", chapterNumber: 1, chapterText: "测试",
                                                      units: units, existingCatalog: nil, llmProvider: fake)
        let prompts = await fake.requests.dropFirst().map(\.prompt)
        #expect(prompts.count == example.targets.count)
        for (prompt, positions) in zip(prompts, example.targets) {
            let indices = positions.map { String(100 + $0) }.joined(separator: ",")
            #expect(prompt.components(separatedBy: "\n").contains("本批仅需输出以下 [对白] 编号（共 \(positions.count) 条）：\(indices)"))
        }
    }
}

@Test func stagesAreGroundedInCurrentChapterAndLeaveLockedAnchorIntact() async throws {
    let first = RecordingLLM(#"{"characters":[{"canonical_name":"阿七","aliases":["小七"],"voice_design_prompt":"清朗"}]}"#)
    let chapter1 = try await NarrativeAnalyzer.analyzeChapter(projectID: "p", chapterNumber: 1, chapterText: "阿七走来。", units: [],
                                                              existingCatalog: nil, llmProvider: first)
    var hero = try #require(chapter1.catalog.resolveCharacter(namedOrAliased: "阿七"))
    #expect(hero.locked)
    let anchor = VoiceTimbreAnchor(anchorID: "lock", assetID: "wav", fileSHA256: "digest", generatorProviderID: "local",
                                  generatorModelID: "fake", designPrompt: "清朗", auditionText: "早。", sampleRate: 24000, createdAtISO8601: "t")
    hero.timbreAnchor = anchor
    let initial = VoiceDeliveryStage(stageID: "first", effectiveFromChapter: 1, stageLabel: "初出茅庐", deliveryBaseline: "轻快")
    hero.deliveryStages = [initial, .init(stageID: "future", effectiveFromChapter: 8, stageLabel: "远期秘密", deliveryBaseline: "未来基调")]
    let locked = try chapter1.catalog.merging(incomingCards: [hero])
    let fake = RecordingLLM("""
        {"characters":[{"canonical_name":"小七","voice_design_prompt":"新音色"}],
        "delivery_stage_changes":[{"character_name":"阿七","stage_label":"沉稳","delivery_baseline":"从容克制",
        "speaking_rate":0.96,"reason":"久经风霜","evidence_excerpt":"十年后，他成了船长。"}]}
        """)
    let chapter2 = try await NarrativeAnalyzer.analyzeChapter(projectID: "p", chapterNumber: 2, chapterText: "十年后，他成了船长。",
                                                              units: [], existingCatalog: locked, llmProvider: fake)
    let card = try #require(chapter2.catalog.resolveCharacter(namedOrAliased: "小七"))
    #expect(card.revision == locked.resolveCharacter(namedOrAliased: "阿七")?.revision)
    #expect(card.timbreAnchor == anchor && card.voiceDesignPrompt == "清朗" && card.activeDeliveryStage(forChapter: 1) == initial)
    let stage = try #require(card.activeDeliveryStage(forChapter: 2))
    #expect(stage.stageID == hero.characterID + "_ch0002" && stage.effectiveFromChapter == 2 && stage.speakingRate == 0.96)
    #expect(chapter2.proposedStagesByCharacterID[hero.characterID] == [stage])
    #expect(card.activeDeliveryStage(forChapter: 8)?.stageID == "future")
    let request = try #require(await fake.requests.first)
    #expect(request.prompt.contains("初出茅庐") && !request.prompt.contains("远期秘密") && !request.prompt.contains("未来基调"))
}

@Test func omittedActiveProfilesKeepLockedVoicesAndUseLastKnownStatusOrPersona() async throws {
    let anchor = VoiceTimbreAnchor(anchorID: "anchor", assetID: "voice", fileSHA256: "digest", generatorProviderID: "local",
                                  generatorModelID: "fake", designPrompt: "清朗", auditionText: "早。", sampleRate: 24000, createdAtISO8601: "t")
    let hero = CharacterVoiceCard(characterID: "a", canonicalName: "阿七",
                                  aliases: ["七哥", "七郎", "小七", "阿齐", "齐哥", "第六别名"],
                                  personaSummary: "守渡口的船工", voiceDesignPrompt: "清朗", timbreAnchor: anchor, locked: true)
    let guest = CharacterVoiceCard(characterID: "b", canonicalName: "阿九", personaSummary: "进京的旅人", locked: true)
    let catalog = CharacterVoiceCatalog(projectID: "p", cards: [NarrativeAnalyzer.defaultNarratorCard(), hero, guest])
    let previous = ChapterMemoryRecord(projectID: "p", chapterID: "ch1", chapterNumber: 1, sourceDocumentRevision: "r",
                                       summary: "渡口停航。", activeCharacterIDs: ["a"], characterStates: [
                                        .init(characterID: "a", canonicalName: "阿七", statusSummary: "在渡口等水退", lastSeenChapter: 1)
                                       ], createdAtISO8601: "t")
    let fake = RecordingLLM(#"{"characters":[]}"#, attribution: """
        {"attributions":[{"index":0,"speaker":"阿七","confidence":1},{"index":1,"speaker":"阿九","confidence":1}]}
        """)
    let units = ["“还要等。”", "“我等。”"].enumerated().map { i, line in
        NarrativeUnitInput(index: i, segmentID: "s\(i)", sourceText: line, spokenText: line, isQuotedDialogue: true)
    }
    let output = try await NarrativeAnalyzer.analyzeChapter(projectID: "p", chapterNumber: 2, chapterText: "阿七与阿九在渡口交谈。",
                                                            units: units, existingCatalog: catalog, llmProvider: fake, priorMemories: [previous])
    #expect(output.catalog == catalog)
    let states = try #require(output.chapterMemory?.characterStates)
    #expect(states.map(\.characterID) == ["a", "b"] && states.allSatisfy { $0.lastSeenChapter == 2 })
    #expect(states.map(\.statusSummary) == ["在渡口等水退", guest.personaSummary])
    let requests = await fake.requests
    try #require(requests.count == 2)
    for request in requests {
        #expect(request.prompt.contains("齐哥") && !request.prompt.contains("第六别名"))
    }
}

actor RetryingLLM: LLMProvider {
    let capabilities: LLMCapabilities
    private(set) var isLoaded = true
    private(set) var maxTokensSeen = [String]()
    private(set) var temperaturesSeen = [String]()
    private(set) var seedsSeen = [String?]()
    private(set) var repetitionPenaltiesSeen = [String?]()
    private var profileAttempts = 0
    private var attributionAttempts = 0
    private let profileFailures: Int

    init(profileFailures: Int = 1, supportsRepetitionPenalty: Bool = false) {
        self.profileFailures = profileFailures
        if supportsRepetitionPenalty {
            self.capabilities = LLMCapabilities(parameters: [
                "temperature": .anyValue, "seed": .anyValue, "enable_thinking": .anyValue,
                "max_tokens": .anyValue, "system_prompt": .anyValue, "repetition_penalty": .anyValue
            ])
        } else {
            self.capabilities = LLMCapabilities(parameters: [
                "temperature": .anyValue, "seed": .anyValue, "enable_thinking": .anyValue,
                "max_tokens": .anyValue, "system_prompt": .anyValue
            ])
        }
    }

    func load() { isLoaded = true }
    func unload() { isLoaded = false }
    func generateAccepted(prompt: String, parameters: AcceptedParameters) -> LLMResponse {
        maxTokensSeen.append(parameters.values["max_tokens"] ?? "")
        temperaturesSeen.append(parameters.values["temperature"] ?? "")
        seedsSeen.append(parameters.values["seed"])
        repetitionPenaltiesSeen.append(parameters.values["repetition_penalty"])
        if prompt.contains("coreference_notes") {
            profileAttempts += 1
            if profileAttempts <= profileFailures {
                // Truncated JSON with an inner object closed but outer object unclosed
                return .init(text: #"{"coreference_notes":"长文","characters":[{"canonical_name":"阿七","voice_design_prompt":"温润"},{"canonical_name":"阿九""#,
                             metrics: .init(providerID: "test", modelID: "fake", modelRevision: "1", inferenceDurationMs: 1))
            }
            return .init(text: #"{"coreference_notes":"ok","characters":[{"canonical_name":"阿七","voice_design_prompt":"温润"}]} 附加说明{忽略}"#,
                         metrics: .init(providerID: "test", modelID: "fake", modelRevision: "1", inferenceDurationMs: 1))
        }
        attributionAttempts += 1
        if attributionAttempts == 1 {
            return .init(text: #"{"attributions":[{"index":0,"speaker":"阿七""#,
                         metrics: .init(providerID: "test", modelID: "fake", modelRevision: "1", inferenceDurationMs: 1))
        }
        return .init(text: #"{"attributions":[{"index":0,"speaker":"阿七","confidence":0.95,"evidence":"开篇说话"}]} 尾注{x}"#,
                     metrics: .init(providerID: "test", modelID: "fake", modelRevision: "1", inferenceDurationMs: 1))
    }
}

@Test func truncatedProfileAndAttributionJSONRetryWithExpandedTokenBudgetAndBalancedDecode() async throws {
    let units = [NarrativeUnitInput(index: 0, segmentID: "s0", sourceText: "“喝茶。”", spokenText: "喝茶。", isQuotedDialogue: true)]
    let fake = RetryingLLM()
    let output = try await NarrativeAnalyzer.analyzeChapter(
        projectID: "p", chapterNumber: 1, chapterText: "“喝茶。”", units: units,
        existingCatalog: nil, llmProvider: fake, seed: 42
    )
    #expect(output.catalog.resolveCharacter(namedOrAliased: "阿七") != nil)
    #expect(output.autoAttributedCount == 1 && output.needsReviewCount == 0)
    #expect(await fake.maxTokensSeen == ["3072", "4096", "1600", "2600"])
    #expect(await fake.temperaturesSeen == ["0.0", "0.25", "0.0", "0.2"])
    #expect(await fake.repetitionPenaltiesSeen == [nil, nil, nil, nil])

    let compactFallback = RetryingLLM(profileFailures: 2, supportsRepetitionPenalty: true)
    let output2 = try await NarrativeAnalyzer.analyzeChapter(
        projectID: "p", chapterNumber: 1, chapterText: "“喝茶。”", units: units,
        existingCatalog: nil, llmProvider: compactFallback, seed: 42
    )
    #expect(output2.catalog.resolveCharacter(namedOrAliased: "阿七") != nil)
    #expect(await compactFallback.maxTokensSeen == ["3072", "4096", "3072", "1600", "2600"])
    #expect(await compactFallback.temperaturesSeen == ["0.0", "0.25", "0.35", "0.0", "0.2"])
    #expect(await compactFallback.seedsSeen == ["42", "43", "44", "42", "43"])
    #expect(await compactFallback.repetitionPenaltiesSeen == [nil, "1.15", "1.2", nil, "1.12"])
}

@Test func aliasSanitizerPreventsSpeciesAndPairedCharacterConflation() async throws {
    let fake = RecordingLLM(
        """
        {
          "coreference_notes": "测试别名边界",
          "characters": [
            {
              "canonical_name": "阿炭",
              "aliases": ["三花老猫", "猫爷（自称）", "小长虫", "小青蛇", "三花老猫、小长虫", "前辈（尊称）", "高人", "隐世真三境凝煞大能", "顾清明"],
              "persona_summary": "开了灵智的三花老猫",
              "voice_design_prompt": "慵懒中带傲气的男声"
            },
            {
              "canonical_name": "青面鬼差",
              "aliases": ["铁链鬼差", "白面鬼差", "白面"],
              "persona_summary": "手持铁链的青面鬼差",
              "voice_design_prompt": "低沉阴冷男声"
            },
            {"canonical_name":" 顾清明 ","aliases":["阿炭"]}
          ]
        }
        """,
        attribution: #"{"attributions":[{"index":0,"speaker":"阿炭","confidence":0.95,"evidence":"猫说话"}]}"#
    )
    let units = [NarrativeUnitInput(index: 0, segmentID: "s0", sourceText: "“外头那条小长虫又来了。”", spokenText: "外头那条小长虫又来了。", isQuotedDialogue: true)]
    let out = try await NarrativeAnalyzer.analyzeChapter(
        projectID: "p_alias", chapterNumber: 1, chapterText: "三花老猫阿炭道：“外头那条小长虫又来了。”",
        units: units, existingCatalog: nil, llmProvider: fake, seed: 42
    )
    let cat = try #require(out.catalog.resolveCharacter(namedOrAliased: "阿炭"))
    #expect(cat.aliases.contains("三花老猫"))
    #expect(cat.aliases.contains("猫爷"))
    #expect(!cat.aliases.contains("小长虫"))
    #expect(!cat.aliases.contains("小青蛇"))
    #expect(!cat.aliases.contains("三花老猫、小长虫"))
    #expect(cat.aliases == ["三花老猫", "猫爷"])
    let peer = try #require(out.catalog.resolveCharacter(namedOrAliased: "顾清明"))
    #expect(peer.characterID != cat.characterID && peer.aliases.isEmpty)

    let bailiff = try #require(out.catalog.resolveCharacter(namedOrAliased: "青面鬼差"))
    #expect(bailiff.aliases.contains("铁链鬼差"))
    #expect(!bailiff.aliases.contains("白面鬼差"))
    #expect(!bailiff.aliases.contains("白面"))
}

@Test func aliasCapacityCountsOnlyNewNamesOnTheMatchedCard() async throws {
    let aliases = ["小顾", "顾兄", "阿明", "小明", "明哥", "顾郎", "明叔"]
    let existing = CharacterVoiceCatalog(projectID: "p", cards: [
        NarrativeAnalyzer.defaultNarratorCard(), .init(characterID: "a", canonicalName: "顾清明", aliases: aliases)
    ])
    let fake = RecordingLLM("""
        {"characters":[{"canonical_name":"顾清明","aliases":["顾兄","高人","明叔","清明哥","明公"]},
        {"canonical_name":"阿炭","aliases":["一花","二花","三花","四花","五花","六花","七花","八花","九花"]}]}
        """)
    let first = try await NarrativeAnalyzer.analyzeChapter(projectID: "p", chapterNumber: 1, chapterText: "顾清明与阿炭。",
                                                           units: [], existingCatalog: existing, llmProvider: fake)
    #expect(first.catalog.resolveCharacter(namedOrAliased: "顾清明")?.aliases == aliases + ["清明哥"])
    #expect(first.catalog.resolveCharacter(namedOrAliased: "阿炭")?.aliases == ["一花","二花","三花","四花","五花","六花","七花","八花"])

    let reveal = RecordingLLM(#"{"characters":[{"canonical_name":"顾长生","aliases":["顾兄","长生哥"]}]}"#)
    let second = try await NarrativeAnalyzer.analyzeChapter(projectID: "p", chapterNumber: 2, chapterText: "顾长生。",
                                                            units: [], existingCatalog: existing, llmProvider: reveal)
    #expect(second.catalog.resolveCharacter(namedOrAliased: "顾长生")?.aliases == aliases + ["顾长生"])
    let full = try await NarrativeAnalyzer.analyzeChapter(projectID: "p", chapterNumber: 2, chapterText: "顾长生。",
                                                          units: [], existingCatalog: first.catalog, llmProvider: reveal)
    #expect(full.catalog == first.catalog)
}

actor AlwaysBrokenProfileLLM: LLMProvider {
    let capabilities = LLMCapabilities(parameters: [
        "temperature": .anyValue, "seed": .anyValue, "enable_thinking": .anyValue,
        "max_tokens": .anyValue, "system_prompt": .anyValue, "repetition_penalty": .anyValue
    ])
    private(set) var isLoaded = true
    let profileReply: String
    let attributionReply: String

    init(profileReply: String, attributionReply: String) {
        self.profileReply = profileReply
        self.attributionReply = attributionReply
    }

    func load() { isLoaded = true }
    func unload() { isLoaded = false }
    func generateAccepted(prompt: String, parameters: AcceptedParameters) -> LLMResponse {
        let reply = prompt.contains("coreference_notes") ? profileReply : attributionReply
        return .init(text: reply, metrics: .init(providerID: "test", modelID: "fake", modelRevision: "1", inferenceDurationMs: 1))
    }
}

@Test func profileExtractionSalvagesTruncatedJSONAndFallsBackGracefully() async throws {
    let units = [
        NarrativeUnitInput(index: 0, segmentID: "s0", sourceText: "“还不退下！”", spokenText: "还不退下！", isQuotedDialogue: true)
    ]

    // 1. All 3 attempts truncated -> salvages complete character object before truncation instead of aborting chapter.
    let truncatedLLM = AlwaysBrokenProfileLLM(
        profileReply: #"{"coreference_notes":"长章","chapter_summary":"恶蛟破井","characters":[{"canonical_name":"玄鳞","voice_design_prompt":"低沉威严"},{"canonical_name":"残缺"#,
        attributionReply: #"{"attributions":[{"index":0,"speaker":"玄鳞","confidence":0.92,"evidence":"玄鳞怒吼"}]}"#
    )
    let salvagedOut = try await NarrativeAnalyzer.analyzeChapter(
        projectID: "p_salvage", chapterNumber: 13, chapterText: "玄鳞怒吼：“还不退下！”",
        units: units, existingCatalog: nil, llmProvider: truncatedLLM, seed: 42
    )
    #expect(salvagedOut.catalog.resolveCharacter(namedOrAliased: "玄鳞") != nil)
    #expect(salvagedOut.attributions[0].speakerID == salvagedOut.catalog.resolveCharacter(namedOrAliased: "玄鳞")?.characterID)
    #expect(salvagedOut.chapterMemory?.summary == "恶蛟破井")

    // 2. All profile attempts return totally unparseable text -> falls back to existing catalog without throwing.
    let existing = CharacterVoiceCatalog(projectID: "p_fallback", cards: [
        NarrativeAnalyzer.defaultNarratorCard(),
        .init(characterID: "char_001", canonicalName: "顾清明", voiceDesignPrompt: "温润")
    ])
    let garbageLLM = AlwaysBrokenProfileLLM(
        profileReply: "这里没有任何JSON结构，纯文本乱输出",
        attributionReply: #"{"attributions":[{"index":0,"speaker":"顾清明","confidence":0.95,"evidence":"沿用已有角色"}]}"#
    )
    let fallbackOut = try await NarrativeAnalyzer.analyzeChapter(
        projectID: "p_fallback", chapterNumber: 13, chapterText: "顾清明道：“还不退下！”",
        units: units, existingCatalog: existing, llmProvider: garbageLLM, seed: 42
    )
    #expect(fallbackOut.catalog.resolveCharacter(namedOrAliased: "顾清明") != nil)
    #expect(fallbackOut.attributions[0].speakerID == "char_001")

    // 3. Trailing comma & raw newline inside JSON string -> repaired on first try.
    let dirtyJSON = """
    {"coreference_notes":"第一行
    第二行","characters":[{"canonical_name":"周半城","voice_design_prompt":"沧桑",},],}
    """
    let dirtyLLM = RecordingLLM(dirtyJSON, attribution: #"{"attributions":[{"index":0,"speaker":"周半城","confidence":0.9,"evidence":"说话"}]}"#)
    let dirtyOut = try await NarrativeAnalyzer.analyzeChapter(
        projectID: "p_dirty", chapterNumber: 1, chapterText: "周半城道：“还不退下！”",
        units: units, existingCatalog: nil, llmProvider: dirtyLLM, seed: 42
    )
    #expect(dirtyOut.catalog.resolveCharacter(namedOrAliased: "周半城") != nil)
    #expect(await dirtyLLM.requests.count == 2)

    // 4. Conflicting aliases across two existing cards never throw ambiguousCharacter.
    let multiCatalog = CharacterVoiceCatalog(projectID: "p_ambig", cards: [
        NarrativeAnalyzer.defaultNarratorCard(),
        .init(characterID: "char_001", canonicalName: "青面鬼差", aliases: ["青面"]),
        .init(characterID: "char_002", canonicalName: "阴兵", aliases: ["鬼差"])
    ])
    let conflictLLM = RecordingLLM(
        #"{"coreference_notes":"","characters":[{"canonical_name":"黑甲校尉","aliases":["青面","鬼差"],"voice_design_prompt":"冷冽"}]}"#,
        attribution: #"{"attributions":[{"index":0,"speaker":"黑甲校尉","confidence":0.9,"evidence":"出场"}]}"#
    )
    let conflictOut = try await NarrativeAnalyzer.analyzeChapter(
        projectID: "p_ambig", chapterNumber: 2, chapterText: "黑甲校尉道：“还不退下！”",
        units: units, existingCatalog: multiCatalog, llmProvider: conflictLLM, seed: 42
    )
    #expect(conflictOut.catalog.resolveCharacter(namedOrAliased: "黑甲校尉") != nil)
    #expect(NarrativeError.invalidModelJSON.localizedDescription.contains("重试"))
}

@Test func smartDubbingKeepsTheDirectorsChoiceAndRejectsMissingChoices() async throws {
    let unit = NarrativeUnitInput(index: 0, segmentID: "s", sourceText: "“别走。”", spokenText: "别走。", isQuotedDialogue: true)
    let profile = #"{"characters":[{"canonical_name":"阿七","voice_design_prompt":"清朗"}]}"#
    let good = RecordingLLM(profile, attribution: #"{"attributions":[{"index":0,"speaker":"阿七","style_instruction":"气息一断，尾音发颤","tts":"breeze","confidence":0.99}]}"#)
    let analysis = try await NarrativeAnalyzer.analyzeChapter(projectID: "book", chapterNumber: 1, chapterText: "阿七说：“别走。”",
        units: [unit], existingCatalog: nil, llmProvider: good, selectDubbingEngine: true)
    #expect(analysis.attributions.first?.dubbingEngine == .breeze)
    let bad = RecordingLLM(profile, attribution: #"{"attributions":[{"index":0,"speaker":"阿七","style_instruction":"慢下来","confidence":1}]}"#)
    await #expect(throws: NarrativeError.self) {
        try await NarrativeAnalyzer.analyzeChapter(projectID: "book", chapterNumber: 1, chapterText: "阿七说：“别走。”",
            units: [unit], existingCatalog: nil, llmProvider: bad, selectDubbingEngine: true)
    }
}

@Test func smartDubbingRepairsOnlyMissingOrAmbiguousLinesAndSplitsFailedGroups() async throws {
    let units = (0..<3).map { NarrativeUnitInput(index: $0, segmentID: "s\($0)",
        sourceText: "“请进。”", spokenText: "请进。", isQuotedDialogue: true) }
    func row(_ i: Int, _ engine: String) -> String {
        #"{"index":\#(i),"speaker":"阿七","style_instruction":"低声","tts":"\#(engine)","confidence":1}"#
    }
    func payload(_ rows: [String]) -> String { #"{"attributions":[\#(rows.joined(separator: ","))]}"# }
    let llm = RecordingLLM(#"{"characters":[{"canonical_name":"阿七","voice_design_prompt":"清朗"}]}"#,
        attribution: payload([row(0, "breeze"), row(1, "vox"), row(1, "breeze")]),
        subsequent: ["invalid", payload([row(1, "vox")]), payload([row(2, "breeze")])])
    let output = try await NarrativeAnalyzer.analyzeChapter(projectID: "book", chapterNumber: 13,
        chapterText: "阿七说：“请进。”", units: units, existingCatalog: nil, llmProvider: llm, selectDubbingEngine: true)
    #expect(output.attributions.map(\.dubbingEngine) == [.breeze, .vox, .breeze])
    let prompts = await llm.requests.map(\.prompt)
    #expect(prompts.count == 5)
    #expect(prompts[2].contains("（共 2 条）：1,2") && prompts[2].contains("[0] [对白·仅上下文]"))
    #expect(prompts[3].contains("（共 1 条）：1") && prompts[4].contains("（共 1 条）：2"))
}
