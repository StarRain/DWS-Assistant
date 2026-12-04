import SwiftUI

enum ActivityMarkdown {
    struct Block {
        var text: AttributedString
        var marker = ""
        var depth = 0
        var isCodeBlock = false
        var firstLine = 0
        var lastLine = 0
    }

    static func blocks(_ source: String, fontSize: CGFloat = 12) -> [Block] {
        let literal = Block(text: AttributedString(source))
        guard source.rangeOfCharacter(from: CharacterSet(charactersIn: "*_[]~#>+-.=|`\\")) != nil,
              let parsed = try? AttributedString(markdown: source, options: .init(appliesSourcePositionAttributes: true))
        else { return [literal] }

        let paragraphs = parsed.runs[\.presentationIntent]
        if paragraphs.allSatisfy({ $0.0?.components.map(\.kind) == [.paragraph] }),
           source.range(of: #"(?m)^ {0,3}\[[^\]\n]+\]:[ \t]*\S"#, options: .regularExpression) == nil {
            // Ordinary chat lines keep their spacing and line breaks, including when only a few words are styled.
            guard let inline = try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
            else { return [literal] }
            return [Block(text: inlineText(inline[inline.startIndex..<inline.endIndex], fontSize: fontSize))]
        }

        var result: [Block] = []
        var seenItems = Set<Int>()
        var lastTableRow: Int?
        for (intent, range) in paragraphs {
            let part = parsed[range]
            let components = intent?.components ?? []
            var block = Block(text: inlineText(part, fontSize: fontSize))
            block.firstLine = part.runs.first?.markdownSourcePosition?.startLine ?? 0
            block.lastLine = part.runs.last?.markdownSourcePosition?.endLine ?? block.firstLine
            var listDepth = 0
            var rowID: Int?
            for component in components { // Innermost to outermost.
                switch component.kind {
                case .header(let level):
                    block.text.font = .system(size: fontSize + CGFloat(max(1, 5 - level)), weight: .semibold)
                case .codeBlock:
                    block.isCodeBlock = true
                    block.text.font = .system(size: fontSize, design: .monospaced)
                    if block.text.characters.last == "\n" { block.text.characters.removeLast() }
                case .orderedList, .unorderedList:
                    listDepth += 1
                case .listItem(let ordinal) where listDepth == 0:
                    if seenItems.insert(component.identity).inserted {
                        let ordered = components.first { $0.kind == .orderedList || $0.kind == .unorderedList }?.kind == .orderedList
                        block.marker = ordered ? "\(ordinal)." : "•"
                    }
                case .blockQuote:
                    if block.marker.isEmpty { block.marker = "▏" }
                case .tableRow, .tableHeaderRow:
                    rowID = component.identity
                    if component.kind == .tableHeaderRow { block.text.inlinePresentationIntent = .stronglyEmphasized }
                default: break
                }
            }
            block.depth = max(0, listDepth - 1)
            if let rowID, rowID == lastTableRow, !result.isEmpty {
                result[result.count - 1].text += AttributedString("  |  ") + block.text
            } else {
                result.append(block)
            }
            lastTableRow = rowID
        }
        nestFlattenedOutline(&result)
        return result.isEmpty ? [literal] : result.flatMap(splitJoinedBullets)
    }

    private static func inlineText(_ part: AttributedSubstring, fontSize: CGFloat) -> AttributedString {
        var text = AttributedString()
        for run in part.runs {
            var span = AttributedString(part[run.range])
            span.presentationIntent = nil
            span.markdownSourcePosition = nil
            if run.inlinePresentationIntent?.contains(.softBreak) == true { span = AttributedString("\n") }
            if run.inlinePresentationIntent?.contains(.code) == true { span.font = .system(size: fontSize, design: .monospaced) }
            if let url = run.link, !["https", "http"].contains(url.scheme?.lowercased() ?? "") || url.host == nil {
                span.link = nil
                // DingTalk's media locator looks like a relative Markdown link. Its verified preview is rendered separately.
                if url.relativeString.hasPrefix("mediaId=") {
                    span = AttributedString("[\(String(span.characters))](\(url.relativeString))")
                }
            }
            if run.imageURL != nil {
                span.imageURL = nil
                if String(span.characters) == "\u{fffc}" { span = AttributedString("▧") }
            }
            text += span
        }
        return text
    }

    // DingTalk can flatten an ordered outline into consecutive "1." sections, each followed by unindented bullets.
    // Only join adjacent sections with that exact structure. Blank lines and ordinary Markdown lists keep their meaning.
    private static func nestFlattenedOutline(_ blocks: inout [Block]) {
        var start = 0
        while start < blocks.count {
            var sections: [Range<Int>] = []
            var index = start
            while index < blocks.count, blocks[index].depth == 0, blocks[index].marker == "1.",
                  index == start || blocks[index].firstLine == blocks[index - 1].lastLine + 1 {
                let heading = index
                index += 1
                while index < blocks.count, blocks[index].depth == 0, blocks[index].marker == "•",
                      blocks[index].firstLine == blocks[index - 1].lastLine + 1 { index += 1 }
                guard index > heading + 1 else { break }
                sections.append(heading..<index)
            }
            if sections.count > 1 {
                for (offset, section) in sections.enumerated() {
                    blocks[section.lowerBound].marker = "\(offset + 1)."
                    for child in section.dropFirst() { blocks[child].depth = 1 }
                }
            }
            start = max(index, start + 1)
        }
    }

    // Split DingTalk's joined list items only in plain runs of an existing bullet. Code and link labels stay literal.
    private static func splitJoinedBullets(_ block: Block) -> [Block] {
        guard block.marker == "•", !block.isCodeBlock, block.text.characters.contains("；") else { return [block] }
        var chunks: [AttributedString] = []
        var current = AttributedString()
        for run in block.text.runs {
            let span = AttributedString(block.text[run.range])
            guard run.inlinePresentationIntent == nil, run.link == nil else { current += span; continue }
            let string = String(span.characters)
            var remainder = string[...]
            while let match = remainder.range(of: #"；[ \t]*-[ \t]+"#, options: .regularExpression) {
                current += AttributedString(String(remainder[..<match.lowerBound]) + "；")
                chunks.append(current)
                current = AttributedString()
                remainder = remainder[match.upperBound...]
            }
            current += AttributedString(String(remainder))
        }
        guard !chunks.isEmpty else { return [block] }
        chunks.append(current)
        return chunks.map { var item = block; item.text = $0; return item }
    }

    static func joined(_ blocks: [Block]) -> AttributedString {
        var text = AttributedString()
        for (index, block) in blocks.enumerated() {
            if index > 0 { text += AttributedString("\n") }
            if !block.marker.isEmpty { text += AttributedString(String(repeating: "  ", count: block.depth) + block.marker + " ") }
            text += block.text
        }
        return text
    }
}

struct ActivityMarkdownText: View {
    let blocks: [ActivityMarkdown.Block]
    var compact = false

    var body: some View {
        if compact {
            Text(ActivityMarkdown.joined(blocks))
        } else {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(blocks.indices, id: \.self) { index in
                    let block = blocks[index]
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if !block.marker.isEmpty { Text(verbatim: block.marker).monospacedDigit().fixedSize() }
                        Text(block.text)
                    }
                    .padding(.leading, CGFloat(block.depth) * 16)
                }
            }
        }
    }
}
