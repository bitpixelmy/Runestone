import TreeSitter

final class TreeSitterTextRange {
    let rawValue: TSRange
    var startPoint: TreeSitterTextPoint {
        TreeSitterTextPoint(row: rawValue.start_point.row, column: rawValue.start_point.column)
    }
    var endPoint: TreeSitterTextPoint {
        TreeSitterTextPoint(row: rawValue.end_point.row, column: rawValue.end_point.column)
    }
    var startByte: ByteCount {
        ByteCount(rawValue.start_byte)
    }
    var endByte: ByteCount {
        ByteCount(rawValue.end_byte)
    }

    init(startPoint: TreeSitterTextPoint, endPoint: TreeSitterTextPoint, startByte: ByteCount, endByte: ByteCount) {
        self.rawValue = TSRange(
            start_point: startPoint.rawValue,
            end_point: endPoint.rawValue,
            start_byte: UInt32(startByte.value),
            end_byte: UInt32(endByte.value))
    }
}

extension TreeSitterTextRange {
    /// An edit at either boundary can change what the injected grammar sees.
    func translatedOutsideEdit(_ edit: TreeSitterInputEdit) -> TreeSitterTextRange? {
        if edit.startByte > endByte {
            return self
        }
        guard edit.oldEndByte < startByte else {
            return nil
        }
        return shifted(by: edit)
    }

    /// Relay: this range moved by `edit`, which must end at or before its start.
    func shifted(by edit: TreeSitterInputEdit) -> TreeSitterTextRange {
        // tree-sitter's point_add(new_end, point_sub(point, old_end)), without unsigned underflow.
        // Points can disagree with bytes: Runestone counts a lone CR as a line break and tree-sitter
        // does not, so a range on a CR-separated line can report a row before the edit's end row.
        // Bytes decide what is parsed; points only need to stay in range.
        func translate(_ point: TreeSitterTextPoint) -> TreeSitterTextPoint {
            let oldEnd = edit.oldEndPoint, newEnd = edit.newEndPoint
            let deltaRow: UInt32, deltaColumn: UInt32
            if point.row > oldEnd.row {
                deltaRow = point.row - oldEnd.row
                deltaColumn = point.column
            } else {
                deltaRow = 0
                deltaColumn = point.column >= oldEnd.column ? point.column - oldEnd.column : 0
            }
            if deltaRow > 0 {
                return TreeSitterTextPoint(row: newEnd.row &+ deltaRow, column: deltaColumn)
            }
            return TreeSitterTextPoint(row: newEnd.row, column: newEnd.column &+ deltaColumn)
        }
        return TreeSitterTextRange(
            startPoint: translate(startPoint),
            endPoint: translate(endPoint),
            startByte: edit.newEndByte + (startByte - edit.oldEndByte),
            endByte: edit.newEndByte + (endByte - edit.oldEndByte)
        )
    }
}

extension TreeSitterTextRange: CustomDebugStringConvertible {
    var debugDescription: String {
        "[TreeSitterTextRange startByte=\(startByte) endByte=\(endByte) startPoint=\(startPoint) endPoint=\(endPoint)]"
    }
}
