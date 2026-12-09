import Foundation

final class TreeSitterLanguageLayer {
    typealias LayerAndNodeTuple = (layer: TreeSitterLanguageLayer, node: TreeSitterNode)

    let language: TreeSitterInternalLanguage
    private(set) var tree: TreeSitterTree?
    var canHighlight: Bool {
        parser.language != nil && tree != nil
    }

    private let lineManager: LineManager
    private let parser: TreeSitterParser
    private let stringView: StringView
    private var queryStringView: StringView
    private var includedRange: TreeSitterTextRange?
    private var childLanguageLayerStore = TreeSitterLanguageLayerStore()
    /// Child layers sorted by position, built on demand; nil after any change to the children or
    /// their ranges. Callers hold the language mode's parse lock.
    private var childIndexCache: ChildIndex?
    private weak var parentLanguageLayer: TreeSitterLanguageLayer?
    /// Injected language name, for matching layers across edits.
    private var injectedLanguageName: String?
    private let languageProvider: TreeSitterLanguageProvider?
    private var isEmpty: Bool {
        if let rootNode = tree?.rootNode {
            return rootNode.endByte - rootNode.startByte <= ByteCount(0)
        } else {
            return true
        }
    }

    init(language: TreeSitterInternalLanguage,
         languageProvider: TreeSitterLanguageProvider?,
         parser: TreeSitterParser,
         stringView: StringView,
         lineManager: LineManager) {
        self.language = language
        self.languageProvider = languageProvider
        self.parser = parser
        self.stringView = stringView
        self.queryStringView = stringView
        self.lineManager = lineManager
    }
}

// MARK: - Parsing
extension TreeSitterLanguageLayer {
    func parse(_ text: NSString, predicateStringView: StringView) {
        queryStringView = predicateStringView
        let ranges = [tree?.rootNode.textRange].compactMap { $0 }
        guard let encoded = TreeSitterParser.EncodedText(text, encoding: parser.encoding) else {
            prepareParser(toParse: ranges)
            tree = nil
            childLanguageLayerStore.removeAll()
            childIndexCache = nil
            return
        }
        parse(ranges, from: encoded)
    }

    func apply(_ edit: TreeSitterInputEdit) -> LineChangeSet {
        let ranges = [tree?.rootNode.textRange].compactMap { $0 }
        return apply(edit, parsing: ranges)
    }

    /// Relay: applies `edit` to this layer's tree without re-parsing it, and updates injected layers
    /// around the edit. The tree stays usable (shifted) until `install(parsedTree:)` replaces it.
    func applyDeferringParse(_ edit: TreeSitterInputEdit) -> LineChangeSet {
        queryStringView = stringView
        tree?.apply(edit)
        let lineChangeSet = LineChangeSet()
        markLinesEdited(fromByte: edit.startByte, toByte: edit.newEndByte, in: lineChangeSet)
        lineChangeSet.union(with: updateChildLayers(applying: edit, changedRanges: []))
        return lineChangeSet
    }

    /// Relay: replaces this layer's tree with one parsed elsewhere. `newTree` must already include
    /// every edit applied to the current tree since its text was copied.
    func install(parsedTree newTree: TreeSitterTree) -> LineChangeSet {
        queryStringView = stringView
        let lineChangeSet = LineChangeSet()
        var changedByteRanges: [ByteRange]?
        if let oldTree = tree {
            let changedRanges = oldTree.rangesChanged(comparingTo: newTree)
            changedByteRanges = changedRanges.map { ByteRange(from: $0.startByte, to: $0.endByte) }
            for changedRange in changedRanges {
                markLinesEdited(fromByte: changedRange.startByte, toByte: changedRange.endByte, in: lineChangeSet)
            }
        }
        tree = newTree
        if changedByteRanges?.isEmpty != true {
            lineChangeSet.union(with: updateChildLayers(applying: nil, changedRanges: changedByteRanges))
        }
        return lineChangeSet
    }

    /// Relay: replays edits made while the first parse ran. Each edit is applied to the root tree;
    /// injected layers it touches are dropped, the rest shifted. Layers are then rebuilt only where
    /// edits landed. The root still needs a re-parse afterwards (deferred or `reparse()`).
    func applyEditsDeferringParse(_ edits: [TreeSitterInputEdit]) -> LineChangeSet {
        queryStringView = stringView
        var dirty: [(start: Int, end: Int)] = []
        for edit in edits {
            tree?.apply(edit)
            let start = edit.startByte.value, oldEnd = edit.oldEndByte.value, newEnd = edit.newEndByte.value
            let delta = newEnd - oldEnd
            dirty = dirty.map { range in
                if range.end < start {
                    return range
                } else if range.start > oldEnd {
                    return (range.start + delta, range.end + delta)
                } else {
                    return (min(range.start, start), max(newEnd, range.end > oldEnd ? range.end + delta : newEnd))
                }
            }
            dirty.append((start, newEnd))
            var kept: [UnsafeRawPointer: TreeSitterLanguageLayer] = [:]
            for child in childLanguageLayerStore.allLayers {
                guard let range = child.includedRange, range.translatedOutsideEdit(edit) != nil else {
                    continue
                }
                child.updateUntouchedTree(after: edit)
                kept[Self.key(for: child)] = child
            }
            childLanguageLayerStore.replaceAll(with: kept)
            childIndexCache = nil
        }
        let changed = dirty.map { ByteRange(from: ByteCount($0.start), to: ByteCount($0.end)) }
        let lineChangeSet = LineChangeSet()
        for range in changed {
            markLinesEdited(fromByte: range.lowerBound, toByte: range.upperBound, in: lineChangeSet)
        }
        lineChangeSet.union(with: updateChildLayers(applying: nil, changedRanges: changed))
        return lineChangeSet
    }

    /// Relay: re-parses this layer against the current text, after `applyEditsDeferringParse`.
    func reparse() -> LineChangeSet {
        let ranges = [tree?.rootNode.textRange].compactMap { $0 }
        return apply(nil, parsing: ranges)
    }

    /// Relay: marks the lines a byte range touches. Uses bytes, not tree-sitter rows: tree-sitter counts
    /// only LF as a line break while the line manager also counts a lone CR, so in CR files the rows
    /// disagree (and an end row before the start row used to trap).
    private func markLinesEdited(fromByte startByte: ByteCount, toByte endByte: ByteCount, in lineChangeSet: LineChangeSet) {
        let lastRow = lineManager.lineCount - 1
        guard lastRow >= 0 else { return }
        let startRow = lineManager.line(containingByteAt: startByte)?.index ?? lastRow
        let endRow = lineManager.line(containingByteAt: max(startByte, endByte))?.index ?? lastRow
        for row in min(startRow, lastRow) ... min(max(startRow, endRow), lastRow) {
            lineChangeSet.markLineEdited(lineManager.line(atRow: row))
        }
    }

    func layerAndNode(at linePosition: LinePosition) -> LayerAndNodeTuple? {
        let point = TreeSitterTextPoint(linePosition)
        guard let node = tree?.rootNode.descendantForRange(from: point, to: point) else {
            return nil
        }
        var result: LayerAndNodeTuple = (layer: self, node: node)
        for childLanguageLayer in childLanguageLayerStore.allLayers {
            if let childRootNode = childLanguageLayer.tree?.rootNode, childRootNode.contains(point) {
                if let childResult = childLanguageLayer.layerAndNode(at: linePosition) {
                    if childResult.node.byteRange.length < result.node.byteRange.length {
                        result = childResult
                    }
                }
            }
        }
        return result
    }

    private func apply(_ edit: TreeSitterInputEdit?, parsing ranges: [TreeSitterTextRange] = []) -> LineChangeSet {
        queryStringView = stringView
        // Apply edit to tree.
        let oldTree = tree
        if let edit { tree?.apply(edit) }
        prepareParser(toParse: ranges)
        tree = parser.parse(oldTree: tree)
        // Gather changed lines.
        let lineChangeSet = LineChangeSet()
        var changedByteRanges: [ByteRange]?
        if let oldTree = oldTree, let newTree = tree {
            let changedRanges = oldTree.rangesChanged(comparingTo: newTree)
            changedByteRanges = changedRanges.map { ByteRange(from: $0.startByte, to: $0.endByte) }
            for changedRange in changedRanges {
                markLinesEdited(fromByte: changedRange.startByte, toByte: changedRange.endByte, in: lineChangeSet)
            }
        }
        let childLineChangeSet = updateChildLayers(applying: edit, changedRanges: changedByteRanges)
        lineChangeSet.union(with: childLineChangeSet)
        return lineChangeSet
    }

    private func prepareParser(toParse ranges: [TreeSitterTextRange]) {
        parser.language = language.languagePointer
        includedRange = parentLanguageLayer != nil ? ranges.first : nil
        if includedRange != nil {
            parser.setIncludedRanges(ranges)
        } else {
            parser.removeAllIncludedRanges()
        }
    }

    private func parse(_ ranges: [TreeSitterTextRange], from text: TreeSitterParser.EncodedText) {
        prepareParser(toParse: ranges)
        tree = parser.parse(text)
        childLanguageLayerStore.removeAll()
        childIndexCache = nil
        guard let injectionsQuery = language.injectionsQuery, let node = tree?.rootNode else {
            return
        }
        let queryCursor = TreeSitterQueryCursor(query: injectionsQuery, node: node)
        queryCursor.execute()
        let captures = queryCursor.validCaptures(in: queryStringView)
        let injectedLanguages = injectedLanguages(from: captures)
        for injectedLanguage in injectedLanguages {
            if let childLanguageLayer = childLanguageLayer(withID: injectedLanguage.id, forLanguageNamed: injectedLanguage.languageName) {
                childLanguageLayer.queryStringView = queryStringView
                childLanguageLayer.parse([injectedLanguage.textRange], from: text)
            }
        }
    }
}

// MARK: - Syntax Highlighting
extension TreeSitterLanguageLayer {
    func foldingSnapshotLayers() -> [TreeSitterFoldingSnapshot.Layer] {
        var layers: [TreeSitterFoldingSnapshot.Layer] = []
        if let tree = tree, let query = language.foldsQuery {
            layers.append(.init(tree: tree.copy(), query: query))
        }
        return layers + childLanguageLayerStore.allLayers.flatMap { $0.foldingSnapshotLayers() }
    }

    /// Layers that can produce captures in `range`. Child layers outside it are skipped:
    /// copying and querying every injected layer per highlighted line made each keystroke
    /// cost O(injections) (Relay T1: ~550 ms per keystroke in a 100 KB Markdown file).
    func highlightSnapshotLayers(in range: ByteRange? = nil) -> [TreeSitterHighlightSnapshot.Layer] {
        guard let tree = tree, let query = language.highlightsQuery else {
            return []
        }
        return [.init(tree: tree.copy(), query: query)]
            + childLayers(overlapping: range).flatMap { $0.highlightSnapshotLayers(in: range) }
    }

    /// The bytes this layer covers: its included range when injected, else its whole tree.
    private var coveredByteRange: ByteRange? {
        if let includedRange {
            return ByteRange(from: includedRange.startByte, to: includedRange.endByte)
        }
        return tree?.rootNode.byteRange
    }

    private func childLayers(overlapping range: ByteRange?) -> [TreeSitterLanguageLayer] {
        guard let range else {
            return childLanguageLayerStore.allLayers
        }
        return childIndex.layers(overlapping: range)
    }

    private var childIndex: ChildIndex {
        if let childIndexCache {
            return childIndexCache
        }
        let index = ChildIndex(childLanguageLayerStore.allLayers)
        childIndexCache = index
        return index
    }

    /// Child layers sorted by start byte, with a running maximum of end bytes so that layers
    /// ending before a position can be skipped with a binary search.
    fileprivate struct ChildIndex {
        let layers: [TreeSitterLanguageLayer]
        let starts: [Int]
        let ends: [Int]
        let prefixMaxEnd: [Int]
        /// Layers without a range (not expected for injected layers); always considered.
        let unranged: [TreeSitterLanguageLayer]

        init(_ all: [TreeSitterLanguageLayer]) {
            var ranged: [(layer: TreeSitterLanguageLayer, start: Int, end: Int)] = []
            var unranged: [TreeSitterLanguageLayer] = []
            for layer in all {
                if let range = layer.includedRange {
                    ranged.append((layer, range.startByte.value, range.endByte.value))
                } else {
                    unranged.append(layer)
                }
            }
            ranged.sort { ($0.start, $0.end) < ($1.start, $1.end) }
            layers = ranged.map(\.layer)
            starts = ranged.map(\.start)
            ends = ranged.map(\.end)
            var running = Int.min
            prefixMaxEnd = ends.map { running = max(running, $0); return running }
            self.unranged = unranged
        }

        /// Every layer before this index ends before `byte`.
        func firstIndex(endingAtOrAfter byte: Int) -> Int {
            var low = 0, high = prefixMaxEnd.count
            while low < high {
                let mid = (low + high) / 2
                if prefixMaxEnd[mid] < byte { low = mid + 1 } else { high = mid }
            }
            return low
        }

        /// Every layer from this index on starts at or after `byte`.
        func firstIndex(startingAtOrAfter byte: Int) -> Int {
            var low = 0, high = starts.count
            while low < high {
                let mid = (low + high) / 2
                if starts[mid] < byte { low = mid + 1 } else { high = mid }
            }
            return low
        }

        func layers(overlapping range: ByteRange) -> [TreeSitterLanguageLayer] {
            let lower = range.lowerBound.value, upper = range.upperBound.value
            let first = firstIndex(endingAtOrAfter: lower + 1)
            let last = firstIndex(startingAtOrAfter: upper)
            var result: [TreeSitterLanguageLayer] = []
            if first < last {
                for i in first ..< last where ends[i] > lower {
                    result.append(layers[i])
                }
            }
            for layer in unranged {
                if let covered = layer.coveredByteRange,
                   covered.lowerBound < range.upperBound && range.lowerBound < covered.upperBound {
                    result.append(layer)
                }
            }
            return result
        }
    }

    func captures(in range: ByteRange) -> [TreeSitterCapture] {
        guard !range.isEmpty else {
            return []
        }
        var captures = allValidCaptures(in: range)
        captures.sort(by: TreeSitterCapture.captureLayerSorting)
        return captures
    }

    private func allValidCaptures(in range: ByteRange) -> [TreeSitterCapture] {
        guard let tree = tree else {
            return []
        }
        guard let highlightsQuery = language.highlightsQuery else {
            return []
        }
        let queryCursor = TreeSitterQueryCursor(query: highlightsQuery, node: tree.rootNode)
        queryCursor.setQueryRange(range)
        queryCursor.execute()
        let captures = queryCursor.validCaptures(in: queryStringView)
        let capturesInChildren = childLayers(overlapping: range).reduce(into: []) { $0 += $1.allValidCaptures(in: range) }
        return captures + capturesInChildren
    }
}

// MARK: - Child Language Layers
private extension TreeSitterLanguageLayer {
    @discardableResult
    private func childLanguageLayer(withID id: UnsafeRawPointer, forLanguageNamed languageName: String) -> TreeSitterLanguageLayer? {
        if let childLanguageLayer = childLanguageLayerStore.layer(forKey: id) {
            return childLanguageLayer
        } else if let language = languageProvider?.treeSitterLanguage(named: languageName) {
            let childLanguageLayer = TreeSitterLanguageLayer(
                language: language.internalLanguage,
                languageProvider: languageProvider,
                parser: parser,
                stringView: stringView,
                lineManager: lineManager)
            childLanguageLayer.parentLanguageLayer = self
            childLanguageLayer.injectedLanguageName = languageName
            childLanguageLayerStore.storeLayer(childLanguageLayer, forKey: id)
            childIndexCache = nil
            return childLanguageLayer
        } else {
            return nil
        }
    }

    /// Updates injected layers after `edit`. Only the region the edit could affect is re-queried for
    /// injections: the edit itself, the ranges whose syntax changed, and any layer overlapping them.
    /// Layers outside it keep their trees and are only shifted. `changedRanges` is nil when the
    /// previous tree is unknown, which re-queries the whole tree.
    private func updateChildLayers(applying edit: TreeSitterInputEdit?, changedRanges: [ByteRange]?) -> LineChangeSet {
        guard let injectionsQuery = language.injectionsQuery, let node = tree?.rootNode else {
            childLanguageLayerStore.removeAll()
            childIndexCache = nil
            return LineChangeSet()
        }
        // Layers ending before the earliest byte the edit can affect need no work at all: they are
        // neither shifted nor re-matched. Only the rest are examined.
        let index = childIndex
        var earliest = edit?.startByte.value ?? Int.max
        for range in changedRanges ?? [] {
            earliest = min(earliest, range.lowerBound.value)
        }
        if changedRanges == nil {
            earliest = Int.min
        }
        var split = earliest == Int.min ? 0 : index.firstIndex(endingAtOrAfter: earliest)
        var region: ByteRange?
        var existing: [(layer: TreeSitterLanguageLayer, moved: TreeSitterTextRange?)] = []
        while true {
            // Where each examined layer sits after the edit; nil when the edit touches it.
            existing = (index.layers[split...] + index.unranged).map { layer in
                (layer, edit.map { layer.includedRange?.translatedOutsideEdit($0) } ?? layer.includedRange)
            }
            region = Self.affectedRegion(edit: edit, changedRanges: changedRanges, existing: existing)
            // Growing the region backwards over an overlapping layer may reach earlier layers.
            guard let region, split > 0 else { break }
            let newSplit = index.firstIndex(endingAtOrAfter: region.lowerBound.value)
            if newSplit >= split { break }
            split = newSplit
        }
        let skipped = index.layers[..<split]
        func isInside(_ start: ByteCount, _ end: ByteCount) -> Bool {
            guard let region else { return true }
            // Touching counts: an edit at a layer's edge can extend or end it.
            return start <= region.upperBound && region.lowerBound <= end
        }
        let injectionsQueryCursor = TreeSitterQueryCursor(query: injectionsQuery, node: node)
        if let region {
            injectionsQueryCursor.setQueryRange(region)
        }
        injectionsQueryCursor.execute()
        let captures = injectionsQueryCursor.validCaptures(in: stringView)
        let injectedLanguages = self.injectedLanguages(from: captures)
            .filter { isInside($0.textRange.startByte, $0.textRange.endByte) }

        // Layers outside the region keep their trees. Layers inside are matched by language and
        // position (not node identity, which tree-sitter-markdown changes on every edit) or dropped.
        var layers: [UnsafeRawPointer: TreeSitterLanguageLayer] = [:]
        var untouched: [String: TreeSitterLanguageLayer] = [:]
        var touched: [String: TreeSitterLanguageLayer] = [:]
        for entry in existing {
            let layer = entry.layer
            guard let name = layer.injectedLanguageName, let range = layer.includedRange, layer.tree != nil else {
                continue
            }
            if let moved = entry.moved {
                if isInside(moved.startByte, moved.endByte) {
                    untouched["\(name)|\(moved.startByte.value)|\(moved.endByte.value)"] = layer
                } else {
                    if let edit { layer.updateUntouchedTree(after: edit) }
                    layers[Self.key(for: layer)] = layer
                }
            } else {
                touched["\(name)|\(range.startByte.value)"] = layer
            }
        }
        for layer in skipped {
            layers[Self.key(for: layer)] = layer
        }
        let lineChangeSet = LineChangeSet()
        for injectedLanguage in injectedLanguages {
            let name = injectedLanguage.languageName
            let range = injectedLanguage.textRange
            let layer: TreeSitterLanguageLayer
            if let reused = untouched.removeValue(forKey: "\(name)|\(range.startByte.value)|\(range.endByte.value)") {
                if let edit { reused.updateUntouchedTree(after: edit) }
                layer = reused
            } else if let reused = touched.removeValue(forKey: "\(name)|\(range.startByte.value)") {
                lineChangeSet.union(with: reused.apply(edit, parsing: [range]))
                layer = reused
            } else if let created = makeChildLayer(forLanguageNamed: name) {
                lineChangeSet.union(with: created.apply(edit, parsing: [range]))
                layer = created
            } else {
                continue
            }
            layers[Self.key(for: layer)] = layer
        }
        childLanguageLayerStore.replaceAll(with: layers)
        childIndexCache = nil
        return lineChangeSet
    }

    /// The bytes whose injections must be re-queried: the edit, the ranges whose syntax changed,
    /// grown over any layer overlapping them so a layer is either kept whole or re-matched.
    /// Nil (everything) when `changedRanges` is nil; empty work when there is nothing to examine.
    private static func affectedRegion(edit: TreeSitterInputEdit?, changedRanges: [ByteRange]?,
                                       existing: [(layer: TreeSitterLanguageLayer, moved: TreeSitterTextRange?)]) -> ByteRange? {
        guard let changedRanges else {
            return nil
        }
        guard let first = edit.map({ ByteRange(from: $0.startByte, to: $0.newEndByte) }) ?? changedRanges.first else {
            return ByteRange(location: ByteCount(0), length: ByteCount(0))
        }
        var lower = first.lowerBound, upper = first.upperBound
        for range in changedRanges {
            lower = min(lower, range.lowerBound)
            upper = max(upper, range.upperBound)
        }
        var grew = true
        while grew {
            grew = false
            for entry in existing {
                guard let moved = entry.moved else { continue }
                if moved.startByte < upper && lower < moved.endByte && (moved.startByte < lower || moved.endByte > upper) {
                    lower = min(lower, moved.startByte)
                    upper = max(upper, moved.endByte)
                    grew = true
                }
            }
        }
        return ByteRange(from: lower, to: upper)
    }

    private static func key(for layer: TreeSitterLanguageLayer) -> UnsafeRawPointer {
        UnsafeRawPointer(Unmanaged.passUnretained(layer).toOpaque())
    }

    private func makeChildLayer(forLanguageNamed languageName: String) -> TreeSitterLanguageLayer? {
        guard let language = languageProvider?.treeSitterLanguage(named: languageName) else {
            return nil
        }
        let layer = TreeSitterLanguageLayer(
            language: language.internalLanguage,
            languageProvider: languageProvider,
            parser: parser,
            stringView: stringView,
            lineManager: lineManager)
        layer.parentLanguageLayer = self
        layer.injectedLanguageName = languageName
        return layer
    }

    private func updateUntouchedTree(after edit: TreeSitterInputEdit) {
        queryStringView = stringView
        if let includedRange, edit.oldEndByte < includedRange.startByte {
            tree?.apply(edit)
            self.includedRange = includedRange.translatedOutsideEdit(edit)
        }
        for child in childLanguageLayerStore.allLayers {
            child.updateUntouchedTree(after: edit)
        }
        childIndexCache = nil
    }

    private func injectedLanguages(from captures: [TreeSitterCapture]) -> [TreeSitterInjectedLanguage] {
        let mapper = TreeSitterInjectedLanguageMapper(captures: captures)
        mapper.delegate = self
        return mapper.map()
    }
}

// MARK: - TreeSitterInjectedLanguageMapperDelegate
extension TreeSitterLanguageLayer: TreeSitterInjectedLanguageMapperDelegate {
    func treeSitterInjectedLanguageMapper(_ mapper: TreeSitterInjectedLanguageMapper, textIn textRange: TreeSitterTextRange) -> String? {
        let byteRange = ByteRange(from: textRange.startByte, to: textRange.endByte)
        let range = NSRange(byteRange)
        return queryStringView.substring(in: range)
    }
}

// MARK: - Debugging Language Layers
extension TreeSitterLanguageLayer {
    func languageHierarchyStringRepresentation() -> String {
        var str = ""
        if let rootNode = tree?.rootNode {
            str += "● [\(rootNode.byteRange.lowerBound) - \(rootNode.byteRange.upperBound)]"
        } else {
            str += "●"
        }
        if !childLanguageLayerStore.isEmpty {
            str += "\n"
            str += childLanguageHierarchy(indent: 1)
        }
        return str
    }

    private func childLanguageHierarchy(indent: Int) -> String {
        var str = ""
        let languageIDs = childLanguageLayerStore.allIDs
        for (idx, languageID) in languageIDs.enumerated() {
            let indentStr = String(repeating: "  ", count: indent)
            let childLanguageLayer = childLanguageLayerStore.layer(forKey: languageID)!
            if let rootNode = childLanguageLayer.tree?.rootNode {
                str += indentStr + "\(languageID) [\(rootNode.byteRange.lowerBound) - \(rootNode.byteRange.upperBound)]"
            } else {
                str += indentStr + "\(languageID)"
            }
            if !childLanguageLayer.childLanguageLayerStore.isEmpty {
                str += "\n"
                str += childLanguageLayer.childLanguageHierarchy(indent: indent + 1)
            }
            if idx < languageIDs.count - 1 {
                str += indentStr + "\n"
            }
        }
        return str
    }
}

extension TreeSitterLanguageLayer: CustomDebugStringConvertible {
    var debugDescription: String {
        "[TreeSitterLanguageLayer node=\(tree?.rootNode.debugDescription ?? "") childLanguageLayers=\(childLanguageLayerStore)]"
    }
}

extension TreeSitterCapture {
    static func captureLayerSorting(_ lhs: TreeSitterCapture, _ rhs: TreeSitterCapture) -> Bool {
        // We sort the captures by three parameters:
        // 1. The location. Captures that are early in the text should be sorted first.
        // 2. The length of the capture. If two captures start at the same location, then we sort the longest capture first.
        //    Short captures that start at that location adds another "layer" of capturing on top of a previous capture.
        // 3. The number of components in the name. E.g. "variable.builtin" is sorted after "variable" as the styling of "variable.builtin"
        //    should be applied after applying the styling of "variable", since it's a specialization.
        if lhs.byteRange.location < rhs.byteRange.location {
            return true
        } else if lhs.byteRange.location > rhs.byteRange.location {
            return false
        } else if lhs.byteRange.length > rhs.byteRange.length {
            return true
        } else if lhs.byteRange.length < rhs.byteRange.length {
            return false
        } else {
            return lhs.nameComponentCount < rhs.nameComponentCount
        }
    }
}

private extension TreeSitterNode {
    func contains(_ point: TreeSitterTextPoint) -> Bool {
        let containsStart = point.row > startPoint.row || (point.row == startPoint.row && point.column >= startPoint.column)
        let containsEnd = point.row < endPoint.row || (point.row == endPoint.row && point.column <= endPoint.column)
        return containsStart && containsEnd
    }
}
