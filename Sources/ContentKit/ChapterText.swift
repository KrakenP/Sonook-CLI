import AudioCore
import Foundation

struct ChapterText {
    struct Heading {
        var offset: Int
        var endOffset: Int?
        let title: String
        var path: String?
        var volumeNumber: Int?
        var volumeTitle: String?
    }

    private struct LineInfo {
        let offset: Int
        let text: String
        let markdownHeadingLevel: Int?
        let isFrontMatterOnly: Bool
    }

    private struct StructuralMatch {
        let lineIndex: Int
        let offset: Int
        let title: String
        let isVolume: Bool
    }

    let text: String
    let headings: [Heading]
    let skipFrontMatterPreface: Bool

    init(text: String, headings: [Heading], skipFrontMatterPreface: Bool = false) {
        self.text = text
        self.headings = headings
        self.skipFrontMatterPreface = skipFrontMatterPreface
    }

    init(source: String, markdown: Bool) {
        let normalized = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = [String]()
        var lineInfos = [LineInfo]()
        var atxHeadings = [Heading]()
        var offset = 0
        var fence: (marker: Character, length: Int)?

        for input in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let stripped = input.trimmingCharacters(in: .whitespaces)
            var line = String(input)
            var headingLevel: Int?
            var isFrontMatterLine = stripped.isEmpty

            if markdown {
                let marker = stripped.first
                if marker == "`" || marker == "~", let marker {
                    let length = stripped.prefix(while: { $0 == marker }).count
                    if let open = fence {
                        if marker == open.marker, length >= open.length,
                           stripped.dropFirst(length).trimmingCharacters(in: .whitespaces).isEmpty { fence = nil }
                        continue
                    } else if length >= 3 {
                        fence = (marker, length)
                        continue
                    }
                }
                if fence != nil { continue }
                let hashes = stripped.prefix(while: { $0 == "#" }).count
                let tail = stripped.dropFirst(hashes)
                let isHeading = (1...6).contains(hashes) && tail.first?.isWhitespace == true
                if isHeading {
                    headingLevel = hashes
                    line = tail.trimmingCharacters(in: .whitespaces)
                        .replacingOccurrences(of: #"\s+#+$"#, with: "", options: .regularExpression)
                    if hashes == 1 {
                        isFrontMatterLine = true
                    }
                } else if stripped.hasPrefix(">") || Self.isMarkdownRule(stripped) {
                    isFrontMatterLine = true
                }
                line = Self.inlineText(line)
                if isHeading, hashes <= 2 {
                    atxHeadings.append(Heading(offset: offset, title: line))
                }
            } else if Self.isMarkdownRule(stripped) {
                isFrontMatterLine = true
            }

            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if Self.isVolumeHeading(trimmed, isMarkdownHeading: headingLevel != nil) {
                isFrontMatterLine = true
            }

            lineInfos.append(LineInfo(
                offset: offset,
                text: trimmed,
                markdownHeadingLevel: headingLevel,
                isFrontMatterOnly: isFrontMatterLine
            ))
            lines.append(line)
            offset += line.utf8.count + 1
        }

        let joinedText = lines.joined(separator: "\n")
        let totalBytes = joinedText.utf8.count

        // Collect explicit volume & chapter structural markers.
        var matches: [StructuralMatch] = []
        for (idx, info) in lineInfos.enumerated() {
            guard !info.text.isEmpty else { continue }
            let isMdHeading = info.markdownHeadingLevel != nil
            if let volTitle = Self.extractVolumeTitle(info.text, isMarkdownHeading: isMdHeading) {
                matches.append(StructuralMatch(lineIndex: idx, offset: info.offset, title: volTitle, isVolume: true))
            } else if Self.isChapterHeading(info.text, isMarkdownHeading: isMdHeading) {
                matches.append(StructuralMatch(lineIndex: idx, offset: info.offset, title: info.text, isVolume: false))
            }
        }

        let hasExplicitChapters = matches.contains { !$0.isVolume }
        if hasExplicitChapters {
            // Classify each volume match as a volume container (metadata only) vs standalone chapter.
            // A volume match is a container whenever it precedes any chapter heading (before the next volume or EOF)
            // OR has no prose body text before the next structural marker.
            var resolvedHeadings: [Heading] = []
            var volumeCounter = 0
            var activeVolumeNumber: Int?
            var activeVolumeTitle: String?
            var containerOffsets = Set<Int>()

            for (mIdx, match) in matches.enumerated() {
                let nextLineIndex = (mIdx + 1 < matches.count) ? matches[mIdx + 1].lineIndex : lineInfos.count
                let nextOffset = (mIdx + 1 < matches.count) ? matches[mIdx + 1].offset : totalBytes

                if match.isVolume {
                    let nextIsChapter = (mIdx + 1 < matches.count) && !matches[mIdx + 1].isVolume
                    let bodyLines = lineInfos[(match.lineIndex + 1)..<nextLineIndex]
                    let hasProseBody = bodyLines.contains { !$0.isFrontMatterOnly }
                    if nextIsChapter || !hasProseBody {
                        // Volume container: never becomes a chapter; sets metadata for following chapters.
                        volumeCounter += 1
                        activeVolumeNumber = volumeCounter
                        activeVolumeTitle = match.title
                        containerOffsets.insert(match.offset)
                    } else {
                        // Standalone volume-named section containing prose and no child chapters (backward-compat).
                        resolvedHeadings.append(Heading(
                            offset: match.offset,
                            endOffset: nextOffset,
                            title: match.title,
                            path: nil,
                            volumeNumber: activeVolumeNumber,
                            volumeTitle: activeVolumeTitle
                        ))
                    }
                } else {
                    resolvedHeadings.append(Heading(
                        offset: match.offset,
                        endOffset: nextOffset,
                        title: match.title,
                        path: nil,
                        volumeNumber: activeVolumeNumber,
                        volumeTitle: activeVolumeTitle
                    ))
                }
            }

            // Determine whether content before the first chapter is pure front-matter (book title / subtitle / volume header)
            // versus an actual prose preface.
            let firstChapterLineIdx = matches.first(where: { !$0.isVolume || !containerOffsets.contains($0.offset) })?.lineIndex ?? 0
            let hasRealPrefaceProse = lineInfos[..<firstChapterLineIdx].contains { !$0.isFrontMatterOnly }

            self.init(
                text: joinedText,
                headings: resolvedHeadings,
                skipFrontMatterPreface: !hasRealPrefaceProse
            )
            return
        }

        // No explicit chapter headings found: preserve existing ATX Markdown / volume fallback behavior.
        if !atxHeadings.isEmpty {
            self.init(text: joinedText, headings: atxHeadings, skipFrontMatterPreface: false)
        } else if !matches.isEmpty {
            let fallback = matches.map { Heading(offset: $0.offset, title: $0.title) }
            self.init(text: joinedText, headings: fallback, skipFrontMatterPreface: false)
        } else {
            self.init(text: joinedText, headings: [], skipFrontMatterPreface: false)
        }
    }

    private static func isMarkdownRule(_ trimmed: String) -> Bool {
        guard trimmed.count >= 3 else { return false }
        let chars = Set(trimmed.filter { !$0.isWhitespace })
        return chars.count == 1 && (chars.contains("-") || chars.contains("*") || chars.contains("_"))
    }

    private static func looksLikeProseSentence(_ trimmed: String) -> Bool {
        if trimmed.count > 64 { return true }
        guard let last = trimmed.last else { return false }
        return ["。", "！", "？", "!", "?", "”", "」", "’"].contains(last)
    }

    static func isVolumeHeading(_ trimmed: String, isMarkdownHeading: Bool = false) -> Bool {
        extractVolumeTitle(trimmed, isMarkdownHeading: isMarkdownHeading) != nil
    }

    static func extractVolumeTitle(_ trimmed: String, isMarkdownHeading: Bool = false) -> String? {
        guard !trimmed.isEmpty else { return nil }
        if !isMarkdownHeading && looksLikeProseSentence(trimmed) { return nil }
        // Strip optional leading book title wrapper like "《青灯补卷》第一卷：临溪夜雨"
        let cleaned = trimmed.replacingOccurrences(
            of: #"^《[^》]{1,40}》\s*"#,
            with: "",
            options: .regularExpression
        )
        let patterns = [
            #"^第[零一二三四五六七八九十百千万两0-9]+[卷部篇册](?:$|[\s:：·—\-–、].*)"#,
            #"^卷[零一二三四五六七八九十百千万两0-9]+(?:$|[\s:：·—\-–、].*)"#,
            #"^(?i:(?:Volume|Vol\.?|Book|Part)\s+[0-9IVXLC]+)(?:$|[\s:：·—\-–、].*)"#
        ]
        for pattern in patterns {
            if cleaned.range(of: pattern, options: .regularExpression) != nil {
                return cleaned
            }
        }
        return nil
    }

    static func isChapterHeading(_ trimmed: String, isMarkdownHeading: Bool = false) -> Bool {
        guard !trimmed.isEmpty else { return false }
        if !isMarkdownHeading && looksLikeProseSentence(trimmed) { return false }
        let pattern = #"^(第[零一二三四五六七八九十百千万两0-9]+[章回节]|(?i:Chapter\s+[0-9]+))(?:$|[\s:：·—\-–、\(（\[【].*)"#
        return trimmed.range(of: pattern, options: .regularExpression) != nil
    }

    private static func inlineText(_ line: String) -> String {
        var result = line.replacingOccurrences(of: #"\[([^\]]+)\]\((?:[^()\n]|\([^()\n]*\))*\)"#, with: "$1", options: .regularExpression)
        for marker in ["**", "__", "*", "_"] {
            let escaped = NSRegularExpression.escapedPattern(for: marker)
            let pair = escaped + #"(?=\S)(.+?)(?<=\S)"# + escaped
            let pattern = marker.first == "_" ? "(?<![a-zA-Z0-9])" + pair + "(?![a-zA-Z0-9])" : pair
            result = result.replacingOccurrences(of: pattern, with: "$1", options: .regularExpression)
        }
        return result
    }

    func records(fileName: String, projectID: String, revision: String) throws -> [ChapterRecord] {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ContentImportError.emptyContent }
        var entries = headings
        var firstNumber = 1
        if entries.isEmpty {
            let name = (fileName as NSString).lastPathComponent as NSString
            entries.append(Heading(offset: 0, title: name.deletingPathExtension.isEmpty ? "全文" : name.deletingPathExtension))
        } else if entries[0].offset > 0 {
            let prefix = String(decoding: text.utf8.prefix(entries[0].offset), as: UTF8.self)
            if prefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                entries[0].offset = 0
            } else if !skipFrontMatterPreface {
                entries.insert(Heading(offset: 0, endOffset: entries[0].offset, title: "序"), at: 0)
                firstNumber = 0
            }
        }
        let byteCount = text.utf8.count
        return try entries.enumerated().map { index, entry in
            let number = index + firstNumber
            let defaultEnd = index + 1 < entries.count ? entries[index + 1].offset : byteCount
            let endExclusive = entry.endOffset ?? defaultEnd
            return ChapterRecord(
                projectID: projectID,
                chapterID: String(format: "ch_%03ld", number),
                chapterNumber: number,
                title: entry.title,
                sourceDocumentRevision: revision,
                sourceSpan: try SourceSpan(start: entry.offset, endExclusive: endExclusive),
                originPath: entry.path,
                volumeNumber: entry.volumeNumber,
                volumeTitle: entry.volumeTitle
            )
        }
    }
}
