import AppKit
import SwiftUI

/// Native markdown rendering with real text selection. SwiftUI's `.textSelection`
/// is per-Text-view (selection can't cross paragraphs), so assistant messages are
/// rendered as NSTextField labels — one per prose section — where selection behaves
/// like a normal document. Code fences, blockquotes, tables and display math are
/// split into their own styled blocks.
enum MarkdownRenderer {
    // MARK: - Search

    /// The strings ⌘F searches, in the exact order their views render: prose and
    /// quotes with markdown syntax already stripped (so a hit lands where the
    /// user sees the text, not where the source has it), code/pasteable content
    /// verbatim, table cells header-first then row by row. Display math is a
    /// rendered bitmap and has no searchable text.
    ///
    /// `FindCursor` walks this same order when handing out highlight contexts —
    /// if one side changes, the other must change with it.
    static func searchableStrings(_ segment: Segment) -> [String] {
        switch segment {
        case .prose(let prose): return [attributedProse(prose).string]
        case .quote(let quote): return [attributedProse(quote).string]
        case .code(_, let content): return [content]
        case .pasteable(_, _, let content): return [content]
        case .table(let header, let rows, _): return header.map { tableCell($0).string } + rows.flatMap { $0.map { tableCell($0).string } }
        case .math(let formula): return formula.displayImage(fontSize: NSFont.systemFontSize) == nil ? [formula.source] : []
        }
    }

    /// A table cell's rendered text (inline markdown only). Lives here so search
    /// and rendering measure the same string.
    static func tableCell(_ text: String, bold: Bool = false, fontSize: CGFloat = 12) -> NSAttributedString {
        let style: TextStyle = bold ? .tableHeader : .tableCell
        return cached(cellCache, text, fontSize: fontSize, style: style) {
            buildProse(text, fontSize: fontSize, style: style)
        }
    }

    static func searchableStrings(for message: ChatMessage) -> [String] {
        switch message.role {
        case .assistant: return segments(message.text).flatMap(searchableStrings)
        case .user, .activity, .error: return [message.text]
        }
    }

    // MARK: - Prose → NSAttributedString

    // Bounded: streaming produces a new string per tick, so uncapped caches would
    // fill with thousands of one-off intermediate entries.
    private static let proseCache = textCache(limit: 256)
    private static let cellCache = textCache(limit: 256)
    private static let reasoningCache = textCache(limit: 64)
    private static let pasteableCache = textCache(limit: 64)

    private static func textCache(limit: Int) -> NSCache<NSString, NSAttributedString> {
        let cache = NSCache<NSString, NSAttributedString>()
        cache.countLimit = limit
        return cache
    }

    private enum TextStyle: String {
        case prose, tableHeader, tableCell
    }

    /// The current appearance is part of every render-cache key: label colors are
    /// dynamic and resolve at draw time, but math images are BITMAPS with the
    /// color baked in — an Auto/Light/Dark flip (4f) must not serve stale ones.
    private static var appearanceKey: String {
        NSApp?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua ? "l" : "d"
    }

    static func attributedProse(_ markdown: String, caret: NSColor? = nil, fontSize: CGFloat = NSFont.systemFontSize) -> NSAttributedString {
        let base = cached(proseCache, markdown, fontSize: fontSize) { buildProse(markdown, fontSize: fontSize) }
        guard let caret else { return base }
        let withCaret = NSMutableAttributedString(attributedString: base)
        withCaret.append(NSAttributedString(string: "▍", attributes: [
            .foregroundColor: caret,
            .font: NSFont.systemFont(ofSize: fontSize),
        ]))
        return withCaret
    }

    /// The model's thinking: the same markdown pass as prose, recolored to read
    /// as subordinate to the answer.
    ///
    /// Markdown really is needed — reasoning summaries arrive with `**bold**`
    /// section headings, and printing the asterisks looks worse than any styling
    /// choice this could get wrong. Cached like `attributedProse` and keyed on
    /// appearance for the same reason: a stable identity is what keeps
    /// SelectableText's measurement cache hitting while a disclosure is open.
    ///
    /// COLOR ONLY. Scaling the fonts down afterwards was tried and reverted: the
    /// paragraph styles `buildProse` attaches are sized for the fonts it chose,
    /// and shrinking the fonts under them makes `boundingRect` under-report the
    /// height — SelectableText then hands SwiftUI a frame one paragraph short
    /// and the tail of the thinking is silently clipped. Subordination comes
    /// from the secondary color, the indent rule, and being collapsed by
    /// default; none of those touch metrics.
    static func attributedReasoning(_ markdown: String, fontSize: CGFloat = NSFont.systemFontSize) -> NSAttributedString {
        cached(reasoningCache, markdown, fontSize: fontSize) {
            let result = NSMutableAttributedString(attributedString: buildProse(markdown, fontSize: fontSize))
            result.addAttribute(
                .foregroundColor, value: NSColor.secondaryLabelColor,
                range: NSRange(location: 0, length: result.length)
            )
            return result
        }
    }

    /// Appearance-keyed memoization, shared by the render caches. Keeping them
    /// as SEPARATE caches is deliberate: one cache would let streaming churn
    /// evict an open reasoning disclosure's entry, and a rebuilt string is a new
    /// identity — exactly the re-measure the caching exists to avoid.
    private static func cached(
        _ cache: NSCache<NSString, NSAttributedString>,
        _ markdown: String,
        fontSize: CGFloat,
        style: TextStyle = .prose,
        build: () -> NSAttributedString
    ) -> NSAttributedString {
        let key = "\(appearanceKey)|\(fontSize)|\(style.rawValue)|\(markdown)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let built = build()
        cache.setObject(built, forKey: key)
        return built
    }

    private static func buildProse(_ markdown: String, fontSize: CGFloat, style: TextStyle = .prose) -> NSAttributedString {
        // Inline math is swapped for placeholder tokens before markdown parsing
        // (so the parser can't mangle it), then replaced with rendered attachments.
        let (source, mathParts) = extractInlineMath(markdown)

        let baseSize = fontSize
        let scale = fontSize / NSFont.systemFontSize
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: style == .prose ? .full : .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        guard let parsed = try? AttributedString(markdown: source, options: options) else {
            return plain(markdown, size: fontSize)
        }

        let result = NSMutableAttributedString()
        var previousBlockID: Int?
        var emittedListItems: Set<Int> = []
        let headerScales: [Int: CGFloat] = [1: 1.35, 2: 1.2, 3: 1.1]

        for run in parsed.runs {
            var text = String(parsed[run.range].characters)
            guard !text.isEmpty else { continue }

            var headerLevel = 0
            var isCodeBlock = false
            var isQuote = false
            var listDepth = 0
            var isOrdered = false
            var listOrdinal: Int?
            var listItemID: Int?
            var blockID: Int?

            if let intent = run.presentationIntent {
                blockID = intent.components.first?.identity
                // Components run from inner to outer. Only the innermost
                // list controls this item's marker. Ancestors add indentation.
                for component in intent.components {
                    switch component.kind {
                    case .header(let level): headerLevel = level
                    case .codeBlock: isCodeBlock = true
                    case .blockQuote: isQuote = true
                    case .orderedList:
                        if listDepth == 0 { isOrdered = true }
                        listDepth += 1
                    case .unorderedList: listDepth += 1
                    case .listItem(let ordinal) where listItemID == nil:
                        listOrdinal = ordinal
                        listItemID = component.identity
                    case .thematicBreak: text = "────────"
                    default: break
                    }
                }
            }

            // Font: header size/bold, then code/emphasis traits on top.
            var font: NSFont
            if headerLevel > 0 {
                let size = baseSize * (headerScales[headerLevel] ?? 1.05)
                font = NSFont.boldSystemFont(ofSize: size)
            } else {
                font = NSFont.systemFont(ofSize: baseSize)
            }
            let inline = run.inlinePresentationIntent ?? []
            let isInlineCode = inline.contains(.code)
            if isCodeBlock || isInlineCode {
                font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
            }
            if style == .tableHeader || inline.contains(.stronglyEmphasized) {
                font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
            }
            if inline.contains(.emphasized) {
                font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            }

            let paragraph = NSMutableParagraphStyle()
            paragraph.paragraphSpacing = (headerLevel > 0 ? 8 : listDepth > 0 ? 3 : 6) * scale
            paragraph.lineSpacing = 4 * scale
            if listDepth > 0 {
                let indent = CGFloat(listDepth - 1) * 16 * scale
                paragraph.headIndent = indent + 16 * scale
                paragraph.firstLineHeadIndent = listItemID.map(emittedListItems.contains) == true ? paragraph.headIndent : indent
            }
            if isQuote {
                paragraph.firstLineHeadIndent += 10 * scale
                paragraph.headIndent += 10 * scale
            }

            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: isQuote ? NSColor.secondaryLabelColor : NSColor.labelColor,
                .paragraphStyle: paragraph,
            ]
            if isInlineCode || isCodeBlock {
                attributes[.backgroundColor] = NSColor.labelColor.withAlphaComponent(0.08)
            }
            if let link = run.link {
                attributes[.link] = link
                attributes[.foregroundColor] = NSColor.linkColor
            }
            if inline.contains(.strikethrough) {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }

            // Separate blocks with a newline; bullet/number prefix on new list items.
            if let blockID, blockID != previousBlockID {
                if previousBlockID != nil {
                    result.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: paragraph, .font: font]))
                }
                if let listItemID, emittedListItems.insert(listItemID).inserted {
                    let prefix = isOrdered ? "\(listOrdinal ?? 1). " : "•  "
                    var prefixAttributes = attributes
                    prefixAttributes[.font] = NSFont.systemFont(ofSize: baseSize)
                    prefixAttributes.removeValue(forKey: .backgroundColor)
                    result.append(NSAttributedString(string: prefix, attributes: prefixAttributes))
                }
                previousBlockID = blockID
            }

            result.append(NSAttributedString(string: text, attributes: attributes))
        }

        substituteInlineMath(in: result, parts: mathParts, fontSize: fontSize)
        return result.length > 0 ? result : plain(markdown, size: fontSize)
    }

    static func plain(_ text: String, monospaced: Bool = false, color: NSColor = .labelColor, size: CGFloat? = nil) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = (monospaced ? 4 : 3) * (size ?? NSFont.systemFontSize) / NSFont.systemFontSize
        let font = monospaced
            ? NSFont.monospacedSystemFont(ofSize: size ?? 11.5, weight: .regular)
            : NSFont.systemFont(ofSize: size ?? NSFont.systemFontSize)
        return NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ])
    }

    // MARK: - Syntax highlighting

    static func highlightedCode(_ code: String, language: String? = nil, dark: Bool = true, fontSize: CGFloat = 11.5) -> NSAttributedString {
        CodeHighlighting.render(code, language: language, dark: dark, fontSize: fontSize)
    }

    static func pasteableText(_ content: String, language: String? = nil, dark: Bool = true, fontSize: CGFloat) -> NSAttributedString {
        let key = "\(dark)|\(fontSize)|\(language ?? "")|\(content)" as NSString
        if let hit = pasteableCache.object(forKey: key) { return hit }
        let text: NSAttributedString
        if let detected = CodeHighlighting.pasteableLanguage(content, hint: language), detected != "plaintext" {
            text = highlightedCode(content, language: detected, dark: dark, fontSize: fontSize)
        } else {
            text = plain(content, size: fontSize)
        }
        pasteableCache.setObject(text, forKey: key)
        return text
    }

    // MARK: - Math

    static func mathImage(_ latex: String, fontSize: CGFloat, display: Bool) -> NSImage? {
        MathRenderer.render(latex, fontSize: fontSize, display: display)?.image
    }

    private struct InlineMath {
        let token: String
        let formula: Formula
    }

    private static func extractInlineMath(_ markdown: String) -> (String, [InlineMath]) {
        guard markdown.contains("$") || markdown.contains("\\") else { return (markdown, []) }
        let matches = InlineMarkup(markdown).formulas
        guard !matches.isEmpty else { return (markdown, []) }
        let prefix = "⟦MATH\(UUID().uuidString)"
        var source = ""
        var parts: [InlineMath] = []
        var start = markdown.startIndex
        for (range, formula) in matches {
            let token = "\(prefix)\(parts.count)⟧"
            source += markdown[start..<range.lowerBound]
            source += token
            parts.append(InlineMath(token: token, formula: formula))
            start = range.upperBound
        }
        source += markdown[start...]
        return (source, parts)
    }

    private static func substituteInlineMath(in result: NSMutableAttributedString, parts: [InlineMath], fontSize: CGFloat) {
        for part in parts {
            let range = (result.string as NSString).range(of: part.token)
            guard range.location != NSNotFound else { continue }
            if let latex = part.formula.latex,
               let rendering = MathRenderer.render(latex, fontSize: fontSize, display: part.formula.display) {
                let image = rendering.image
                let attachment = MathAttachment()
                attachment.image = image
                attachment.bounds = CGRect(
                    x: 0,
                    y: -rendering.descent,
                    width: image.size.width,
                    height: image.size.height
                )
                let replacement = NSMutableAttributedString(attributedString: NSAttributedString(attachment: attachment))
                replacement.addAttributes(result.attributes(at: range.location, effectiveRange: nil),
                                          range: NSRange(location: 0, length: replacement.length))
                result.replaceCharacters(in: range, with: replacement)
            } else {
                result.replaceCharacters(in: range, with: part.formula.source)
            }
        }
    }
}

/// AppKit wraps an attachment as a single character. Fit to a *whole* line,
/// leaving space for punctuation, without shrinking it into the previous line.
private final class MathAttachment: NSTextAttachment {
    private func fitted(to line: CGRect) -> CGRect {
        let available = line.width - 12
        guard available > 0, bounds.width > line.width else { return bounds }
        let scale = available / bounds.width
        return bounds.applying(CGAffineTransform(scaleX: scale, y: scale))
    }

    override func attachmentBounds(for textContainer: NSTextContainer?, proposedLineFragment line: CGRect,
                                   glyphPosition: CGPoint, characterIndex: Int) -> CGRect {
        fitted(to: line)
    }

    override func attachmentBounds(for attributes: [NSAttributedString.Key: Any], location: any NSTextLocation,
                                   textContainer: NSTextContainer?, proposedLineFragment line: CGRect, position: CGPoint) -> CGRect {
        fitted(to: line)
    }
}

/// A selectable, wrapping (or horizontally scrolling, for code) text label with
/// document-style selection and clickable links.
struct SelectableText: NSViewRepresentable {
    let attributed: NSAttributedString
    var wraps = true
    /// Live ⌘F state for THIS view's text. Highlights add only
    /// `.backgroundColor`, which cannot change metrics — so `sizeThatFits` keeps
    /// keying on the UNPAINTED `attributed` and typing in the find field never
    /// re-measures the transcript.
    var find: TextFind?
    /// Delta 4 streaming fade for THIS view's text. Like `find`, it only
    /// multiplies alpha into `.foregroundColor` — metrics-neutral, so
    /// `sizeThatFits` keeps keying on the UNPAINTED `attributed` and a fade tick
    /// never re-measures the transcript.
    var reveal: TextReveal?

    /// Number of actual native text measurements performed (cache misses).
    /// Read by the --smoke-typing harness; main-thread only.
    nonisolated(unsafe) static var measurementCount = 0

    /// Per-view measurement cache. Keyed by attributed-string IDENTITY (cheap;
    /// finalized rows get the same cached instance from MarkdownRenderer, the
    /// streaming row gets a fresh instance per tick and correctly misses) and
    /// measured width. Layout probes each pass with a few proposals, so a small
    /// per-width map is kept rather than a single last-value slot.
    final class Coordinator {
        var cachedAttributed: NSAttributedString?
        var cachedWraps: Bool?
        var sizes: [CGFloat: CGSize] = [:]
        var measurementCell: NSTextFieldCell?
        /// Last hit this view scrolled to — re-renders must not yank the
        /// transcript back to a match the user has already stepped past.
        var lastRevealed: String?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    private var displayed: NSAttributedString {
        var result = attributed
        if let find { result = FindHighlight.paint(result, find: find) }
        if let reveal { result = RevealFade.paint(result, reveal: reveal) }
        return result
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(labelWithAttributedString: displayed)
        field.isSelectable = true
        field.allowsEditingTextAttributes = true // required for clickable links
        field.lineBreakMode = wraps ? .byWordWrapping : .byClipping
        field.maximumNumberOfLines = 0
        field.cell?.wraps = wraps
        field.cell?.isScrollable = !wraps
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let display = displayed
        if field.attributedStringValue != display {
            field.attributedStringValue = display
        }
        revealActiveMatch(in: field, coordinator: context.coordinator)
    }

    private func revealActiveMatch(in field: NSTextField, coordinator: Coordinator) {
        guard let find, let active = find.active else {
            coordinator.lastRevealed = nil
            return
        }
        let key = "\(find.query)#\(active)"
        guard coordinator.lastRevealed != key else { return }
        coordinator.lastRevealed = key
        let matches = FindHighlight.ranges(in: attributed.string, query: find.query)
        guard matches.indices.contains(active) else { return }
        let range = matches[active]
        let text = attributed
        let shouldWrap = wraps
        // After the layout pass that this update belongs to: the field may not
        // have its final width yet, and scrolling mid-layout fights SwiftUI.
        DispatchQueue.main.async { Self.reveal(range: range, of: text, wraps: shouldWrap, in: field) }
    }

    /// Scrolls so the matched CHARACTERS are on screen — not the message, which
    /// can be pages long. The range is laid out at the field's own width, then
    /// padded on top so the hit can't land under the header pills or find bar.
    private static func reveal(range: NSRange, of attributed: NSAttributedString, wraps: Bool, in field: NSTextField) {
        let width = field.bounds.width
        guard width > 1 else { return }
        let storage = NSTextStorage(attributedString: attributed)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(
            width: wraps ? width : .greatestFiniteMagnitude,
            height: .greatestFiniteMagnitude
        ))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let bounds = manager.boundingRect(forGlyphRange: glyphs, in: container)
        // NSTextField lays text out top-down even though the view isn't flipped.
        let top = field.isFlipped ? bounds.minY : field.bounds.height - bounds.maxY
        let padded = NSRect(
            x: bounds.minX,
            y: top - revealTopInset,
            width: max(bounds.width, 1),
            height: bounds.height + revealTopInset + revealBottomInset
        )
        // Every enclosing scroller, innermost first: a hit inside a code block
        // has to move the block's horizontal scroller AND the transcript.
        var walker: NSView = field
        while let scroll = walker.enclosingScrollView {
            if let document = scroll.documentView {
                document.scrollToVisible(field.convert(padded, to: document))
            }
            walker = scroll
        }
    }

    private static let revealTopInset: CGFloat = 96 // header pills + find bar
    private static let revealBottomInset: CGFloat = 48

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextField, context: Context) -> CGSize? {
        // Deterministic for every proposal (nil/zero/infinite all measure as a
        // single line) — a mixed nil/measured response can make container layouts
        // oscillate and never converge.
        let maxWidth: CGFloat
        if wraps, let width = proposal.width, width > 0, width.isFinite {
            maxWidth = width
        } else {
            maxWidth = .greatestFiniteMagnitude
        }
        let coordinator = context.coordinator
        if coordinator.cachedAttributed !== attributed || coordinator.cachedWraps != wraps {
            coordinator.cachedAttributed = attributed
            coordinator.cachedWraps = wraps
            coordinator.sizes.removeAll()
        }
        if let cached = coordinator.sizes[maxWidth] {
            return cached
        }
        Self.measurementCount += 1
        // Measure with the same AppKit cell that draws the text. NSString's
        // boundingRect can omit the final line when paragraph spacing is used.
        if coordinator.measurementCell == nil {
            coordinator.measurementCell = nsView.cell?.copy() as? NSTextFieldCell
        }
        guard let cell = coordinator.measurementCell else { return nil }
        cell.attributedStringValue = attributed
        cell.wraps = wraps
        cell.isScrollable = !wraps
        cell.lineBreakMode = wraps ? .byWordWrapping : .byClipping
        let measured = cell.cellSize(forBounds: NSRect(
            x: 0, y: 0, width: maxWidth, height: .greatestFiniteMagnitude
        ))
        let size = CGSize(width: min(ceil(measured.width), maxWidth), height: ceil(measured.height))
        coordinator.sizes[maxWidth] = size
        return size
    }
}

/// Assistant message body: prose sections with document-style selection, plus
/// styled blocks for code, quotes, tables and display math. While streaming, a
/// blinking caret rides the end of the text.
struct AssistantMessageView: View {
    @Environment(\.chatTextSize) private var fontSize
    let text: String
    let rowWidth: CGFloat
    var showCaret = false
    var find: MessageFind?
    /// Delta 4: the fade over just-revealed text. It lands on the LAST segment —
    /// the only one the drain can be appending to.
    var reveal: TextReveal?

    @AppStorage("accentColor") private var accentHex = Theme.defaultAccentHex

    var body: some View {
        let segments = MarkdownRenderer.segments(text)
        let finds = segmentFinds(segments)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                let segmentFind = finds[index].first ?? nil
                let last = index == segments.count - 1
                switch segment {
                case .prose(let prose):
                    // While streaming, the last prose segment carries a steady
                    // (non-blinking) inline caret — a timer-driven blink here would
                    // re-evaluate and re-layout the transcript on every tick.
                    let caret = showCaret && last
                    SelectableText(
                        attributed: MarkdownRenderer.attributedProse(
                            prose,
                            caret: caret ? Theme.nsColor(accentHex) : nil, fontSize: fontSize
                        ),
                        find: segmentFind,
                        // The caret glyph rides the HEAD of the fade rather than
                        // being part of it, so it stays solid.
                        reveal: last ? reveal.map { fade(over: prose, $0, caret: caret ? 1 : 0) } : nil
                    )
                case .code(let language, let content):
                    CodeBlockView(
                        language: language, content: content, find: segmentFind,
                        reveal: last ? reveal.map { fade(over: content, $0, caret: 0) } : nil
                    )
                case .quote(let quote):
                    QuoteBlockView(text: quote, find: segmentFind)
                case .table(let header, let rows, let alignment):
                    TableBlockView(header: header, rows: rows, alignment: alignment, rowWidth: rowWidth, cellFinds: finds[index])
                case .math(let formula):
                    MathBlockView(formula: formula, rowWidth: rowWidth, find: segmentFind)
                case .pasteable(let title, let language, let content):
                    PasteableBlockView(title: title, content: content, language: language, find: segmentFind)
                }
            }
            if showCaret, !(segments.last?.isProse ?? false) {
                BlinkingCaret(color: Theme.color(accentHex))
            }
        }
    }

    /// Fits the drain's fade onto one segment. The stop lengths are counted in
    /// SOURCE characters while the painted string is RENDERED text (markdown
    /// syntax stripped, inline math swapped for attachments), so the head can sit
    /// a few characters off — invisible in a soft tail gradient. Clamping is not
    /// optional though: a head longer than this segment would otherwise bleed the
    /// ramp back across text that settled long ago.
    private func fade(over source: String, _ reveal: TextReveal, caret: Int) -> TextReveal {
        var budget = source.count
        var stops: [TextReveal.Stop] = []
        for stop in reveal.stops {
            guard budget > 0 else { break }
            let length = min(stop.length, budget)
            stops.append(TextReveal.Stop(length: length, alpha: stop.alpha))
            budget -= length
        }
        return TextReveal(stops: stops, trailingSkip: caret)
    }

    /// One highlight context per text view, walked in the same order
    /// `MarkdownRenderer.searchableStrings` counts occurrences — that shared
    /// order is what keeps "7 of 12" pointing at the range actually painted.
    /// Segments with no match yield nil, so their attributed strings stay
    /// identical and the render/measurement caches keep hitting.
    private func segmentFinds(_ segments: [MarkdownRenderer.Segment]) -> [[TextFind?]] {
        guard var cursor = FindCursor(find) else { return segments.map { _ in [nil] } }
        return segments.map { cursor.next(all: MarkdownRenderer.searchableStrings($0)) }
    }
}

/// Blink is a repeat-forever opacity animation — rendered by Core Animation, so
/// it never re-evaluates SwiftUI bodies or triggers layout.
private struct BlinkingCaret: View {
    @Environment(\.chatTextSize) private var fontSize
    let color: SwiftUI.Color
    @State private var dimmed = false

    var body: some View {
        Rectangle()
            .fill(color)
            .frame(width: 1.5, height: fontSize)
            .opacity(dimmed ? 0.1 : 1)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.5).repeatForever(autoreverses: true)) {
                    dimmed = true
                }
            }
    }
}

struct CodeBlockView: View {
    @Environment(\.chatTextSize) private var fontSize
    let language: String?
    let content: String
    var find: TextFind?
    var reveal: TextReveal?

    @State private var copied = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        // Recessed surface (4f): dark = black 35% with the Xcode-dark palette,
        // light = black 5% with the Xcode-light palette — the block recesses in
        // both modes instead of staying a dark slab on a light panel.
        let dark = scheme == .dark
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language ?? "code")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.recessedCaption(dark: dark))
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(content, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.recessedCaption(dark: dark))
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Theme.recessedHeader(dark: dark))
            CodeContent(
                attributed: MarkdownRenderer.highlightedCode(content, language: language, dark: dark, fontSize: fontSize),
                find: find, reveal: reveal
            )
        }
        .background(Theme.recessedFill(dark: dark))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.recessedBorder(dark: dark), lineWidth: 0.5))
        .padding(.vertical, 2)
    }
}

/// Avoid a native scroll view per short snippet in long transcripts.
private struct CodeContent: View {
    let attributed: NSAttributedString
    let find: TextFind?
    var reveal: TextReveal?
    var inset: CGFloat = 10

    var body: some View {
        let text = SelectableText(attributed: attributed, wraps: false, find: find, reveal: reveal)
            .padding(.horizontal, inset)
            .padding(.vertical, 10)
        ViewThatFits(in: .horizontal) {
            text
            HorizontalOverflow { text }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct QuoteBlockView: View {
    @Environment(\.chatTextSize) private var fontSize
    let text: String
    var find: TextFind?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 1)
                .fill(Color.primary.opacity(0.3))
                .frame(width: 2)
            SelectableText(attributed: MarkdownRenderer.attributedProse(text, fontSize: fontSize), find: find)
                .opacity(0.65)
        }
    }
}

/// A small fade at an overflowing edge makes panning discoverable even when
/// macOS hides scroll bars. Remove it as soon as the last glyph is visible.
private struct HorizontalOverflow<Content: View>: View {
    @ViewBuilder var content: () -> Content
    @State private var edges: Edge.Set = []

    var body: some View {
        let scroll = ScrollView(.horizontal, content: content)
            .scrollIndicatorsFlash(onAppear: true)
        if #available(macOS 15, *) {
            scroll.onScrollGeometryChange(for: Edge.Set.self) { geometry in
                var overflow: Edge.Set = []
                if geometry.visibleRect.minX > 1 { overflow.insert(.leading) }
                if geometry.visibleRect.maxX + 1 < geometry.contentSize.width { overflow.insert(.trailing) }
                return overflow
            } action: { _, overflow in
                edges = overflow
            }
            .mask {
                HStack(spacing: 0) {
                    if edges.contains(.leading) {
                        LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: 20)
                    }
                    Color.black
                    if edges.contains(.trailing) {
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 20)
                    }
                }
            }
        } else {
            scroll
        }
    }
}

struct TableBlockView: View {
    @Environment(\.chatTextSize) private var fontSize
    let header: [String]
    let rows: [[String]]
    let alignment: [MarkdownRenderer.ColumnAlignment]
    let rowWidth: CGFloat
    /// One entry per cell, in `MarkdownRenderer.searchableStrings` order.
    var cellFinds: [TextFind?] = []

    var body: some View {
        let table = layout()
        let minimumWidth = table.widths.reduce(0) { $0 + $1 + 20 }
        let grid = Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
            ForEach(table.rows.indices, id: \.self) { row in
                GridRow {
                    ForEach(table.rows[row].indices, id: \.self) { column in
                        let cell = table.rows[row][column]
                        let align = columnAlignment(column)
                        SelectableText(attributed: cell.text, find: cell.find)
                            .frame(minWidth: table.widths[column], alignment: Alignment(horizontal: align, vertical: .top))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .gridColumnAlignment(align)
                    }
                }
                if row < table.rows.count - 1 {
                    Rectangle()
                        .fill(Color.primary.opacity(row == 0 ? 0.2 : 0.1))
                        .frame(height: row == 0 ? 1 : 0.5)
                        .gridCellColumns(table.widths.count)
                }
            }
        }
        .padding(.vertical, 2)
        // Adding a scroller to every small table re-lays out the transcript
        // when the composer grows by a line.
        if minimumWidth > rowWidth {
            HorizontalOverflow { grid.frame(width: minimumWidth) }
        } else {
            grid
        }
    }

    private func columnAlignment(_ column: Int) -> HorizontalAlignment {
        guard alignment.indices.contains(column) else { return .leading }
        switch alignment[column] {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    private typealias Cell = (text: NSAttributedString, find: TextFind?)

    /// Let prose wrap, but keep short values and whole equations intact.
    /// Walk cells once in the same order used by FindCursor.
    private func layout() -> (rows: [[Cell]], widths: [CGFloat]) {
        var widths: [CGFloat] = []
        var index = 0
        let cells = ([header] + rows).enumerated().map { row, values in
            values.enumerated().map { column, value -> Cell in
                let text = MarkdownRenderer.tableCell(value, bold: row == 0, fontSize: fontSize)
                var minimum = min(text.size().width, fontSize * 6)
                text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { attachment, _, _ in
                    if let image = attachment as? NSTextAttachment {
                        minimum = max(minimum, image.bounds.width * 0.8)
                    }
                }
                if widths.count == column { widths.append(0) }
                // NSTextField's borderless label cell still adds 2 pt on each side.
                widths[column] = max(widths[column], ceil(minimum) + 4)
                defer { index += 1 }
                return (text, cellFinds.indices.contains(index) ? cellFinds[index] : nil)
            }
        }
        return (cells, widths)
    }
}

/// Reusable content marked by the model for one-click copying. Shown verbatim
/// (no markdown parsing) — what you see is exactly what the Copy button copies.
///
/// Lifted neutral surface (4c): chat text sits flat on glass, code recesses,
/// pasteables lift — light fill + hairline, clipboard glyph leading: "take
/// this". Accent marks only the action: the Copy capsule.
struct PasteableBlockView: View {
    @Environment(\.chatTextSize) private var fontSize
    let title: String?
    let content: String
    var language: String?
    var find: TextFind?

    @State private var copied = false
    @AppStorage("accentColor") private var accentHex = Theme.defaultAccentHex
    @Environment(\.colorScheme) private var scheme

    private var accent: SwiftUI.Color { Theme.color(accentHex) }

    var body: some View {
        let dark = scheme == .dark
        let detectedLanguage = CodeHighlighting.pasteableLanguage(content, hint: language)
        let isCode = detectedLanguage != nil && detectedLanguage != "plaintext"
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "doc.on.clipboard")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                Text(title ?? "Pasteable")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(content, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(copied ? .white : accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(copied ? accent : accent.opacity(0.16), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Copy this block")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Divider()
                .overlay(Theme.liftedDivider(dark: dark))
            if isCode {
                CodeContent(
                    attributed: MarkdownRenderer.highlightedCode(content, language: detectedLanguage, dark: dark, fontSize: fontSize),
                    find: find, inset: 12
                )
            } else {
                SelectableText(attributed: MarkdownRenderer.pasteableText(content, language: language, dark: dark, fontSize: fontSize), find: find)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
            }
        }
        .background(Theme.liftedFill(dark: dark))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Theme.liftedBorder(dark: dark), lineWidth: 0.5)
        )
        .padding(.vertical, 2)
    }
}

extension MarkdownRenderer.Formula {
    func displayImage(fontSize: CGFloat) -> NSImage? {
        guard let latex else { return nil }
        return MarkdownRenderer.mathImage(latex, fontSize: fontSize * 1.25, display: true)
    }
}

struct MathBlockView: View {
    @Environment(\.chatTextSize) private var fontSize
    let formula: MarkdownRenderer.Formula
    let rowWidth: CGFloat
    let find: TextFind?

    var body: some View {
        if let image = formula.displayImage(fontSize: fontSize) {
            // Fit modest overflow, keeping at least 70% of the display size.
            // Longer equations stay full size and scroll horizontally.
            Group {
                if image.size.width * 0.7 <= rowWidth {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(image.size, contentMode: .fit)
                        .frame(maxWidth: image.size.width)
                } else {
                    HorizontalOverflow { Image(nsImage: image).fixedSize() }
                        .help("Scroll horizontally to see the rest of the equation")
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .accessibilityLabel(formula.source)
        } else {
            SelectableText(attributed: MarkdownRenderer.plain(formula.source, monospaced: true, size: fontSize), find: find)
        }
    }
}
