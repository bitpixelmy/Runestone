@testable import Runestone
import TestTreeSitterLanguages
import XCTest

/// Relay patch: injected layers are matched by language and position across edits. After every edit
/// in a long random sequence, the captures must equal those of a fresh parse of the same text.
final class InjectionLayerReuseTests: XCTestCase {
    private struct Capture: Equatable, CustomStringConvertible {
        let name: String
        let location: Int
        let length: Int
        var description: String { "\(name)@\(location)+\(length)" }
    }

    func testRandomEditsMatchFreshParse() {
        let javaScript = TreeSitterLanguage(tree_sitter_javascript(),
                                            highlightsQuery: .init(string: "(number) @number (identifier) @variable (string) @string"))
        let html = TreeSitterLanguage(tree_sitter_html(), highlightsQuery: .init(string: "(tag_name) @tag (text) @text"),
                                      injectionsQuery: .init(string: """
        ((script_element (raw_text) @injection.content) (#set! injection.language "javascript"))
        """))
        let provider = Provider(language: javaScript)
        let blocks = (0..<40).map { "<p>para \($0)</p>\n<script>let v\($0) = \($0); f(\"s\($0)\");</script>\n" }
        let stringView = StringView(string: blocks.joined())
        let lineManager = LineManager(stringView: stringView)
        lineManager.rebuild()
        let parser = TreeSitterParser(encoding: .preferredUTF16)
        let delegate = MockTreeSitterParserDelegate()
        delegate.string = stringView.string
        parser.delegate = delegate
        let layer = TreeSitterLanguageLayer(language: html.internalLanguage, languageProvider: provider,
                                            parser: parser, stringView: stringView, lineManager: lineManager)
        layer.parse(stringView.string, predicateStringView: stringView)
        let editor = TextEditHelper(stringView: stringView, lineManager: lineManager, lineEndings: .lf)

        func captures(of layer: TreeSitterLanguageLayer, in view: StringView, range: NSRange? = nil) -> [Capture] {
            layer.captures(in: ByteRange(utf16Range: range ?? NSRange(location: 0, length: view.string.length)))
                .map { Capture(name: $0.name, location: $0.byteRange.location.value, length: $0.byteRange.length.value) }
                .sorted { ($0.location, $0.length, $0.name) < ($1.location, $1.length, $1.name) }
        }

        func freshCaptures(range: NSRange? = nil) -> [Capture] {
            let view = StringView(string: stringView.string as String)
            let lines = LineManager(stringView: view)
            lines.rebuild()
            let freshParser = TreeSitterParser(encoding: .preferredUTF16)
            let freshDelegate = MockTreeSitterParserDelegate()
            freshDelegate.string = view.string
            freshParser.delegate = freshDelegate
            let fresh = TreeSitterLanguageLayer(language: html.internalLanguage, languageProvider: provider,
                                                parser: freshParser, stringView: view, lineManager: lines)
            fresh.parse(view.string, predicateStringView: view)
            return captures(of: fresh, in: view, range: range)
        }

        var generator = SplitMix64(seed: 42)
        let insertions = ["x", "9", " ", "\n", "<b>", "</script>", "<script>let n = 7;", "<script>", "\"", "é😀", "<!--", "-->"]
        for step in 0..<1000 {
            let length = stringView.string.length
            let location = Int(generator.next() % UInt64(length + 1))
            let deleteLength = generator.next() % 3 == 0 ? Int(generator.next() % 12) : 0
            var range = NSRange(location: location, length: min(deleteLength, length - location))
            range = (stringView.string as NSString).rangeOfComposedCharacterSequences(for: range)
            let text = insertions[Int(generator.next() % UInt64(insertions.count))]
            let change = editor.replaceText(in: range, with: text).textChange
            delegate.string = stringView.string
            _ = layer.apply(TreeSitterInputEdit(
                startByte: change.byteRange.location,
                oldEndByte: change.byteRange.upperBound,
                newEndByte: change.byteRange.location + change.bytesAdded,
                startPoint: TreeSitterTextPoint(change.startLinePosition),
                oldEndPoint: TreeSitterTextPoint(change.oldEndLinePosition),
                newEndPoint: TreeSitterTextPoint(change.newEndLinePosition)))
            // Highlighting asks for one line at a time: check a random slice too.
            let sliceStart = Int(generator.next() % UInt64(stringView.string.length + 1))
            let slice = NSRange(location: sliceStart,
                                length: min(Int(generator.next() % 120) + 1, stringView.string.length - sliceStart))
            let check = step % 2 == 0 ? nil : slice
            let incremental = captures(of: layer, in: stringView, range: check)
            let expected = freshCaptures(range: check)
            if incremental != expected {
                XCTFail("step \(step): captures differ after replacing \(range) with \(text.debugDescription)\n"
                        + "missing: \(expected.filter { !incremental.contains($0) }.prefix(5))\n"
                        + "extra: \(incremental.filter { !expected.contains($0) }.prefix(5))")
                return
            }
        }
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
