@testable import Runestone
import RunestoneEngine
import XCTest

/// `translatedOutsideEdit` follows tree-sitter's point_add/point_sub. Runestone counts a lone CR as a
/// line break and tree-sitter does not, so a range's points can lie "before" the edit's end point even
/// though its bytes come after it. That used to trap with an unsigned underflow (found by Relay's
/// editing fuzz test on a Markdown file with CR line endings).
final class TreeSitterTextRangeTests: XCTestCase {
    private func point(_ row: UInt32, _ column: UInt32) -> TreeSitterTextPoint {
        TreeSitterTextPoint(row: row, column: column)
    }

    private func edit(oldEnd: TreeSitterTextPoint, newEnd: TreeSitterTextPoint,
                      start: Int, oldEndByte: Int, newEndByte: Int) -> TreeSitterInputEdit {
        TreeSitterInputEdit(startByte: ByteCount(start), oldEndByte: ByteCount(oldEndByte), newEndByte: ByteCount(newEndByte),
                            startPoint: point(0, 0), oldEndPoint: oldEnd, newEndPoint: newEnd)
    }

    func testShiftsRangeOnTheEditsLastLine() {
        let range = TreeSitterTextRange(startPoint: point(2, 10), endPoint: point(2, 20), startByte: ByteCount(30), endByte: ByteCount(40))
        let shifted = range.translatedOutsideEdit(edit(oldEnd: point(2, 5), newEnd: point(2, 8), start: 20, oldEndByte: 25, newEndByte: 28))
        XCTAssertEqual(shifted?.startPoint.row, 2)
        XCTAssertEqual(shifted?.startPoint.column, 13)
        XCTAssertEqual(shifted?.endPoint.column, 23)
        XCTAssertEqual(shifted?.startByte, ByteCount(33))
    }

    func testShiftsRangeOnLaterLines() {
        let range = TreeSitterTextRange(startPoint: point(5, 4), endPoint: point(6, 2), startByte: ByteCount(80), endByte: ByteCount(90))
        let shifted = range.translatedOutsideEdit(edit(oldEnd: point(2, 5), newEnd: point(3, 1), start: 20, oldEndByte: 25, newEndByte: 30))
        XCTAssertEqual(shifted?.startPoint.row, 6)
        XCTAssertEqual(shifted?.startPoint.column, 4)
        XCTAssertEqual(shifted?.endPoint.row, 7)
        XCTAssertEqual(shifted?.endByte, ByteCount(95))
    }

    func testPointsBeforeTheEditEndDoNotTrap() {
        // Bytes after the edit, points before it (row and column).
        let range = TreeSitterTextRange(startPoint: point(1, 2), endPoint: point(2, 3), startByte: ByteCount(60), endByte: ByteCount(70))
        let shifted = range.translatedOutsideEdit(edit(oldEnd: point(2, 9), newEnd: point(2, 4), start: 40, oldEndByte: 50, newEndByte: 45))
        XCTAssertEqual(shifted?.startByte, ByteCount(55))
        XCTAssertEqual(shifted?.endByte, ByteCount(65))
        XCTAssertEqual(shifted?.startPoint.row, 2)
        XCTAssertEqual(shifted?.endPoint.row, 2)
    }
}
