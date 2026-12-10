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
    /// Relay (lazy shifting): edits not yet applied to the injected layers after them, numbered from
    /// `shiftLogBase`. A layer applies them when it is next used (`catchUpShifts()`), and a few layers
    /// catch up after every edit so the log stays short.
    private var shiftLog: [TreeSitterInputEdit] = []
    private var shiftLogBase = 0
    private var shiftLogEnd: Int { shiftLogBase + shiftLog.count }
    /// How many of the parent's logged edits this layer has applied (absolute numbering).
    private var shiftsApplied = 0
    private var catchUpCursor = 0
    /// Layers caught up after each edit. TEST_RUNNER_RELAY_LAZY_SHIFT_BUDGET=0 leaves every layer
    /// lagging until used, which tests use to exercise catching up.
    private static let catchUpBudget = ProcessInfo.processInfo.environment["RELAY_LAZY_SHIFT_BUDGET"].flatMap(Int.init) ?? 256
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
            // A background parse covers edits whose positions are no longer known: after error
            // recovery, repaint from the first reported change (or the start) to the end.
            if parentLanguageLayer == nil, oldTree.rootNode.hasError || newTree.rootNode.hasError {
                let start = Self.statementStart(before: changedRanges.map(\.startByte).min() ?? ByteCount(0), in: newTree.rootNode)
                markLinesEdited(fromByte: start, toByte: newTree.rootNode.endByte, in: lineChangeSet)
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
        _ = caughtUpChildren()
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

    /// Relay: Tree-sitter's changed ranges can miss nodes that error recovery restructured: typing an
    /// unclosed `"` in Swift changed captures thirty lines down while only the two edited bytes were
    /// reported, and those lines kept stale colours. When the tree had or has an error, every line from
    /// the edit to the end is marked; only lines that are laid out are repainted, so the cost stays small.
    private func markLinesAfterErrorRecovery(edit: TreeSitterInputEdit?, oldRootHadError: Bool,
                                             newTree: TreeSitterTree, in lineChangeSet: LineChangeSet) {
        guard parentLanguageLayer == nil, let edit, oldRootHadError || newTree.rootNode.hasError else { return }
        markLinesEdited(fromByte: Self.statementStart(before: edit.startByte, in: newTree.rootNode),
                        toByte: newTree.rootNode.endByte, in: lineChangeSet)
    }

    /// Recovery can also recolour the start of the statement being edited (a SQL `CREATE TABLE` whose
    /// column list became an error): start at the top-level node containing `byte`, or the one before
    /// it, which may be the error node recovery attached to.
    private static func statementStart(before byte: ByteCount, in root: TreeSitterNode) -> ByteCount {
        var node = root.descendantForByteRange(from: byte, to: byte)
        while let parent = node.parent, parent.rawValue.id != root.rawValue.id { node = parent }
        guard node.rawValue.id != root.rawValue.id else { return ByteCount(0) }
        return min(byte, node.previousSibling?.startByte ?? node.startByte)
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

    /// Relay test hook: this layer's tree and its injected layers', one per line:
    /// "depth language startByte-endByte (s-expression)".
    func treeDescriptionForTesting(depth: Int = 0) -> [String] {
        let range = includedRange.map { "\($0.startByte.value)-\($0.endByte.value)" } ?? "all"
        var lines = ["\(depth) \(injectedLanguageName ?? "root") \(range) \(tree?.rootNode.expressionString ?? "nil")"]
        let children = caughtUpChildren().sorted {
            ($0.includedRange?.startByte.value ?? 0, $0.injectedLanguageName ?? "") < ($1.includedRange?.startByte.value ?? 0, $1.injectedLanguageName ?? "")
        }
        for child in children { lines += child.treeDescriptionForTesting(depth: depth + 1) }
        return lines
    }

    func layerAndNode(at linePosition: LinePosition) -> LayerAndNodeTuple? {
        let point = TreeSitterTextPoint(linePosition)
        guard let node = tree?.rootNode.descendantForRange(from: point, to: point) else {
            return nil
        }
        var result: LayerAndNodeTuple = (layer: self, node: node)
        for childLanguageLayer in caughtUpChildren() {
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
        let oldRootHadError = oldTree?.rootNode.hasError ?? false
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
            markLinesAfterErrorRecovery(edit: edit, oldRootHadError: oldRootHadError, newTree: newTree, in: lineChangeSet)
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
        shiftLogBase = shiftLogEnd
        shiftLog = []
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
        // Layers were keyed by node while parsing (one per node); edits add and remove them by
        // identity (`key(for:)`), so re-key them the same way.
        let parsed = childLanguageLayerStore.allLayers
        childLanguageLayerStore.replaceAll(with: Dictionary(uniqueKeysWithValues: parsed.map { (Self.key(for: $0), $0) }))
    }
}

// MARK: - Syntax Highlighting
extension TreeSitterLanguageLayer {
    func foldingSnapshotLayers() -> [TreeSitterFoldingSnapshot.Layer] {
        var layers: [TreeSitterFoldingSnapshot.Layer] = []
        if let tree = tree, let query = language.foldsQuery {
            layers.append(.init(tree: tree.copy(), query: query))
        }
        return layers + caughtUpChildren().flatMap { $0.foldingSnapshotLayers() }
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
            return caughtUpChildren()
        }
        let layers = childIndex.layers(overlapping: range)
        for layer in layers { layer.catchUpShifts() }
        return layers
    }

    /// Every child layer, with logged edits applied.
    private func caughtUpChildren() -> [TreeSitterLanguageLayer] {
        let layers = childLanguageLayerStore.allLayers
        for layer in layers { layer.catchUpShifts() }
        return layers
    }

    /// Relay: applies the parent's logged edits this layer has not applied yet. They all end before
    /// this layer (edits touching it were applied when they were made), so together they only move
    /// it: the new position is computed from the ranges alone and applied to the tree as one edit.
    private func catchUpShifts(upTo end: Int? = nil) {
        guard let parent = parentLanguageLayer else { return }
        let end = end ?? parent.shiftLogEnd
        guard shiftsApplied < end else { return }
        let first = max(shiftsApplied, parent.shiftLogBase) - parent.shiftLogBase
        let last = end - parent.shiftLogBase
        shiftsApplied = end
        guard let original = includedRange, first < last else { return }
        var range = original
        for edit in parent.shiftLog[first..<last] where edit.oldEndByte < range.startByte {
            range = range.shifted(by: edit)
        }
        guard range.startByte != original.startByte || range.startPoint.row != original.startPoint.row
                || range.startPoint.column != original.startPoint.column else { return }
        let shift = TreeSitterInputEdit(startByte: ByteCount(0), oldEndByte: original.startByte, newEndByte: range.startByte,
                                       startPoint: TreeSitterTextPoint(row: 0, column: 0),
                                       oldEndPoint: original.startPoint, newEndPoint: range.startPoint)
        move(by: shift)
        includedRange = range
    }

    /// Moves this layer and its children by `edit`, which ends at or before all of them.
    private func move(by edit: TreeSitterInputEdit) {
        queryStringView = stringView
        tree?.apply(edit)
        if let includedRange { self.includedRange = includedRange.shifted(by: edit) }
        for child in caughtUpChildren() { child.move(by: edit) }
        childIndexCache = nil
    }

    private var childIndex: ChildIndex {
        if let childIndexCache {
            return childIndexCache
        }
        let index = ChildIndex(caughtUpChildren())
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

        private init(layers: [TreeSitterLanguageLayer], starts: [Int], ends: [Int], unranged: [TreeSitterLanguageLayer]) {
            self.layers = layers
            self.starts = starts
            self.ends = ends
            var running = Int.min
            prefixMaxEnd = ends.map { running = max(running, $0); return running }
            self.unranged = unranged
        }

        /// This index with `range` replaced by `middle` (whose ranges are current) and the layers after
        /// it moved by `delta` bytes. Falls back to a full sort if the parts would be out of order.
        func replacing(_ range: Range<Int>, with middle: [TreeSitterLanguageLayer], shiftingAfterBy delta: Int,
                       catchingUp catchUp: ([TreeSitterLanguageLayer]) -> Void) -> ChildIndex {
            var ranged: [(layer: TreeSitterLanguageLayer, start: Int, end: Int)] = []
            var newUnranged: [TreeSitterLanguageLayer] = []
            for layer in middle {
                if let range = layer.includedRange {
                    ranged.append((layer, range.startByte.value, range.endByte.value))
                } else {
                    newUnranged.append(layer)
                }
            }
            ranged.sort { ($0.start, $0.end) < ($1.start, $1.end) }
            var newLayers = Array(layers[..<range.lowerBound])
            var newStarts = Array(starts[..<range.lowerBound])
            var newEnds = Array(ends[..<range.lowerBound])
            newLayers.reserveCapacity(layers.count + ranged.count - range.count)
            newLayers += ranged.map(\.layer)
            newStarts += ranged.map(\.start)
            newEnds += ranged.map(\.end)
            newLayers += layers[range.upperBound...]
            newStarts += starts[range.upperBound...].map { $0 + delta }
            newEnds += ends[range.upperBound...].map { $0 + delta }
            var sorted = true
            for i in [range.lowerBound - 1, range.lowerBound + ranged.count - 1] where i >= 0 && i + 1 < newStarts.count {
                if (newStarts[i], newEnds[i]) > (newStarts[i + 1], newEnds[i + 1]) { sorted = false }
            }
            guard sorted else {
                catchUp(newLayers)
                return ChildIndex(newLayers + newUnranged)
            }
            return ChildIndex(layers: newLayers, starts: newStarts, ends: newEnds, unranged: newUnranged)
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
            childLanguageLayer.shiftsApplied = shiftLogEnd
            childLanguageLayerStore.storeLayer(childLanguageLayer, forKey: id)
            childIndexCache = nil
            return childLanguageLayer
        } else {
            return nil
        }
    }

    /// Updates injected layers after `edit`. Only the region the edit could affect is re-queried for
    /// injections: the edit itself, the ranges whose syntax changed, and any layer overlapping them.
    /// Layers before it are not touched; layers after it are only shifted, and the index is rebuilt
    /// from the old one without sorting every layer again (Relay E3: at 1 MB of Markdown, 17,000
    /// layers, re-sorting and re-examining every later layer cost most of a keystroke).
    /// `changedRanges` is nil when the previous tree is unknown, which re-queries the whole tree.
    private func updateChildLayers(applying edit: TreeSitterInputEdit?, changedRanges: [ByteRange]?) -> LineChangeSet {
        guard let injectionsQuery = language.injectionsQuery, let node = tree?.rootNode else {
            childLanguageLayerStore.removeAll()
            childIndexCache = nil
            return LineChangeSet()
        }
        let index = childIndex
        let count = index.layers.count
        let delta = edit.map { $0.newEndByte.value - $0.oldEndByte.value } ?? 0
        // Layers ending before the earliest byte the edit can affect are skipped: neither shifted nor
        // re-matched. Layers starting after the region (in new coordinates) are only shifted.
        var earliest = edit?.startByte.value ?? Int.max
        for range in changedRanges ?? [] {
            earliest = min(earliest, range.lowerBound.value)
        }
        func firstIndex(startingAfter upper: ByteCount) -> Int {
            // Index positions are from before the edit: map `upper` back.
            guard let edit else { return index.firstIndex(startingAtOrAfter: upper.value + 1) }
            let threshold = upper >= edit.newEndByte ? upper.value - delta : edit.oldEndByte.value
            return index.firstIndex(startingAtOrAfter: threshold + 1)
        }
        var split = changedRanges == nil ? 0 : index.firstIndex(endingAtOrAfter: earliest)
        var tail = count
        var region: ByteRange?
        var existing: [(layer: TreeSitterLanguageLayer, moved: TreeSitterTextRange?)] = []
        if changedRanges != nil {
            region = Self.affectedRegion(edit: edit, changedRanges: changedRanges, existing: [])
            if let current = region { tail = max(split, firstIndex(startingAfter: current.upperBound)) }
        }
        while true {
            // Where each examined layer sits after the edit; nil when the edit touches it.
            existing = (index.layers[split..<tail] + index.unranged).map { layer in
                layer.catchUpShifts()
                return (layer, edit.map { layer.includedRange?.translatedOutsideEdit($0) } ?? layer.includedRange)
            }
            guard changedRanges != nil else { break }
            region = Self.affectedRegion(edit: edit, changedRanges: changedRanges, existing: existing)
            // An injection's language can be named outside its content (a fence's info string, a
            // `<script type>`): grow the region to the node enclosing it, up to four levels and 64 KB.
            if let current = region { region = Self.enclosingRegion(of: current, in: node) }
            guard let region else { break }
            // Growing the region may reach earlier or later layers: examine them too.
            let newSplit = min(split, index.firstIndex(endingAtOrAfter: region.lowerBound.value))
            let newTail = max(tail, firstIndex(startingAfter: region.upperBound))
            if newSplit == split && newTail == tail { break }
            split = newSplit
            tail = newTail
        }
        func isInside(_ start: ByteCount, _ end: ByteCount) -> Bool {
            guard let region else { return true }
            // Touching counts: an edit at a layer's edge can extend or end it.
            return start <= region.upperBound && region.lowerBound <= end
        }
        let injectionsQueryCursor = TreeSitterQueryCursor(query: injectionsQuery, node: node)
        if let region {
            // One byte wider on each side: Tree-sitter returns only nodes that overlap the range, so an
            // empty range (a deletion) matched nothing and a node ending exactly at the edit was missed,
            // dropping its layer. `isInside` already counts touching as inside.
            let lower = max(region.lowerBound.value - 2, node.startByte.value)
            let upper = min(region.upperBound.value + 2, node.endByte.value)
            injectionsQueryCursor.setQueryRange(ByteRange(from: ByteCount(lower), to: ByteCount(max(lower, upper))))
        }
        injectionsQueryCursor.execute()
        let captures = injectionsQueryCursor.validCaptures(in: stringView)
        // One layer per node, the first matching pattern winning, as a full parse does
        // (`childLanguageLayer(withID:)`): two patterns can inject the same node (Blade's `:prop` on a
        // component is PHP, an Alpine `:attr` is JavaScript), and both layers used to be kept.
        var seenNodes = Set<UnsafeRawPointer>()
        let injectedLanguages = self.injectedLanguages(from: captures)
            .filter { seenNodes.insert($0.id).inserted }
            .filter { isInside($0.textRange.startByte, $0.textRange.endByte) }

        // Examined layers outside the region keep their trees. Layers inside are matched by language
        // and position (not node identity, which tree-sitter-markdown changes on every edit) or dropped.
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
        let lineChangeSet = LineChangeSet()
        for injectedLanguage in injectedLanguages {
            let name = injectedLanguage.languageName
            let range = injectedLanguage.textRange
            let layer: TreeSitterLanguageLayer
            if let reused = untouched.removeValue(forKey: "\(name)|\(range.startByte.value)|\(range.endByte.value)") {
                if let edit { reused.updateUntouchedTree(after: edit) }
                layer = reused
            } else if let reused = touched.removeValue(forKey: "\(name)|\(range.startByte.value)") {
                // The edit is inside this layer: parse it again from scratch (it is one injection, so
                // small). Re-parsing it incrementally gave a different tree than a fresh parse with
                // markdown_inline's scanner (emphasis became a LaTeX span).
                reused.tree = nil
                reused.childLanguageLayerStore.removeAll()
                reused.childIndexCache = nil
                lineChangeSet.union(with: reused.apply(nil, parsing: [range]))
                markLinesEdited(fromByte: range.startByte, toByte: range.endByte, in: lineChangeSet)
                layer = reused
            } else if let created = makeChildLayer(forLanguageNamed: name) {
                lineChangeSet.union(with: created.apply(edit, parsing: [range]))
                // A new layer has no previous tree to compare with: repaint all of its lines.
                markLinesEdited(fromByte: range.startByte, toByte: range.endByte, in: lineChangeSet)
                layer = created
            } else {
                continue
            }
            layers[Self.key(for: layer)] = layer
        }
        // A dropped layer's lines still show its colours: repaint them, and forget the layer.
        for entry in existing where layers[Self.key(for: entry.layer)] == nil {
            if let range = entry.moved ?? entry.layer.includedRange {
                markLinesEdited(fromByte: range.startByte, toByte: range.endByte, in: lineChangeSet)
            }
            childLanguageLayerStore.removeLayer(forKey: Self.key(for: entry.layer))
        }
        for (key, layer) in layers {
            childLanguageLayerStore.storeLayer(layer, forKey: key)
        }
        // Layers after the region only move: log the edit; they apply it when next used.
        if let edit, tail < count {
            shiftLog.append(edit)
        }
        for layer in layers.values {
            layer.shiftsApplied = shiftLogEnd
        }
        let newIndex = index.replacing(split..<tail, with: Array(layers.values), shiftingAfterBy: delta) {
            for layer in $0 { layer.catchUpShifts() }
        }
        childIndexCache = newIndex
        catchUpSome(of: newIndex)
        return lineChangeSet
    }

    /// Catches up a few lagging layers, then drops log entries every layer has applied.
    private func catchUpSome(of index: ChildIndex) {
        guard !shiftLog.isEmpty, Self.catchUpBudget > 0 else { return }
        let layers = index.layers
        guard !layers.isEmpty else {
            shiftLogBase = shiftLogEnd
            shiftLog = []
            return
        }
        var position = catchUpCursor < layers.count ? catchUpCursor : 0
        for _ in 0..<min(Self.catchUpBudget, layers.count) {
            layers[position].catchUpShifts()
            position = position + 1 < layers.count ? position + 1 : 0
        }
        if position < catchUpCursor || catchUpCursor >= layers.count || Self.catchUpBudget >= layers.count {
            // Wrapped around: find what every layer has applied.
            let oldest = layers.reduce(shiftLogEnd) { min($0, $1.shiftsApplied) }
            let drop = min(max(0, oldest - shiftLogBase), shiftLog.count)
            shiftLog.removeFirst(drop)
            shiftLogBase += drop
        }
        catchUpCursor = position
        return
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

    private static func enclosingRegion(of region: ByteRange, in root: TreeSitterNode) -> ByteRange {
        let limit = 64 * 1024
        var lower = region.lowerBound, upper = region.upperBound
        for point in [region.lowerBound, region.upperBound] {
            var node = root.descendantForByteRange(from: point, to: point)
            for _ in 0..<4 {
                guard let parent = node.parent, parent.rawValue.id != root.rawValue.id,
                      (parent.endByte - parent.startByte).value <= limit else { break }
                node = parent
            }
            if node.rawValue.id != root.rawValue.id {
                lower = min(lower, node.startByte)
                upper = max(upper, node.endByte)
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
        layer.shiftsApplied = shiftLogEnd
        layer.injectedLanguageName = languageName
        return layer
    }

    private func updateUntouchedTree(after edit: TreeSitterInputEdit) {
        queryStringView = stringView
        if let includedRange, edit.oldEndByte < includedRange.startByte {
            tree?.apply(edit)
            self.includedRange = includedRange.translatedOutsideEdit(edit)
        }
        for child in caughtUpChildren() {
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
