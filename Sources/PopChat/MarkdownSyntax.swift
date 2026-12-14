import Foundation

extension MarkdownRenderer {
    /// Keep the exact spelling for unfinished streams and unsupported TeX.
    struct Formula {
        let source: String
        let latex: String?
        let display: Bool
    }

    private struct Delimiter {
        let open: String
        let close: String
        let display: Bool

        static func block(at start: Substring) -> Self? {
            if start.hasPrefix("$$") { return Self(open: "$$", close: "$$", display: true) }
            if start.hasPrefix(#"\["#) { return Self(open: #"\["#, close: #"\]"#, display: true) }
            // Models sometimes emit AMS environments without a surrounding \[ ... \].
            let prefix = #"\begin{"#
            guard start.hasPrefix(prefix), let end = start.firstIndex(of: "}") else { return nil }
            let name = start[..<end].dropFirst(prefix.count)
            switch name.last == "*" ? name.dropLast() : name {
            case "equation", "align", "aligned", "alignat", "alignedat", "gather", "gathered",
                 "multline", "split", "cases", "dcases", "matrix", "pmatrix", "bmatrix", "Bmatrix", "vmatrix", "Vmatrix", "array":
                return Self(open: String(start[...end]), close: "\\end{\(name)}", display: true)
            default: return nil
            }
        }

        static func inline(at start: Substring) -> Self? {
            if start.hasPrefix(#"\("#) { return Self(open: #"\("#, close: #"\)"#, display: false) }
            if start.hasPrefix("$"), !start.hasPrefix("$$") { return Self(open: "$", close: "$", display: false) }
            return block(at: start)
        }

        /// Skip escaped delimiters, including a literal dollar in a price within TeX.
        func closingRange(in text: Substring) -> Range<String.Index>? {
            var rest = text
            while let next = rest.first {
                if next.isNewline && open == "$" { return nil }
                if next == "\\" || next == "$" {
                    if rest.hasPrefix(close) {
                        return rest.startIndex..<rest.index(rest.startIndex, offsetBy: close.count)
                    }
                    if next == "\\" {
                        rest = rest.dropFirst(2)
                        continue
                    }
                }
                rest = rest.dropFirst()
            }
            return nil
        }

        func formula(source: Substring, expression: Substring, punctuation: Substring = "") -> Formula {
            let tex = open.hasPrefix(#"\begin{"#) ? source.dropLast(punctuation.count) : expression
            let latex = tex.trimmingCharacters(in: .whitespacesAndNewlines) + punctuation
            return Formula(source: String(source), latex: latex, display: display)
        }
    }

    /// The same pass protects literal code and TeX when finding table pipes
    /// and when passing prose through Foundation's Markdown parser.
    struct InlineMarkup {
        var formulas: [(range: Range<String.Index>, formula: Formula)] = []
        var pipes: [String.Index] = []

        init(_ text: String) {
            var rest = text[...]
            while let first = rest.first {
                switch first {
                case "`":
                    rest = Self.afterCodeSpan(rest)
                    continue
                case "|":
                    pipes.append(rest.startIndex)
                case "\\", "$":
                    guard let delimiter = Delimiter.inline(at: rest) else {
                        rest = rest.dropFirst(2)
                        continue
                    }
                    let body = rest.dropFirst(delimiter.open.count)
                    let dollar = delimiter.open == "$"
                    if dollar && body.first?.isWhitespace == true {
                        rest = body
                        continue
                    }
                    guard let close = delimiter.closingRange(in: body) else {
                        // A lone dollar is common currency. An explicit but unfinished
                        // TeX opener must survive Markdown's punctuation unescaping.
                        if !dollar {
                            let end = rest.firstIndex(where: \.isNewline) ?? rest.endIndex
                            let range = rest.startIndex..<end
                            formulas.append((range, Formula(source: String(rest[range]), latex: nil, display: delimiter.display)))
                            rest = rest[end...]
                        } else {
                            rest = body
                        }
                        continue
                    }
                    let tex = body[..<close.lowerBound]
                    if dollar && (rest[close.upperBound...].first?.isNumber == true || !Self.isDollarMath(tex)) {
                        rest = body
                        continue
                    }
                    let range = rest.startIndex..<close.upperBound
                    formulas.append((range, delimiter.formula(source: rest[range], expression: tex)))
                    rest = rest[close.upperBound...]
                    continue
                default: break
                }
                rest = rest.dropFirst()
            }
        }

        /// A double-backtick span can contain single backticks and vice versa.
        /// Unmatched backticks are literal and do not hide subsequent math.
        private static func afterCodeSpan(_ start: Substring) -> Substring {
            let length = start.prefix { $0 == "`" }.count
            let body = start.dropFirst(length)
            var candidate = body
            while let tick = candidate.firstIndex(of: "`") {
                let run = candidate[tick...].prefix { $0 == "`" }
                candidate = candidate[run.endIndex...]
                if run.count == length { return candidate }
            }
            return body
        }

        private static func isDollarMath(_ tex: Substring) -> Bool {
            guard let last = tex.last, !last.isWhitespace else { return false }
            return !tex.contains(where: \.isWhitespace) ||
                tex.contains { #"\^_{}=+-*/<>≤≥≠≈±×÷∈∉→∑−|"#.contains($0) }
        }
    }

    enum ColumnAlignment {
        case leading, center, trailing
    }

    enum Segment {
        case prose(String)
        case code(language: String?, content: String)
        case quote(String)
        case table(header: [String], rows: [[String]], alignment: [ColumnAlignment])
        case math(Formula)
        case pasteable(title: String?, language: String?, content: String)

        var isProse: Bool {
            if case .prose = self { return true }
            return false
        }
    }

    static func segments(_ markdown: String) -> [Segment] {
        let lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var result: [Segment] = []
        var prose: [Substring] = []
        func flushProse() {
            let text = prose.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { result.append(.prose(text)) }
            prose.removeAll(keepingCapacity: true)
        }

        var i = 0
        while i < lines.count {
            let line = lines[i]
            let start = line.drop(while: \.isWhitespace)
            i += 1

            // Consume literal blocks before looking for math or table markup.
            if let marker = start.first, marker == "`" || marker == "~" {
                let fence = start.prefix { $0 == marker }
                let info = start[fence.endIndex...]
                if fence.count >= 3, marker != "`" || !info.contains("`") {
                    flushProse()
                    let language = info.split(whereSeparator: \.isWhitespace).first.map(String.init)
                    let first = i
                    while i < lines.count {
                        let candidate = lines[i].drop(while: \.isWhitespace)
                        if candidate.hasPrefix(fence), candidate.drop(while: { $0 == marker }).allSatisfy(\.isWhitespace) { break }
                        i += 1
                    }
                    result.append(.code(language: language, content: lines[first..<i].joined(separator: "\n")))
                    i += 1
                    continue
                }
            }

            if isPasteableTag(start) {
                flushProse()
                let tag = String(start)
                let first = i
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces) != "</pasteable>" { i += 1 }
                result.append(.pasteable(
                    title: pasteableAttribute("title", in: tag),
                    language: pasteableAttribute("language", in: tag),
                    content: lines[first..<i].joined(separator: "\n")
                ))
                i += 1
                continue
            }

            if let delimiter = Delimiter.block(at: start) {
                flushProse()
                let body = start.dropFirst(delimiter.open.count)
                var rest = body
                while true {
                    if let close = delimiter.closingRange(in: rest) {
                        let punctuation = rest[close.upperBound...].prefix { ".,;:!?".contains($0) }
                        let source = markdown[start.startIndex..<punctuation.endIndex]
                        let expression = markdown[body.startIndex..<close.lowerBound]
                        result.append(.math(delimiter.formula(source: source, expression: expression, punctuation: punctuation)))
                        prose.append(rest[punctuation.endIndex...])
                        break
                    }
                    guard i < lines.count, !lines[i].allSatisfy(\.isWhitespace),
                          !lines[i].hasPrefix("```"), !lines[i].hasPrefix("~~~") else {
                        let source = String(markdown[start.startIndex..<rest.endIndex])
                        result.append(.math(Formula(source: source, latex: nil, display: true)))
                        break
                    }
                    rest = lines[i]
                    i += 1
                }
                continue
            }

            if start.first == ">" {
                flushProse()
                var quote = [start.dropFirst().drop(while: \.isWhitespace)]
                while i < lines.count {
                    let next = lines[i].drop(while: \.isWhitespace)
                    guard next.first == ">" else { break }
                    quote.append(next.dropFirst().drop(while: \.isWhitespace))
                    i += 1
                }
                result.append(.quote(quote.joined(separator: "\n")))
                continue
            }

            if line.contains("|"), i < lines.count, let alignment = tableAlignment(lines[i]),
               let header = tableCells(line), header.count == alignment.count {
                flushProse()
                i += 1
                var rows: [[String]] = []
                while i < lines.count, let cells = tableCells(lines[i]) {
                    rows.append(cells)
                    i += 1
                }
                result.append(.table(header: header, rows: rows, alignment: alignment))
                continue
            }

            prose.append(line)
        }
        flushProse()
        return result
    }

    private static func isPasteableTag(_ line: Substring) -> Bool {
        let prefix = "<pasteable"
        guard line.hasPrefix(prefix), let next = line.dropFirst(prefix.count).first,
              next == ">" || next.isWhitespace, let end = line.firstIndex(of: ">") else { return false }
        return line[line.index(after: end)...].allSatisfy(\.isWhitespace)
    }

    private static func pasteableAttribute(_ name: String, in tag: String) -> String? {
        let pattern = "\\s\(name)\\s*=\\s*([\"'])(.*?)\\1"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)),
              match.range(at: 2).length > 0 else { return nil }
        return (tag as NSString).substring(with: match.range(at: 2))
    }

    private static func tableAlignment(_ line: Substring) -> [ColumnAlignment]? {
        guard line.contains("-"), line.allSatisfy({ $0.isWhitespace || "|-:".contains($0) }),
              let cells = tableCells(line) else { return nil }
        var result: [ColumnAlignment] = []
        for cell in cells {
            let left = cell.first == ":"
            let right = cell.last == ":"
            let dashes = cell.dropFirst(left ? 1 : 0).dropLast(right ? 1 : 0)
            guard !dashes.isEmpty, dashes.allSatisfy({ $0 == "-" }) else { return nil }
            result.append(right ? (left ? .center : .trailing) : .leading)
        }
        return result
    }

    private static func tableCells(_ line: Substring) -> [String]? {
        guard line.contains("|") else { return nil }
        let text = line.trimmingCharacters(in: .whitespaces)
        let pipes = InlineMarkup(text).pipes
        guard !pipes.isEmpty else { return nil }
        var start = text.startIndex
        var cells: [String] = []
        for pipe in pipes {
            if pipe != text.startIndex {
                cells.append(text[start..<pipe].trimmingCharacters(in: .whitespaces))
            }
            start = text.index(after: pipe)
        }
        if start != text.endIndex {
            cells.append(text[start...].trimmingCharacters(in: .whitespaces))
        }
        return cells.isEmpty ? nil : cells
    }
}
