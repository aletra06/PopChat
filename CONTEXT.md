# Fork context

Opening PopChat and listing history are read-only operations on saved chats. Older builds deleted all but the 50 newest chats during these reads. Keep history and search available for every saved conversation. Run `--smoke-persist` to check this in an isolated store, including forks and explicit deletion.

This fork adds readable chat text for high-resolution Mac displays. The upstream repository is `lec77/PopChat`; this fork is `aletra06/PopChat`.

`ChatTextSize` stores the size in UserDefaults. `ChatView` observes it and passes it through the SwiftUI environment, including through the existing Equatable message rows. Text render caches include the size. The composer updates its native font without replacing its text, preserving selection and IME composition.

The setting covers messages, reasoning, code, tables, math and the composer. Toolbar controls keep their existing sizes. `FloatingPanel` handles the shortcuts only inside the chat window, using characters to support different keyboard layouts.

The composer opts out of macOS Writing Tools with `writingToolsBehavior = .none` on macOS 15 and later. This applies to both compact and expanded input without changing system-wide Siri settings.

Compact composer controls share a center alignment guide with the last visible text line. The native text view reports both total height and single-line height, so the controls stay centered as font size changes without scaling the icons or replacing the editor.

Window placement uses an explicit default, initially migrated from the old remembered position. The anchor stores the display ID, horizontal center relative to the display, and distance below its usable top edge. Only the first show after app startup restores it. Hiding, reopening, and creating new chats preserve the current session position; dragging alone never overwrites the default. The underlined action below the composer saves a new default. During header drags, noninteractive guide windows show the default outline and a vertical display centerline when snapped. Default snapping enters within 18 pt and releases past 30 pt; centerline snapping uses 12/22 pt. Pointer movement is measured from the original unsnapped frame so either target can be left smoothly. Missing displays fall back to an available screen without overwriting the saved anchor. Display changes during a session move the window only if it is no longer reachable.

Sending a prompt or hiding the panel dismisses the default-location action for the current position. Reopening keeps it dismissed; only dragging again makes it available at a new position.

Math uses bundled MathJax in JavaScriptCore, with AppKit drawing its SVG output. Rendering works offline without a web view. Display equations accept `$$...$$`, `\[...\]` and standalone AMS environments such as `align*`. Inline equations accept `$...$` and `\(...\)`, including in tables. MathJax must emit a single SVG per expression. With browser line breaks enabled, a native attachment could show only the part before the first operator.

`MarkdownSyntax.swift` separates block parsing from the AppKit and SwiftUI rendering in `MarkdownText.swift`. Prose and tables share the scanner for equations, code spans and escapes. Code fences and copyable cards stay literal. Unsupported and unfinished equations retain their original delimiters. Inline attachments fit the line width, and display equations and tables can scroll horizontally when too wide. The `formatting` and `math-wide` transcript shots exercise these interactions.

The generated renderer and font outlines live in `Sources/PopChat/Resources/MathJax`. Normal Swift builds use these checked-in resources. Read `Tools/MathRenderer/README.md` before changing the math packages or rebuilding the JavaScript bundle. `--smoke-math` checks common model output, native image pixels, source fallback and streaming prefixes.

Code highlighting uses HighlighterSwift with bundled highlight.js grammars and Atom One light/dark themes. Fenced blocks use their language tag. Copyable cards accept `<pasteable title="Label" language="python">`; older cards recognize clear Python, Swift, JavaScript, shell and JSON structures. Unmarked prose and `language="text"` cards stay plain. Highlighting preserves source characters and the Copy action. Code cards scroll horizontally to preserve indentation. Render caches include language, appearance and text size; blocks over 64 KiB fall back to monospaced text to bound parsing work.

`SelectableText` measures with a copy of its native text-field cell. Attributed-string `boundingRect` undercounted line height and could clip the final line. Keep the per-width and attributed-string identity cache; `--shot code` checks that the final glyph fits.

Upstream update checks only notify; they do not install anything. Installing an upstream release would replace these additions. To update this version, merge upstream changes into this fork and rebuild.

The Codex provider reads models and reasoning efforts from the installed app-server, preserving its catalog order. Auto-detection prefers Codex bundled with the ChatGPT or Codex desktop app before standalone CLI locations. An explicit path in Settings still wins. If the picker is missing new models, check that path and the installed Codex version. Do not add guessed model IDs to the live catalog.

When Codex is selected, PopChat prepares one app-server at launch and when the panel opens. Warm-up initializes the protocol and reads the signed-in account. Each send starts its own ephemeral thread with the selected model, effort and history. After a successful turn, PopChat unsubscribes from that thread and keeps the process for up to 15 idle minutes. Stop, timeout and failed cleanup retire the child. Changing the Codex path or web search setting requires a new process. A stale connection can fall back to a fresh launch before sending the prompt. Never replay a submitted turn.
