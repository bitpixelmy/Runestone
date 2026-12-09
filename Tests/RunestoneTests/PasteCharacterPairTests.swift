@_spi(RelayTesting) @testable import Runestone
import XCTest

/// Relay: pasted text is literal. Paste asks the same shouldChangeText question as typing, so a pasted "["
/// used to open a pair ("[]") and a pasted ")" before ")" was dropped.
final class PasteCharacterPairTests: XCTestCase {
    private struct Pair: CharacterPair {
        let leading: String
        let trailing: String
    }

    @MainActor
    func testPastedPairCharactersAreLiteral() {
        let textView = TextView()
        textView.characterPairs = [Pair(leading: "[", trailing: "]"), Pair(leading: "(", trailing: ")")]
        textView.text = "a)"
        textView.selectedRange = NSRange(location: 1, length: 0)
        textView.paste(string: "[")
        XCTAssertEqual(textView.text, "a[)")
        textView.paste(string: ")")
        XCTAssertEqual(textView.text, "a[))")
        textView.insertText("(")
        XCTAssertEqual(textView.text, "a[)())", "typing still pairs")
    }
}
