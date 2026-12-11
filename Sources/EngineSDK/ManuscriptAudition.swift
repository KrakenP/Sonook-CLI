import AudioCore
import Foundation
import SpeechKit

/// A representative line from the current script, attributed to exactly one voice.
struct ManuscriptAudition: Sendable {
    let segment: ScriptSegment
    let chapterNumber: Int
}

/// Voices heard in the analyzed manuscript. Narration has its own card and is excluded from character counts.
public struct ManuscriptCast: Sendable {
    public let cards: [CharacterVoiceCard]
    public let catalogRevision: Int
    public let chapterCharacterCounts: [String: Int]
    public var characterCount: Int { cards.count - (cards.first?.characterID == "char_narrator" ? 1 : 0) }
    let auditions: [String: ManuscriptAudition]
    public let auditionTexts: [String: String]

    static func select(chapters: [ChapterRecord], scripts: [ScriptDocument],
                       catalog: CharacterVoiceCatalog) -> Self {
        let byChapter = Dictionary(grouping: scripts, by: \.chapterID)
        var choices: [String: ManuscriptAudition] = [:]
        var speakers = Set<String>()
        var chapterCounts: [String: Int] = [:]
        var preferred = Set<String>()
        let knownIDs = Set(catalog.cards.map(\.characterID))
        for chapter in chapters.sorted(by: { $0.chapterNumber < $1.chapterNumber }) {
            guard let script = byChapter[chapter.chapterID]?.first(where: {
                $0.sourceDocumentRevision == chapter.sourceDocumentRevision
            }) else { continue }
            var chapterSpeakers = Set<String>()
            for var line in script.segments {
                let speaker = knownIDs.contains(line.speakerID) ? line.speakerID : catalog.resolveCharacter(namedOrAliased: line.speakerID)?.characterID
                guard let speaker, !(chapterSpeakers.contains(speaker) && preferred.contains(speaker)),
                      !AttributionReviewFlags.hasUnresolvedFlag(in: line.attributionEvidence),
                      speaker == "char_narrator" || !line.attributionEvidence.contains("[deterministic:narration]") else { continue }
                let spoken = line.spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
                if speaker == "char_narrator", !spoken.isEmpty { chapterSpeakers.insert(speaker) }
                guard spoken != chapter.title else { continue }
                if !chapterSpeakers.contains(speaker) {
                    let words = String(spoken.filter { $0.isLetter || $0.isNumber })
                    guard !words.isEmpty, words.wholeMatch(of: soundOnly) == nil else { continue }
                    chapterSpeakers.insert(speaker)
                }
                guard !preferred.contains(speaker), let text = excerpt(in: spoken) else { continue }
                let substantial = text.filter { $0.isLetter || $0.isNumber }.count >= 6
                if choices[speaker] == nil || substantial {
                    line.spokenText = text
                    choices[speaker] = ManuscriptAudition(segment: line, chapterNumber: chapter.chapterNumber)
                }
                if substantial { preferred.insert(speaker) }
            }
            speakers.formUnion(chapterSpeakers)
            chapterSpeakers.remove("char_narrator")
            chapterCounts[chapter.chapterID] = chapterSpeakers.count
        }
        let visible = catalog.cards.filter { speakers.contains($0.characterID) }
        let ordered = visible.filter { $0.characterID == "char_narrator" } + visible.filter { $0.characterID != "char_narrator" }
        return Self(cards: ordered, catalogRevision: catalog.revision, chapterCharacterCounts: chapterCounts,
                    auditions: choices, auditionTexts: choices.mapValues { $0.segment.spokenText })
    }

    // Sound effects do not establish a speaking role. Production still retains the author's text.
    private static var soundOnly: Regex<Substring> {
        #/
        ^(?:
            噼里啪啦|劈里啪啦|稀里哗啦|淅淅沥沥|噼啪|咔嚓|喀嚓|咯吱|吱呀|哗啦|呼啦|刺啦|撕拉|
            窸窣|悉索|扑通|扑腾|轰隆|叮当|叮咚|哐当|咣当|哐啷|咣啷|铿锵|乒乓|滴答|嘀嗒|滴嗒|
            淅沥|噗通|唰啦|咕噜|扑棱|簌簌|汩汩|当当|哇哇|
            [沙唰飒啪砰嘭嘣嗵咚咣哐叮铛铃嘎咔喀嚓吱吖嗡轰隆嗒哒嘀滴哗哧咻呼噗嗤嘶哼嗯唔呃啊呀哦喔噢嘿哈呵嘻哎咳嘤呜啦喵汪乒乓锵啷噜]
        )+$
        /#
    }

    private static func excerpt(in text: String) -> String? {
        var short: String?
        for match in text.matches(of: /[^。！？!?；;\n]+[。！？!?；;]*/) {
            let sentence = match.output.trimmingCharacters(in: .whitespacesAndNewlines)
            let clauses = sentence.count <= 80 ? [sentence] :
                sentence.matches(of: /[^，,：:]+[，,：:]*/).map { String($0.output) }
            for clause in clauses where clause.count <= 80 {
                let fragment = clause.trimmingCharacters(in: .whitespacesAndNewlines)
                let words = String(fragment.filter { $0.isLetter || $0.isNumber })
                guard words.count >= 2, words.wholeMatch(of: soundOnly) == nil else { continue }
                if words.count >= 6 { return fragment }
                if short == nil { short = fragment }
            }
        }
        return short
    }
}

extension SonookEngine {
    public func manuscriptCast(projectID: String) async throws -> ManuscriptCast {
        try await ManuscriptCast.select(chapters: listChapters(projectID: projectID),
            scripts: store.listScripts(projectID: projectID), catalog: loadCharacters(projectID: projectID))
    }

    func manuscriptAuditions(projectID: String) async throws -> [String: ManuscriptAudition] {
        try await manuscriptCast(projectID: projectID).auditions
    }

    /// Eligible original text, including narrator prose. Merely-mentioned characters have no entry.
    public func manuscriptAuditionTexts(projectID: String) async throws -> [String: String] {
        try await manuscriptCast(projectID: projectID).auditionTexts
    }
}
