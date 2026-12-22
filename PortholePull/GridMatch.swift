import Foundation

/// Finds a thumbnail dragged from Photos' grid by its place in the library.
///
/// One small thumbnail can look like many others: the shots of a burst, screenshots
/// of one app. The PC sends every whole thumbnail on screen (`GRID`), and Photos
/// shows them in the order of the library or album. Only one place in that order
/// fits them all, which names the exact item under the pointer.
enum GridMatch {
    /// Cells a side of each thumbnail the PC sends.
    static let side = 16
    static let maxCells = 40

    struct Query: Equatable {
        let columns: Int
        let pressed: Int
        /// In reading order, side x side luma each.
        let cells: [[UInt8]]

        init?(columns: Int, pressed: Int, cells: [[UInt8]]) {
            guard (2...15).contains(columns), (columns * 2...GridMatch.maxCells).contains(cells.count),
                  cells.count.isMultiple(of: columns), cells.indices.contains(pressed),
                  cells.allSatisfy({ $0.count == GridMatch.side * GridMatch.side }) else { return nil }
            self.columns = columns
            self.pressed = pressed
            self.cells = cells
        }

        /// `GRID <columns> <pressed> <count> <hex>`, sent just before the `PULL` it belongs to.
        init?(line: String) {
            let parts = line.split(separator: " ", omittingEmptySubsequences: false)
            guard parts.count == 5, parts[0] == "GRID", let columns = Int(parts[1]), let pressed = Int(parts[2]),
                  let count = Int(parts[3]), (1...GridMatch.maxCells).contains(count) else { return nil }
            let size = GridMatch.side * GridMatch.side
            guard parts[4].utf8.count == count * size * 2 else { return nil }
            var bytes = [UInt8]()
            bytes.reserveCapacity(count * size)
            var high: UInt8?
            for ch in parts[4].utf8 {
                let v: UInt8
                switch ch {
                case 48...57: v = ch - 48
                case 97...102: v = ch - 87
                default: return nil
                }
                if let h = high { bytes.append(h << 4 | v); high = nil } else { high = v }
            }
            self.init(columns: columns, pressed: pressed,
                      cells: (0..<count).map { Array(bytes[($0 * size)..<(($0 + 1) * size)]) })
        }
    }

    /// One library item's small copy.
    struct Picture {
        let luma: [UInt8]
        let width: Int
        let height: Int
    }

    /// Items in the order Photos shows them: indexes into the library's pictures, or
    /// numbers past its end for items it has no picture of (their place still counts).
    struct Order {
        let name: String
        let items: [Int32]
    }

    struct Found {
        /// The item under the pointer, when only one place fits.
        var item: Int?
        /// The few items it can be when several places fit about as well, best first.
        var choices: [Int] = []
        /// The best place's item when enough thumbnails agree on the place. A search for the
        /// one thumbnail that names another item is then not sure.
        var near: Int?
        var note = "none"
    }

    // MARK: Small copies prepared for comparing

    /// Coarse vectors of every item's square thumbnail: gradients and luma at 8 x 8,
    /// each zero-mean and unit length, so a dot product is a similarity.
    final class Library {
        let pictures: [Picture]
        fileprivate let first: [Int32]
        fileprivate let vectors: [Int8]

        /// Photos doesn't always cut a thumbnail from the centre.
        private static let alongs = [0.5, 0.25]

        init(_ pictures: [Picture]) {
            self.pictures = pictures
            let made: [[Int8]] = Parallel.map(pictures.count) { index in
                let p = pictures[index]
                guard p.width >= 2, p.height >= 2, p.luma.count == p.width * p.height else { return [] }
                let square = abs(p.width - p.height) * 50 <= max(p.width, p.height)
                var out: [Int8] = []
                for along in square ? [0.5] : Library.alongs {
                    out += GridMatch.coarse(GridMatch.cells(p, along: along, side: GridMatch.coarseSide))
                }
                return out
            }
            var first = [Int32](), vectors = [Int8]()
            first.reserveCapacity(pictures.count + 1)
            vectors.reserveCapacity(made.reduce(0) { $0 + $1.count })
            for one in made {
                first.append(Int32(vectors.count / GridMatch.coarseSize))
                vectors += one
            }
            first.append(Int32(vectors.count / GridMatch.coarseSize))
            self.first = first
            self.vectors = vectors
        }
    }

    private static let coarseSide = 8
    private static let coarseSize = 2 * coarseSide * (coarseSide - 1) + coarseSide * coarseSide
    private static let coarseScale = 200.0

    private static func cells(_ p: Picture, along: Double, side: Int) -> [Double] {
        PictureHash.thumb(luma: p.luma, width: p.width,
                          crop: PictureHash.crop(width: p.width, height: p.height, aspect: 1, along: along), side: side)
    }

    private static func unit(_ v: [Double]) -> [Double] {
        guard !v.isEmpty else { return v }
        let mean = v.reduce(0, +) / Double(v.count)
        let norm = v.reduce(0) { $0 + ($1 - mean) * ($1 - mean) }.squareRoot()
        return norm > 1e-6 ? v.map { ($0 - mean) / norm } : [Double](repeating: 0, count: v.count)
    }

    private static func coarse(_ cells: [Double]) -> [Int8] {
        let grads = unit(PictureHash.gradients(cells, side: coarseSide)).map { $0 * 0.6.squareRoot() }
        let luma = unit(cells).map { $0 * 0.4.squareRoot() }
        return (grads + luma).map { Int8(max(-127, min(127, ($0 * coarseScale).rounded()))) }
    }

    private static func halved(_ cell: [UInt8]) -> [Double] {
        var out = [Double](repeating: 0, count: coarseSide * coarseSide)
        for r in 0..<side { for c in 0..<side { out[r / 2 * coarseSide + c / 2] += Double(cell[r * side + c]) / 4 } }
        return out
    }

    /// Every thumbnail on screen against every item: item-major, 0 where there's nothing alike.
    private static func similarities(_ query: Query, _ library: Library, current: () -> Bool) -> [Float]? {
        let k = query.cells.count, size = coarseSize, n = library.pictures.count
        let wanted = query.cells.flatMap { coarse(halved($0)) }
        var out = [Float](repeating: 0, count: n * k)
        let chunks = max(1, min(n, 64))
        out.withUnsafeMutableBufferPointer { out in
            let base = SharedBuffer(out.baseAddress!)
            library.vectors.withUnsafeBufferPointer { vectors in
                wanted.withUnsafeBufferPointer { wanted in
                    library.first.withUnsafeBufferPointer { first in
                        let v = SharedInput(vectors.baseAddress), q = SharedInput(wanted.baseAddress), f = SharedInput(first.baseAddress)
                        DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                            guard let v = v.pointer, let q = q.pointer, let f = f.pointer else { return }
                            for item in (chunk * n / chunks)..<((chunk + 1) * n / chunks) {
                                for cell in 0..<k {
                                    let a = q + cell * size
                                    var best: Int32 = 0
                                    for index in Int(f[item])..<Int(f[item + 1]) {
                                        let b = v + index * size
                                        var sum: Int32 = 0
                                        for i in 0..<size { sum &+= Int32(a[i]) &* Int32(b[i]) }
                                        if sum > best { best = sum }
                                    }
                                    base.pointer[item * k + cell] = Float(best) / Float(coarseScale * coarseScale)
                                }
                            }
                        }
                    }
                }
            }
        }
        return current() ? out : nil
    }

    private struct SharedBuffer: @unchecked Sendable {
        let pointer: UnsafeMutablePointer<Float>
        init(_ p: UnsafeMutablePointer<Float>) { pointer = p }
    }

    private struct SharedInput<T>: @unchecked Sendable {
        let pointer: UnsafePointer<T>?
        init(_ p: UnsafePointer<T>?) { pointer = p }
    }

    // MARK: The place that fits them all

    /// The screen's first thumbnail at `start` of an order, going up or down it.
    private struct Run: Hashable {
        let order: Int
        let start: Int
        let step: Int
    }

    /// Alike below this is chance; it adds nothing, so bars over some thumbnails cost little.
    private static let chance: Float = 0.35
    /// A thumbnail that is surely the item at its place.
    private static let strong = 0.75
    /// How much better the best place must fit than any other, in the units of `weight`.
    private static let lead = 3.0
    /// Photos can show an item the library doesn't hold (such as one shared with you), and
    /// everything after it is one place over. Such a step costs this much.
    private static let stepCost = 7.0
    private static let reach = 4

    /// Tells a near-perfect copy from a merely similar one: 0.98 counts far more than 0.90.
    private static func weight(_ s: Double) -> Double { -log(1.02 - min(1, max(0, s))) }

    static func find(_ query: Query, in library: Library, orders: [Order],
                     current: () -> Bool = { true }) -> Found {
        let k = query.cells.count, n = library.pictures.count
        guard n > 0, !orders.isEmpty, let alike = similarities(query, library, current: current) else { return Found() }

        // Every place in every order, both ways round (an album can show the newest first).
        var runs: [(run: Run, score: Float)] = []
        for (o, order) in orders.enumerated() where order.items.count > 1 {
            for step in [1, -1] {
                let starts = step > 0 ? (1 - k)..<order.items.count : 0..<(order.items.count + k - 1)
                runs += best(of: starts, step: step, order: o, items: order.items, alike: alike, k: k, n: n)
            }
            guard current() else { return Found() }
        }
        runs.sort { $0.score > $1.score }
        // Places a few items apart are looked at together: in a burst they are the real rivals.
        var places: [Run] = []
        for (run, _) in runs where places.count < 12 {
            if !places.contains(where: { $0.order == run.order && $0.step == run.step && abs($0.start - run.start) <= reach / 2 }) {
                places.append(run)
            }
        }
        let shifts = 2 * reach + 1
        func handle(_ run: Run, _ cell: Int, _ shift: Int) -> Int? {
            let items = orders[run.order].items, at = run.start + (cell + shift - reach) * run.step
            return items.indices.contains(at) ? Int(items[at]) : nil
        }

        // Those places again on sharper cells.
        let queries = query.cells.map { PictureHash.FrameQuery(cells: $0.map(Double.init), side: side) }
        var needed = Set<Int>()
        for run in places {
            for cell in 0..<k { for shift in 0..<shifts { if let item = handle(run, cell, shift), item < n { needed.insert(item) } } }
        }
        let list = Array(needed)
        let sharp: [[[UInt8]]] = Parallel.map(list.count, serialBelow: 16) { index in
            let p = library.pictures[list[index]]
            let square = abs(p.width - p.height) * 50 <= max(p.width, p.height)
            return (square ? [0.5] : PictureHash.alongs).map { along in
                cells(p, along: along, side: side).map { UInt8(min(255, max(0, $0.rounded()))) }
            }
        }
        guard current() else { return Found() }
        let copies = Dictionary(uniqueKeysWithValues: zip(list, sharp))
        var known: [Int: Double] = [:]
        func fit(_ cell: Int, _ item: Int?) -> Double {
            guard let item, item < n else { return 0 }
            if let s = known[item * k + cell] { return s }
            var s = 0.0
            if let q = queries[cell], let cuts = copies[item] { for cut in cuts { s = max(s, q.score(cut).grad) } }
            known[item * k + cell] = s
            return s
        }

        /// One item under the pointer, with the best way to place everything else around it.
        struct Place { let item: Int; let total: Double; let strong: Int; let steady: Bool; let run: Run }
        var ranked: [Place] = []
        /// The best fit in which the thumbnail under the pointer isn't in the library at all.
        var outsider = 0.0
        let p = query.pressed
        for run in places {
            let w = (0..<k).map { cell in (0..<shifts).map { weight(fit(cell, handle(run, cell, $0))) } }
            // Best totals up to and from each thumbnail, and the shift each came from.
            func walk(_ cells: [Int]) -> (total: [[Double]], from: [[Int]]) {
                var total = [[Double]](repeating: [], count: k), from = [[Int]](repeating: [], count: k)
                var last: Int?
                for cell in cells {
                    var t = w[cell], f = Array(0..<shifts)
                    if let last {
                        let before = total[last], top = before.indices.max { before[$0] < before[$1] }!
                        for s in 0..<shifts {
                            if before[top] - stepCost > before[s] { t[s] += before[top] - stepCost; f[s] = top } else { t[s] += before[s] }
                        }
                    }
                    total[cell] = t
                    from[cell] = f
                    last = cell
                }
                return (total, from)
            }
            let down = walk(Array(0..<k)), up = walk(Array((0..<k).reversed()))
            for s in 0..<shifts {
                guard let item = handle(run, p, s) else { continue }
                var sure = fit(p, item) >= strong ? 1 : 0
                var at = s
                for cell in stride(from: p, to: 0, by: -1) { at = down.from[cell][at]; if fit(cell - 1, handle(run, cell - 1, at)) >= strong { sure += 1 } }
                at = s
                for cell in stride(from: p, to: k - 1, by: 1) { at = up.from[cell][at]; if fit(cell + 1, handle(run, cell + 1, at)) >= strong { sure += 1 } }
                // The neighbours on both sides are where they belong.
                let steady = p > 0 && p < k - 1 && fit(p - 1, handle(run, p - 1, s)) >= strong && fit(p + 1, handle(run, p + 1, s)) >= strong
                ranked.append(Place(item: item, total: down.total[p][s] + up.total[p][s] - w[p][s], strong: sure, steady: steady, run: run))
            }
            if p > 0, p < k - 1 {
                for s in 1..<shifts { outsider = max(outsider, down.total[p - 1][s] + up.total[p + 1][s - 1]) }
            }
        }
        ranked.sort { $0.total > $1.total }
        guard let top = ranked.first else { return Found() }
        let rival = ranked.first { $0.item != top.item }
        let ahead = top.total - (rival?.total ?? 0), own = fit(p, top.item)
        var found = Found()
        found.note = String(format: "grid %@ %d/%d alike, own %.2f, ahead %.1f, outsider %.1f", orders[top.run.order].name,
                            top.strong, k, own, ahead, top.total - outsider)
        // Enough thumbnails have to agree on the place.
        guard top.strong >= max(4, k / 3) else { return found }
        found.near = top.item
        // The one under the pointer has to be its item, or, where it can't be compared, both
        // its neighbours have to leave exactly one place for it.
        let inside = top.total - outsider
        guard own >= strong || (own >= 0.5 && inside >= lead) || (top.steady && inside >= 2 * lead) else { return found }
        if ahead >= lead, inside >= lead {
            found.item = top.item
        } else {
            // Next to an item the library doesn't hold, places further behind are in question too.
            let within = inside >= lead ? lead : 3 * lead
            var seen = Set<Int>()
            found.choices = ranked.filter { top.total - $0.total < within && seen.insert($0.item).inserted }.prefix(4).map(\.item)
        }
        return found
    }

    /// The few best starts of one order.
    private static func best(of starts: Range<Int>, step: Int, order: Int, items: [Int32], alike: [Float],
                             k: Int, n: Int) -> [(run: Run, score: Float)] {
        let chunks = max(1, min(32, starts.count / 1000))
        let parts: [[(Run, Float)]] = Parallel.map(chunks, serialBelow: 2) { chunk in
            var kept: [(Run, Float)] = []
            alike.withUnsafeBufferPointer { alike in
                items.withUnsafeBufferPointer { items in
                    let lower = starts.lowerBound + chunk * starts.count / chunks
                    let upper = starts.lowerBound + (chunk + 1) * starts.count / chunks
                    for start in lower..<upper {
                        var sum: Float = 0
                        for cell in 0..<k {
                            let at = start + cell * step
                            guard at >= 0, at < items.count else { continue }
                            let item = Int(items[at])
                            if item < n { sum += max(0, alike[item * k + cell] - chance) }
                        }
                        if kept.count < 8 || sum > kept[kept.count - 1].1 {
                            let place = kept.firstIndex { sum > $0.1 } ?? kept.count
                            kept.insert((Run(order: order, start: start, step: step), sum), at: place)
                            if kept.count > 8 { kept.removeLast() }
                        }
                    }
                }
            }
            return kept
        }
        return Array(parts.flatMap { $0 }.sorted { $0.1 > $1.1 }.prefix(12)).map { (run: $0.0, score: $0.1) }
    }
}
