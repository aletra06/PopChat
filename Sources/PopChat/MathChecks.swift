import AppKit

let mathExample = #"""
For a quadratic equation

\[
ax^2+bx+c=0,\quad a\ne0,
\]

the quadratic formula is

\[
x=\frac{-b\pm\sqrt{b^2-4ac}}{2a}.
\]

The \(\pm\) means there can be two solutions.
"""#

let boxedMathExample = #"""
The centre is

$$\boxed{(1,2)}$$

and the radius is

$$\boxed{2}.$$

Inline: \(\boxed{x^2}\). Nested fractions and scripts:

$$\frac{\boxed{1}}{\sqrt{\boxed{2}}}+\boxed{\frac{x+1}{\boxed{y}}}_{n}^{2}.$$
"""#

let mathCompatibilityExample = #"""
For all real \(x\), use the second form:

$$\arctan(x)=\operatorname{sgn}(x)\arccos\left(\frac{1}{\sqrt{1+x^2}}\right).$$
"""#

let wideMathExample = #"""
**Inline.** We have \(\operatorname{Var}(aX+bY)=a^2\operatorname{Var}(X)+b^2\operatorname{Var}(Y)+2ab\operatorname{Cov}(X,Y)\). This holds for finite variances.

**Display.**

\[
\operatorname{Var}(aX+bY)=a^2\operatorname{Var}(X)+b^2\operatorname{Var}(Y)+2ab\operatorname{Cov}(X,Y).
\]

| Quantity | Expression | Value |
|---|---|---:|
| Mean | \(E[X]=\frac16(1+2+3+4+5+6)\) | 3.5 |
| Variance | \(E[X^2]-E[X]^2\) | \(35/12\) |

| Outcome | 1 | 2 | 3 | 4 | 5 | 6 |
|---|---:|---:|---:|---:|---:|---:|
| Probability | 16.7% | 16.7% | 16.7% | 16.7% | 16.7% | 16.7% |

> Independent variables have \(\operatorname{Cov}(X,Y)=0\).
"""#

let formattingExample = #"""
## A fair die

The **expected value** is \(\frac{7}{2}\). For $x > 0$, compare $x + 1$ with $x - 1$.

1. List the outcomes.
   - Each has probability \(\tfrac16\).
   - The prize is $5 or $10.
2. Compute the mean.

\[
\mathbb{E}[X]=\sum_{k=1}^{6}k\,P(X=k)=\frac{1+2+3+4+5+6}{6}=\frac72
\].

| Value | Formula | Code |
| :--- | :---: | ---: |
| **Norm** | $\left|x\right|$ | `a | b` |
| A \| B | \(P(A|B)\) | `p` |

\begin{align*}
2x + 1 &= 8 \\
x &= \tfrac72
\end{align*}

Keep `$x$` literal. The answer is **\(\boxed{3.5}\)**.
"""#

@MainActor
func runMathChecks() -> Never {
    var log = CheckLog()
    func equations(_ source: String) -> [String] {
        MarkdownRenderer.segments(source).compactMap {
            if case .math(let formula) = $0 { return formula.latex }
            return nil
        }
    }
    func attachments(_ text: NSAttributedString) -> [NSTextAttachment] {
        var found: [NSTextAttachment] = []
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            if let attachment = value as? NSTextAttachment { found.append(attachment) }
        }
        return found
    }
    let display = equations(mathExample)
    log.check("named operator from arctangent screenshot renders", MarkdownRenderer.mathImage(
        #"\arctan(x)=\operatorname{sgn}(x)\arccos\left(\frac{1}{\sqrt{1+x^2}}\right)."#,
        fontSize: 22.5, display: true) != nil)
    log.check("quadratic answer contains both display equations", display.count == 2)
    log.check("fractions, roots and inequality render", display.allSatisfy {
        MarkdownRenderer.mathImage($0, fontSize: 22.5, display: true) != nil
    })
    log.check("single-line bracket math", equations(#"\[x^2\]"#) == ["x^2"])
    log.check("both dollar block forms still work", equations("$$x^2$$\n$$\nx+1\n$$") == ["x^2", "x+1"])
    let trailing = MarkdownRenderer.segments(#"\[x^2\] After the equation."#)
    log.check("text after a display delimiter survives", trailing.flatMap(MarkdownRenderer.searchableStrings).joined().contains("After the equation."))
    log.check("fences and pasteable blocks stay literal", equations("```latex\n\\[x^2\\]\n```\n<pasteable>\n$$x^2$$\n</pasteable>").isEmpty)
    for raw in [#"\[\frac{1}{x"#, #"\[\notARealCommand{x}\]."#, "$$a+b"] {
        log.check("raw display fallback keeps original delimiters and remains searchable",
                  MarkdownRenderer.segments(raw).flatMap(MarkdownRenderer.searchableStrings) == [raw])
    }
    let interrupted = "\\[\nx_1+\n\n**After**\n\n$$y$$"
    log.check("an incomplete display cannot swallow later paragraphs",
              MarkdownRenderer.segments(interrupted).flatMap(MarkdownRenderer.searchableStrings) == ["\\[\nx_1+", "After"]
              && equations(interrupted) == ["y"])

    let prose = MarkdownRenderer.attributedProse(#"🧮 Café: \(\pm\), $x^2$ and \(\frac{1}{2}\)."#, fontSize: 18)
    log.check("mixed inline forms render after Unicode", attachments(prose).count == 3 && prose.string.hasPrefix("🧮 Café:"))
    log.check("inline symbol from screenshot renders", attachments(MarkdownRenderer.attributedProse(#"The \(\pm\) means there can be two solutions."#)).count == 1)
    log.check("inline code stays literal", attachments(MarkdownRenderer.attributedProse(#"`\(x\)` and ``$x$ ` literal``"#)).isEmpty)
    log.check("escaped delimiters stay literal", attachments(MarkdownRenderer.attributedProse(#"\\(x\\) and \$x\$"#)).isEmpty)
    log.check("prices stay literal", attachments(MarkdownRenderer.attributedProse("Costs $5 and $10 today.")).isEmpty)
    let prices = #"Budget $5-$10, then $20 or $25. Solve $x + 1$ for $x > 0$."#
    let priced = MarkdownRenderer.attributedProse(prices)
    log.check("spaced arithmetic and inequalities render alongside prices",
              priced.string.hasPrefix("Budget $5-$10, then $20 or $25.") && attachments(priced).count == 2)
    let variableWidth = attachments(MarkdownRenderer.attributedProse(#"\(x\)"#, fontSize: 25)).first?.bounds.width ?? 0
    for text in [MarkdownRenderer.attributedProse(#"Use \(x+1\) if $x > 0$."#, fontSize: 25),
                 MarkdownRenderer.tableCell(#"$x + 1$ and \(x > 0\)"#, fontSize: 25),
                 MarkdownRenderer.attributedReasoning(#"Try \(x = 2\) or \(x\leq 1\)."#, fontSize: 25)] {
        let images = attachments(text)
        log.check("inline attachments include the operator and right hand side",
                  variableWidth > 0 && images.count == 2 && images.allSatisfy { $0.bounds.width > 2 * variableWidth })
    }
    log.check("dollar escapes in math stay in their expression",
              attachments(MarkdownRenderer.attributedProse(#"Cost $x + \$5$ and \(\$7\)."#)).count == 2)
    log.check("multiline inline math keeps TeX intact",
              attachments(MarkdownRenderer.attributedProse("Use \\(a +\n b\\) here.")).count == 1)
    let partial = #"Find \(\frac{1}{x_1"#
    log.check("unfinished inline input preserves the original delimiters",
              MarkdownRenderer.attributedProse(partial).string == partial)
    let aligned = #"\begin{align*}x&=1\\y&=2\end{align*}"#
    log.check("standalone AMS environments render as displays",
              equations(aligned) == [aligned] && MarkdownRenderer.mathImage(aligned, fontSize: 20, display: true) != nil)
    log.check("punctuation belongs to the equation, subsequent prose stays separate",
              equations(#"\[x^2\]. Next."#) == ["x^2."] &&
              MarkdownRenderer.segments(#"\[x^2\]. Next."#).flatMap(MarkdownRenderer.searchableStrings) == ["Next."])
    log.check("ordinary parentheses and brackets stay text", attachments(MarkdownRenderer.attributedProse("(hello) and [world]")).isEmpty)
    log.check("unsupported commands preserve original source", MarkdownRenderer.attributedProse(#"Keep \(\notARealCommand{x}\) visible."#).string.contains(#"\(\notARealCommand{x}\)"#))
    log.check("table math renders", attachments(MarkdownRenderer.tableCell(#"\(x^2\) and $y$"#)).count == 2)
    log.check("less-than sign renders in a table cell",
              attachments(MarkdownRenderer.tableCell(#"\(<0\)"#)).count == 1)
    let mixed = MarkdownRenderer.segments(formattingExample)
    let table = mixed.first { if case .table = $0 { return true }; return false }
    if let table {
        let cells = MarkdownRenderer.searchableStrings(table)
        log.check("math, code and escaped pipes stay in their table cells",
                  cells == ["Value", "Formula", "Code", "Norm", "\u{fffc}", "a | b", "A | B", "\u{fffc}", "p"])
    } else { log.check("mixed table is recognized", false) }
    let bold = MarkdownRenderer.tableCell("**Norm**")
    let code = MarkdownRenderer.tableCell("`x`")
    log.check("table emphasis and code use native font traits",
              (bold.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold) == true &&
              (code.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.isFixedPitch == true)
    let noBorders = MarkdownRenderer.segments("A | B\n:---|---:\n$x$ | `y`\n\nAfter")
    log.check("tables can omit outside pipes", noBorders.flatMap(MarkdownRenderer.searchableStrings) == ["A", "B", "\u{fffc}", "y", "After"])
    let nested = MarkdownRenderer.attributedProse("1. First\n   - Red\n   - Green\n2. Last").string
    log.check("inner list markers survive inside an ordered list", nested == "1. First\n•  Red\n•  Green\n2. Last")
    let fenced = MarkdownRenderer.segments("````md\n```tex\n$$x$$\n```\n````\n~~~tex\n\\[y\\]\n~~~")
    log.check("long and tilde fences keep nested math literal",
              fenced.flatMap(MarkdownRenderer.searchableStrings) == ["```tex\n$$x$$\n```", #"\[y\]"#])
    log.check("display delimiters embedded in prose render", attachments(MarkdownRenderer.attributedProse(#"Answer: $$\dfrac{1}{2}$$ and \[\boxed{2}\]."#)).count == 2)
    let mathTable = MarkdownRenderer.segments("| Quantity | Value |\n| --- | --- |\n| Conditional | $P(A|B)$ |\n| Norm | \\(\\left|x\\right|\\) |")
    if case .table(let header, let rows, _) = mathTable.first {
        log.check("math pipes do not split table cells", header.count == 2 && rows.count == 2 && rows.allSatisfy { $0.count == 2 }
            && rows.allSatisfy { attachments(MarkdownRenderer.tableCell($0[1])).count == 1 })
    } else {
        log.check("math pipes do not split table cells", false)
    }
    log.check("boxed screenshot equations and nested boxes render", equations(boxedMathExample).allSatisfy {
        MarkdownRenderer.mathImage($0, fontSize: 22.5, display: true) != nil
    })
    log.check("boxed inline and table math render", attachments(MarkdownRenderer.attributedProse(#"Centre $\boxed{(1,2)}$ and radius \(\boxed{2}\)."#)).count == 2
        && attachments(MarkdownRenderer.tableCell(#"\(\boxed{x}\)"#)).count == 1)
    log.check("boxed code stays literal", attachments(MarkdownRenderer.attributedProse(#"`\(\boxed{x}\)`"#)).isEmpty)
    let box = MarkdownRenderer.mathImage(#"\boxed{(1,2)}"#, fontSize: 18, display: true)
    let unboxed = MarkdownRenderer.mathImage("(1,2)", fontSize: 18, display: true)
    log.check("box reserves room for its frame", (box?.size.width ?? 0) > (unboxed?.size.width ?? 0)
        && (box?.size.height ?? 0) > (unboxed?.size.height ?? 0))
    let scriptBox = MarkdownRenderer.mathImage(#"\boxed{(1,2)}_{n}^{2}"#, fontSize: 18, display: true)
    log.check("scripts reserve space outside the box", (scriptBox?.size.width ?? 0) > (box?.size.width ?? 0)
        && (scriptBox?.size.height ?? 0) > (box?.size.height ?? 0))
    let largeBox = MarkdownRenderer.mathImage(#"\boxed{(1,2)}"#, fontSize: 36, display: true)
    log.check("box and contents scale with text size", abs((largeBox?.size.width ?? 0) - 2 * (box?.size.width ?? 0)) < 0.01
        && abs((largeBox?.size.height ?? 0) - 2 * (box?.size.height ?? 0)) < 0.01)
    log.check("empty and colored boxes render", [#"\boxed{}"#, #"\boxed{\color{red}{x}}"#].allSatisfy {
        MarkdownRenderer.mathImage($0, fontSize: 18, display: true) != nil
    })
    log.check("malformed boxed input preserves its source", [#"\boxed{x"#, #"\boxed{\unknown{x}}"#, #"\boxedOther{x}"#].allSatisfy {
        let source = "\\(" + $0 + "\\)"
        return MarkdownRenderer.mathImage($0, fontSize: 18, display: true) == nil
            && MarkdownRenderer.attributedProse(source).string == source
    })
    log.check("reasoning math renders", attachments(MarkdownRenderer.attributedReasoning(#"Use \(x^2\)."#)).count == 1)
    let small = attachments(MarkdownRenderer.attributedProse(#"\(x^2\)"#, fontSize: 12)).first
    let large = attachments(MarkdownRenderer.attributedProse(#"\(x^2\)"#, fontSize: 24)).first
    log.check("inline math follows text size", (large?.bounds.height ?? 0) > (small?.bounds.height ?? 0))
    checkMathCompatibility(&log)
    for example in [mathExample, boxedMathExample, mathCompatibilityExample, formattingExample] {
        for length in 0...example.count {
            for segment in MarkdownRenderer.segments(String(example.prefix(length))) {
                switch segment {
                case .prose(let source): _ = MarkdownRenderer.attributedProse(source)
                case .math(let formula):
                    if let latex = formula.latex { _ = MarkdownRenderer.mathImage(latex, fontSize: 18, display: true) }
                default: break
                }
            }
        }
    }
    log.check("every streamed prefix renders without crashing", true)
    log.finish()
}
