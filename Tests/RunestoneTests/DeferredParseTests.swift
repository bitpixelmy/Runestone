@testable import Runestone
import TestTreeSitterLanguages
import XCTest

/// Relay patch: root re-parses run in the background. Edits keep arriving while a parse runs; once
/// all parsing settles, captures must equal those of a fresh parse of the same text.
final class DeferredParseTests: XCTestCase {
    private struct Capture: Equatable, CustomStringConvertible {
        let name: String
        let location: Int
        let length: Int
        var description: String { "\(name)@\(location)+\(length)" }
    }

    @MainActor
    func testRandomEditsWithBackgroundParsingConverge() {
        let javaScript = TreeSitterLanguage(tree_sitter_javascript(),
                                            highlightsQuery: .init(string: "(number) @number (identifier) @variable (string) @string"))
        let html = TreeSitterLanguage(tree_sitter_html(), highlightsQuery: .init(string: "(tag_name) @tag (text) @text (comment) @comment"),
                                      injectionsQuery: .init(string: """
        ((script_element (raw_text) @injection.content) (#set! injection.language "javascript"))
        """))
        let provider = Provider(language: javaScript)
        let blocks = (0..<60).map { "<p>para \($0)</p>\n<script>let v\($0) = \($0); f(\"s\($0)\");</script>\n" }
        let stringView = StringView(string: blocks.joined())
        let lineManager = LineManager(stringView: stringView)
        lineManager.rebuild()
        let bytes = Bytes(stringView: stringView)
        let mode = TreeSitterInternalLanguageMode(language: html.internalLanguage, languageProvider: provider,
                                                  stringView: stringView, lineManager: lineManager)
        mode.delegate = bytes
        mode.forceDeferredParsing = true
        let gate = DispatchSemaphore(value: 0)
        mode.backgroundParseGate = gate
        var asyncLineUpdates = 0
        var replayedOntoRunningParse = 0
        mode.linesChangedAsynchronously = { changes in
            asyncLineUpdates += 1
            for line in changes.editedLines {
                XCTAssertLessThanOrEqual(line.location, stringView.string.length, "Redrawn lines must exist")
            }
        }
        mode.parse(stringView.string)
        let editor = TextEditHelper(stringView: stringView, lineManager: lineManager, lineEndings: .lf)

        func captures(_ list: [TreeSitterCapture]) -> [Capture] {
            list.map { Capture(name: $0.name, location: $0.byteRange.location.value, length: $0.byteRange.length.value) }
                .sorted { ($0.location, $0.length, $0.name) < ($1.location, $1.length, $1.name) }
        }
        func fullRange(_ view: StringView) -> ByteRange {
            ByteRange(utf16Range: NSRange(location: 0, length: view.string.length))
        }
        func freshCaptures() -> [Capture] {
            let view = StringView(string: stringView.string as String)
            let lines = LineManager(stringView: view)
            lines.rebuild()
            let fresh = TreeSitterInternalLanguageMode(language: html.internalLanguage, languageProvider: provider,
                                                       stringView: view, lineManager: lines)
            fresh.parse(view.string)
            return captures(fresh.captures(in: fullRange(view)))
        }
        func settle() {
            let deadline = Date().addingTimeInterval(10)
            while mode.hasPendingParse && Date() < deadline {
                gate.signal()
                RunLoop.main.run(until: Date().addingTimeInterval(0.002))
            }
            XCTAssertFalse(mode.hasPendingParse, "Background parsing must finish")
        }

        var generator = SplitMix64(seed: 7)
        let insertions = ["x", "9", " ", "\n", "<b>", "</script>", "<script>let n = 7;", "<script>", "\"", "é😀", "<!--", "-->", "</p>"]
        for step in 0..<600 {
            let length = stringView.string.length
            let location = Int(generator.next() % UInt64(length + 1))
            let deleteLength = generator.next() % 3 == 0 ? Int(generator.next() % 12) : 0
            var range = NSRange(location: location, length: min(deleteLength, length - location))
            range = (stringView.string as NSString).rangeOfComposedCharacterSequences(for: range)
            let text = insertions[Int(generator.next() % UInt64(insertions.count))]
            let change = editor.replaceText(in: range, with: text).textChange
            _ = mode.textDidChange(change)
            // Let the main queue start a parse (it waits at the gate, so later edits pile onto it),
            // and now and then let one parse run to completion.
            RunLoop.main.run(until: Date())
            if generator.next() % 4 == 0 {
                gate.signal()
                RunLoop.main.run(until: Date().addingTimeInterval(0.003))
                replayedOntoRunningParse += mode.hasPendingParse ? 1 : 0
            }
            if step % 50 == 49 {
                settle()
                let incremental = captures(mode.captures(in: fullRange(stringView)))
                let expected = freshCaptures()
                if incremental != expected {
                    XCTFail("step \(step): captures differ after settling\n"
                            + "missing: \(expected.filter { !incremental.contains($0) }.prefix(5))\n"
                            + "extra: \(incremental.filter { !expected.contains($0) }.prefix(5))")
                    return
                }
            }
        }
        XCTAssertGreaterThan(asyncLineUpdates, 0)
        XCTAssertGreaterThan(replayedOntoRunningParse, 0)
        // Leave no parse blocked at the gate.
        mode.backgroundParseGate = nil
        for _ in 0..<1000 { gate.signal() }
    }
}

extension DeferredParseTests {
    /// Edits made while the first asynchronous parse runs are queued, not blocking, and replayed.
    @MainActor
    func testEditsDuringInitialParseAreReplayed() {
        for wired in [true, false] {
            for seed in UInt64(1)...UInt64(12) {
                runInitialParseScenario(seed: seed, wired: wired)
            }
        }
    }

    @MainActor
    private func runInitialParseScenario(seed: UInt64, wired: Bool) {
        let javaScript = TreeSitterLanguage(tree_sitter_javascript(),
                                            highlightsQuery: .init(string: "(number) @number (identifier) @variable (string) @string"))
        let html = TreeSitterLanguage(tree_sitter_html(), highlightsQuery: .init(string: "(tag_name) @tag (text) @text (comment) @comment"),
                                      injectionsQuery: .init(string: """
        ((script_element (raw_text) @injection.content) (#set! injection.language "javascript"))
        """))
        let provider = Provider(language: javaScript)
        let blocks = (0..<80).map { "<p>para \($0)</p>\n<script>let v\($0) = \($0);</script>\n" }
        let stringView = StringView(string: blocks.joined())
        let lineManager = LineManager(stringView: stringView)
        lineManager.rebuild()
        let bytes = Bytes(stringView: stringView)
        let mode = TreeSitterInternalLanguageMode(language: html.internalLanguage, languageProvider: provider,
                                                  stringView: stringView, lineManager: lineManager)
        mode.delegate = bytes
        if wired {
            mode.linesChangedAsynchronously = { _ in }
        }
        let editor = TextEditHelper(stringView: stringView, lineManager: lineManager, lineEndings: .lf)
        var completed: Bool?
        mode.parse(stringView.string) { completed = $0 }
        // The completion is delivered on the main queue, so every edit below lands mid-parse.
        var generator = SplitMix64(seed: seed)
        let insertions = ["x", "9", "\n", "<script>let n = 7;", "</script>", "<!--", "-->", "é😀", ""]
        for _ in 0..<Int(generator.next() % 8 + 1) {
            let length = stringView.string.length
            let location = Int(generator.next() % UInt64(length + 1))
            let deleteLength = generator.next() % 2 == 0 ? Int(generator.next() % 20) : 0
            var range = NSRange(location: location, length: min(deleteLength, length - location))
            range = (stringView.string as NSString).rangeOfComposedCharacterSequences(for: range)
            let change = editor.replaceText(in: range, with: insertions[Int(generator.next() % UInt64(insertions.count))]).textChange
            XCTAssertTrue(mode.textDidChange(change).editedLines.isEmpty, "Edits during the first parse are queued")
        }
        let deadline = Date().addingTimeInterval(10)
        while (completed == nil || mode.hasPendingParse) && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
        XCTAssertEqual(completed, true, "seed \(seed)")

        let view = StringView(string: stringView.string as String)
        let lines = LineManager(stringView: view)
        lines.rebuild()
        let fresh = TreeSitterInternalLanguageMode(language: html.internalLanguage, languageProvider: provider,
                                                   stringView: view, lineManager: lines)
        fresh.parse(view.string)
        let range = ByteRange(utf16Range: NSRange(location: 0, length: view.string.length))
        func key(_ list: [TreeSitterCapture]) -> [String] {
            list.map { "\($0.name)@\($0.byteRange.location.value)+\($0.byteRange.length.value)" }.sorted()
        }
        let actual = key(mode.captures(in: range)), expected = key(fresh.captures(in: range))
        XCTAssertEqual(actual, expected, "seed \(seed) wired \(wired): missing \(expected.filter { !actual.contains($0) }.prefix(4)) extra \(actual.filter { !expected.contains($0) }.prefix(4))")
    }
}

private final class Bytes: TreeSitterLanguageModeDelegate {
    let stringView: StringView
    init(stringView: StringView) { self.stringView = stringView }
    func treeSitterLanguageMode(_ languageMode: TreeSitterInternalLanguageMode, bytesAt byteIndex: ByteCount) -> TreeSitterTextProviderResult? {
        guard byteIndex.value >= 0 && byteIndex < stringView.string.byteCount else { return nil }
        let endByte = min(byteIndex + ByteCount(4_096), stringView.string.byteCount)
        guard let result = stringView.bytes(in: ByteRange(from: byteIndex, to: endByte)) else { return nil }
        return TreeSitterTextProviderResult(bytes: result.bytes, length: UInt32(result.length.value))
    }
}

private struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

private final class Provider: TreeSitterLanguageProvider {
    let language: TreeSitterLanguage
    init(language: TreeSitterLanguage) { self.language = language }
    func treeSitterLanguage(named languageName: String) -> TreeSitterLanguage? {
        languageName == "javascript" ? language : nil
    }
}
