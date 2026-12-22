import Foundation

enum PictureHash {
    static let matchMax = 20
    static let matchGap = 6
    static let aspectTol = 0.18

    /// Burst shots share a dHash. The PC also sends a 32 x 32 picture; its gradients
    /// separate them (same shot near 0.98, the next frame of a burst near 0.6).
    static let thumbSide = 32
    static let candidateBits = 28
    static let gradientMin = 0.75
    static let gradientGap = 0.10

    /// Videos keep up to videoFramesMax frames from across their length, each as
    /// videoSide x videoSide cells, so a video matches while it plays.
    static let videoSide = 16
    static let videoFramesMax = 24
    /// A video drag at 0.455 led every other video by 0.18; wrong videos scored 0.24 to 0.32.
    static let videoMin = 0.42
    static let videoGap = 0.15

    /// The PC also sends the picture at detailSide cells a side. It is compared only
    /// between the few closest candidates: two shots of a burst, two moments of a video.
    static let detailSide = 64
    /// After the closer look: a 64-cell copy of the picture on screen scores well above this.
    static let detailMin = 0.6
    /// Two library items whose own pictures agree this well are copies of one picture,
    /// such as a duplicate or a saved copy. Either is the picture; neither blocks the other.
    static let copyMin = 0.97

    /// How far the winner must lead the next different picture. A near-perfect score
    /// needs less: 0.962 against 0.894 was the right photo and used to be refused.
    static func requiredGap(_ top: Double) -> Double {
        if top >= 0.92 { return 0.04 }
        if top >= 0.85 { return 0.07 }
        return gradientGap
    }

    /// Gradients of a picture three ways: whole, without a margin on every side, and
    /// without the top and bottom bands. Photos draws its bars and a paused video its
    /// controls over those edges, so the best of the three is the fair comparison.
    struct Pattern {
        var parts: [[Double]]
    }

    static func pattern(_ cells: [Double], side n: Int) -> Pattern {
        guard n >= 8, cells.count == n * n else { return Pattern(parts: []) }
        let margin = n / 8
        let band = n / 5
        return Pattern(parts: [
            gradients(cells, side: n),
            region(cells, side: n, top: margin, bottom: margin, left: margin, right: margin),
            region(cells, side: n, top: band, bottom: band + n / 16, left: 0, right: 0),
            // Photos' Live Text and other side buttons sit on the screen's right edge.
            region(cells, side: n, top: band, bottom: band + n / 16, left: n / 16, right: n / 10),
        ])
    }

    static func similarity(_ a: Pattern, _ b: Pattern) -> Double {
        guard !a.parts.isEmpty, a.parts.count == b.parts.count else { return -1 }
        var best = -1.0
        for i in a.parts.indices {
            best = max(best, correlation(a.parts[i], b.parts[i]))
        }
        return best
    }

    /// How a library picture appears in the query.
    enum Placement {
        /// The query is the picture itself, cut to this shape (its edges were found).
        /// along: where the cut sits on the free axis, 0 to 1. Photos does not always cut
        /// a grid thumbnail from the exact centre.
        /// zoom below 1 keeps that much of the cut around its centre: a screen cut a
        /// little inside the thumbnail's edges shows the picture slightly zoomed.
        case crop(aspect: Double, along: Double = 0.5, zoom: Double = 1)
        /// The query is the whole screen of this shape; the picture is fitted inside
        /// it on this background, the way Photos shows one item. Needs no edges.
        case fit(screen: Double, background: Double)

        /// The same placement, zoomed in around its centre. A fitted screen stays as is.
        func zoomed(_ z: Double) -> Placement {
            if case .crop(let aspect, let along, _) = self { return .crop(aspect: aspect, along: along, zoom: z) }
            return self
        }
    }

    /// Zooms the confirmation tries. A 3% zoom alone costs the right photo most of
    /// its lead at 64 cells, and the screen's thumbnail can be a pixel or two inside.
    static let zooms: [Double] = [1, 0.98, 0.96]

    /// Cells of a luma picture as it appears under a placement. shape overrides the
    /// picture's own width / height, for video frames stored as a square grid.
    static func cells(luma: [UInt8], width: Int, height: Int, placement: Placement, side: Int,
                      shape: Double? = nil, samples k: Int = 4) -> [Double] {
        guard (1...64).contains(side), (1...8).contains(k), (1...1024).contains(width),
              (1...1024).contains(height), luma.count == width * height,
              shape.map({ $0.isFinite && $0 > 0 }) ?? true else { return [] }
        switch placement {
        case .crop(let aspect, let along, let zoom):
            guard aspect.isFinite, aspect > 0, along.isFinite, (0...1).contains(along), zoom.isFinite else { return [] }
            guard let shape else {
                return thumb(luma: luma, width: width,
                             crop: crop(width: width, height: height, aspect: aspect, along: along, zoom: zoom),
                             side: side)
            }
            // A video frame kept as a square grid of a picture this shape: cut the centre
            // to the shape on screen, such as a square library thumbnail of a tall video.
            var out = [Double](repeating: 0, count: side * side)
            guard width >= 1, height >= 1, luma.count >= width * height, aspect > 0, shape > 0 else { return out }
            var rw = 1.0, rh = 1.0
            if shape > aspect { rw = aspect / shape } else { rh = shape / aspect }
            let rx = (1 - rw) * along, ry = (1 - rh) * along
            let n = Double(side), kk = Double(k), fw = Double(width), fh = Double(height)
            luma.withUnsafeBufferPointer { p in
                for r in 0..<side {
                    for c in 0..<side {
                        var sum = 0.0
                        for sy in 0..<k {
                            let y = ry + rh * (Double(r) + (Double(sy) + 0.5) / kk) / n
                            for sx in 0..<k {
                                let x = rx + rw * (Double(c) + (Double(sx) + 0.5) / kk) / n
                                sum += Double(p[min(height - 1, Int(y * fh)) * width + min(width - 1, Int(x * fw))])
                            }
                        }
                        out[r * side + c] = sum / (kk * kk)
                    }
                }
            }
            return out
        case .fit(let screen, let background):
            guard screen.isFinite, screen > 0, background.isFinite else { return [] }
            var out = [Double](repeating: background, count: side * side)
            guard width >= 1, height >= 1, luma.count >= width * height, screen > 0 else { return out }
            let a = shape ?? Double(width) / Double(height)
            var rw = 1.0, rh = 1.0
            if a > screen { rh = screen / a } else { rw = a / screen }
            let rx = (1 - rw) / 2, ry = (1 - rh) / 2
            let n = Double(side), kk = Double(k)
            let fw = Double(width), fh = Double(height)
            luma.withUnsafeBufferPointer { p in
                for r in 0..<side {
                    for c in 0..<side {
                        var sum = 0.0
                        for sy in 0..<k {
                            let v = (Double(r) + (Double(sy) + 0.5) / kk) / n
                            let y = (v - ry) / rh
                            for sx in 0..<k {
                                let u = (Double(c) + (Double(sx) + 0.5) / kk) / n
                                let x = (u - rx) / rw
                                if x >= 0, x < 1, y >= 0, y < 1 {
                                    sum += Double(p[min(height - 1, Int(y * fh)) * width + min(width - 1, Int(x * fw))])
                                } else {
                                    sum += background
                                }
                            }
                        }
                        out[r * side + c] = sum / (kk * kk)
                    }
                }
            }
            return out
        }
    }

    /// How well a picture agrees with the query, and its own pattern. The pattern is of the
    /// picture alone, so two items are never called alike for the bars around them.
    ///
    /// On a whole screen those bars are most of what there is to compare: unrelated photos
    /// of one shape scored 0.93. So the picture's own area has to agree as well, and where
    /// it doesn't, that area is the score.
    static func compare(_ query: [Double], pattern queryPattern: Pattern, side: Int, luma: [UInt8], width: Int,
                        height: Int, placement: Placement, zooms: [Double] = [1]) -> (score: Double, pattern: Pattern) {
        guard case .fit(let screen, _) = placement else {
            // The picture at its best of a few zooms: the right one gains far more than a
            // different one does. Copies are told apart by the unzoomed pattern, so two
            // copies stay copies whichever zoom each scored best at.
            var best = -1.0
            var plain: Pattern?
            for zoom in zooms {
                let shown = pattern(cells(luma: luma, width: width, height: height,
                                          placement: placement.zoomed(zoom), side: side), side: side)
                if plain == nil { plain = shown }
                best = max(best, similarity(queryPattern, shown))
            }
            return (best, plain ?? Pattern(parts: []))
        }
        guard width > 0, height > 0 else { return (-1, Pattern(parts: [])) }
        let shape = Double(width) / Double(height)
        let shown = cells(luma: luma, width: width, height: height, placement: placement, side: side)
        let own = pattern(cells(luma: luma, width: width, height: height, placement: .crop(aspect: shape), side: side),
                          side: side)
        let whole = similarity(queryPattern, pattern(shown, side: side))
        let inside = correlation(area(query, side: side, shape: shape, screen: screen),
                                 area(shown, side: side, shape: shape, screen: screen))
        return (inside < insideMin ? min(whole, inside) : whole, own)
    }

    /// The picture's own area on the whole screen has to agree at least this well.
    static let insideMin = 0.5

    /// Gradients inside the area a picture of this shape covers on the screen, without its
    /// edges and without the parts Photos draws its bars and buttons over.
    private static func area(_ cells: [Double], side n: Int, shape: Double, screen: Double) -> [Double] {
        guard shape > 0, screen > 0 else { return [] }
        let across = min(1, shape / screen), down = min(1, screen / shape)
        let x = Int(((1 - across) / 2 * Double(n)).rounded(.up)) + 1
        let y = Int(((1 - down) / 2 * Double(n)).rounded(.up)) + 1
        return region(cells, side: n, top: max(y, n / 5), bottom: max(y, n / 5 + n / 16), left: x, right: max(x, n / 10))
    }

    /// Photos' page colour behind one item: black, or white in light mode. Read from the
    /// screen's top and bottom rows, which are page and bars more than picture.
    static func background(_ t: [Double], side n: Int) -> Double {
        guard t.count == n * n, n >= 8 else { return 0 }
        var edge: [Double] = []
        for r in Array(0..<3) + Array((n - 3)..<n) {
            edge.append(contentsOf: t[(r * n)..<(r * n + n)])
        }
        edge.sort()
        return edge[edge.count / 2]
    }

    /// Gradients of the cells left after cutting the given rows and columns away.
    static func region(_ cells: [Double], side n: Int, top: Int, bottom: Int, left: Int, right: Int) -> [Double] {
        let w = n - left - right
        let h = n - top - bottom
        guard w >= 2, h >= 2, cells.count == n * n else { return [] }
        var part = [Double]()
        part.reserveCapacity(w * h)
        for y in top..<(n - bottom) {
            part.append(contentsOf: cells[(y * n + left)..<(y * n + left + w)])
        }
        return gradients(part, width: w, height: h)
    }

    /// Times to decode around the coarse frames that came closest, covering the gap to
    /// the neighbouring coarse frames. Bounded, so a long movie stays quick.
    static func refinementTimes(duration: Double, anchors: [Double]) -> [Double] {
        guard duration.isFinite, duration > 0, duration < Double(Int.max / 1200), !anchors.isEmpty else { return [] }
        let step = max(1.0, duration / Double(videoFramesMax))
        let radius = step / 2 + 0.6
        var ticks = Set<Int>()
        for center in anchors.prefix(2) where center.isFinite && center >= 0 && center < duration {
            ticks.insert(Int((center * 600).rounded(.down)))
            let lower = max(0, center - radius)
            let upper = min(duration - 0.05, center + radius)
            guard upper >= lower else { continue }
            let intervals = min(10, max(1, Int(ceil((upper - lower) / 0.25))))
            for index in 0...intervals {
                ticks.insert(Int(((lower + (upper - lower) * Double(index) / Double(intervals)) * 600).rounded()))
            }
        }
        return ticks.sorted().map { Double($0) / 600 }.filter { $0 >= 0 && $0 < duration }
    }

    /// A query against many small video frames, without building arrays per frame.
    /// Both halves are zero-mean and unit length, so a dot product is the correlation.
    struct FrameQuery {
        let side: Int
        private let grad: [Double]
        private let luma: [Double]

        init?(cells: [Double], side: Int) {
            guard side >= 2, cells.count == side * side else { return nil }
            guard let g = FrameQuery.unit(PictureHash.gradients(cells, side: side)),
                  let l = FrameQuery.unit(cells) else { return nil }
            self.side = side
            grad = g
            luma = l
        }

        private static func unit(_ v: [Double]) -> [Double]? {
            guard !v.isEmpty else { return nil }
            let mean = v.reduce(0, +) / Double(v.count)
            let centered = v.map { $0 - mean }
            let norm = centered.reduce(0) { $0 + $1 * $1 }.squareRoot()
            guard norm > 0 else { return nil }
            return centered.map { $0 / norm }
        }

        /// Gradient and plain-picture correlation with one frame of side x side bytes.
        func score(_ frame: [UInt8]) -> (grad: Double, luma: Double) {
            let n = side
            guard frame.count == n * n else { return (-1, -1) }
            return frame.withUnsafeBufferPointer { p in
                var s = 0.0, ss = 0.0, dot = 0.0
                var i = 0
                for r in 0..<n {
                    let row = r * n
                    for c in 0..<(n - 1) {
                        let v = Double(p[row + c + 1]) - Double(p[row + c])
                        s += v; ss += v * v; dot += grad[i] * v; i += 1
                    }
                }
                for r in 0..<(n - 1) {
                    for c in 0..<n {
                        let v = Double(p[(r + 1) * n + c]) - Double(p[r * n + c])
                        s += v; ss += v * v; dot += grad[i] * v; i += 1
                    }
                }
                let spread = ss - s * s / Double(i)
                let g = spread > 0 ? dot / spread.squareRoot() : 0
                var ls = 0.0, lss = 0.0, ldot = 0.0
                for k in 0..<(n * n) {
                    let v = Double(p[k])
                    ls += v; lss += v * v; ldot += luma[k] * v
                }
                let lspread = lss - ls * ls / Double(n * n)
                let l = lspread > 0 ? ldot / lspread.squareRoot() : 0
                return (g, l)
            }
        }
    }

    static func dhash(width: Int, height: Int, lumaAt: (Int, Int) -> UInt8) -> UInt64 {
        if width < 2 || height < 2 { return 0 }
        var hash: UInt64 = 0
        for row in 0..<8 {
            let y = at((row * 2 + 1) * height, 16, height)
            for col in 0..<8 {
                let x0 = at((col * 2 + 1) * width, 18, width)
                let x1 = at(((col + 1) * 2 + 1) * width, 18, width)
                if lumaAt(x0, y) > lumaAt(x1, y) {
                    hash |= UInt64(1) << (63 - (row * 8 + col))
                }
            }
        }
        return hash
    }

    static func luma(r: UInt8, g: UInt8, b: UInt8) -> UInt8 {
        UInt8((Int(r) * 77 + Int(g) * 150 + Int(b) * 29) >> 8)
    }

    /// dHash of the centre of a full photo, cropped to the shape on screen.
    /// A library thumbnail is square; the camera file usually is not. Cropping
    /// both to the same shape is what makes those two pictures comparable.
    static func dhashCrop(luma: [UInt8], width: Int, height: Int, aspect: Double, along: Double = 0.5) -> UInt64 {
        guard (2...1024).contains(width), (2...1024).contains(height), aspect.isFinite,
              aspect >= 0.05, luma.count == width * height else { return 0 }
        let c = crop(width: width, height: height, aspect: aspect, along: along)
        return dhash(width: c.w, height: c.h) { x, y in
            luma[(c.y + y) * width + (c.x + x)]
        }
    }

    struct Crop {
        var x: Int
        var y: Int
        var w: Int
        var h: Int
    }

    /// A full photo cut to the shape it has on screen; along places the cut on the free
    /// axis, 0.5 being the centre.
    static func crop(width: Int, height: Int, aspect: Double, along: Double = 0.5, zoom: Double = 1) -> Crop {
        var c = Crop(x: 0, y: 0, w: width, h: height)
        if width < 2 || height < 2 || !aspect.isFinite || aspect < 0.05 || !along.isFinite || !zoom.isFinite { return c }
        let photo = Double(width) / Double(height)
        let t = min(1, max(0, along))
        if photo > aspect {
            c.w = min(width, max(2, Int((Double(height) * aspect).rounded())))
            c.x = Int((Double(width - c.w) * t).rounded())
        } else if photo < aspect {
            c.h = min(height, max(2, Int((Double(width) / aspect).rounded())))
            c.y = Int((Double(height - c.h) * t).rounded())
        }
        if zoom < 1, zoom > 0.5 {
            let w = max(2, Int((Double(c.w) * zoom).rounded()))
            let h = max(2, Int((Double(c.h) * zoom).rounded()))
            c.x += (c.w - w) / 2
            c.y += (c.h - h) / 2
            c.w = w
            c.h = h
        }
        return c
    }

    /// Cut positions tried when the photo's shape differs from the shape on screen.
    static let alongs: [Double] = [0.5, 0.35, 0.65, 0.2, 0.8, 0.0, 1.0]

    /// Box average into thumbSide x thumbSide cells. Cell bounds are the PC's:
    /// rows [r*h/n, max(that+1, (r+1)*h/n)), and the same for columns.
    static func thumb(luma: [UInt8], width: Int, crop c: Crop, side: Int = thumbSide) -> [Double] {
        let n = side
        var out = [Double](repeating: 0, count: n * n)
        if c.w < 1 || c.h < 1 || luma.count < (c.y + c.h - 1) * width + c.x + c.w { return out }
        for r in 0..<n {
            let y0 = r * c.h / n
            var y1 = (r + 1) * c.h / n
            if y1 <= y0 { y1 = y0 + 1 }
            for col in 0..<n {
                let x0 = col * c.w / n
                var x1 = (col + 1) * c.w / n
                if x1 <= x0 { x1 = x0 + 1 }
                var sum = 0
                for y in y0..<y1 {
                    let row = (c.y + y) * width + c.x
                    for x in x0..<x1 {
                        sum += Int(luma[row + x])
                    }
                }
                out[r * n + col] = Double(sum) / Double((y1 - y0) * (x1 - x0))
            }
        }
        return out
    }

    /// Horizontal then vertical neighbour differences of a thumb.
    static func gradients(_ t: [Double], side: Int = thumbSide) -> [Double] {
        gradients(t, width: side, height: side)
    }

    static func gradients(_ t: [Double], width w: Int, height h: Int) -> [Double] {
        var g = [Double]()
        if w < 2 || h < 2 || t.count != w * h { return g }
        g.reserveCapacity(2 * w * h - w - h)
        for r in 0..<h {
            for c in 0..<(w - 1) {
                g.append(t[r * w + c + 1] - t[r * w + c])
            }
        }
        for r in 0..<(h - 1) {
            for c in 0..<w {
                g.append(t[(r + 1) * w + c] - t[r * w + c])
            }
        }
        return g
    }

    /// Normalised correlation, so the video's brightness and contrast do not matter.
    static func correlation(_ a: [Double], _ b: [Double]) -> Double {
        if a.isEmpty || a.count != b.count { return 0 }
        let ma = a.reduce(0, +) / Double(a.count)
        let mb = b.reduce(0, +) / Double(b.count)
        var ab = 0.0
        var aa = 0.0
        var bb = 0.0
        for i in a.indices {
            let x = a[i] - ma
            let y = b[i] - mb
            ab += x * y
            aa += x * x
            bb += y * y
        }
        if aa <= 0 || bb <= 0 { return 0 }
        return ab / (aa * bb).squareRoot()
    }

    /// A thumbSide thumb averaged down to side x side cells.
    static func shrink(_ t: [Double], to side: Int) -> [Double] {
        let n = thumbSide
        if t.count != n * n || side < 1 || n % side != 0 { return [] }
        let k = n / side
        var out = [Double](repeating: 0, count: side * side)
        for r in 0..<side {
            for c in 0..<side {
                var sum = 0.0
                for y in 0..<k {
                    for x in 0..<k {
                        sum += t[(r * k + y) * n + c * k + x]
                    }
                }
                out[r * side + c] = sum / Double(k * k)
            }
        }
        return out
    }

    /// Cells as two hex digits each, the same layout as the PC sends.
    static func hex(_ cells: [Double]) -> String {
        let digits = Array("0123456789abcdef")
        var out = ""
        out.reserveCapacity(cells.count * 2)
        for value in cells {
            let byte = Int(min(255, max(0, value.rounded())))
            out.append(digits[byte >> 4])
            out.append(digits[byte & 15])
        }
        return out
    }

    /// The fourth field of PULL: thumbSide squared bytes as hex.
    static func parseThumb(_ hex: Substring) -> [Double]? {
        parseCells(hex, side: thumbSide)
    }

    /// side squared bytes as hex, such as the fifth PULL field at detailSide.
    static func parseCells(_ hex: Substring, side: Int) -> [Double]? {
        guard (1...64).contains(side) else { return nil }
        let n = side * side
        guard hex.utf8.count == n * 2 else { return nil }
        let bytes = Array(hex.utf8)
        var out = [Double]()
        out.reserveCapacity(n)
        var high: UInt8 = 0
        for (i, ch) in bytes.enumerated() {
            let v: UInt8
            switch ch {
            case 48...57: v = ch - 48
            case 97...102: v = ch - 87
            case 65...70: v = ch - 55
            default: return nil
            }
            if i % 2 == 0 {
                high = v
            } else {
                out.append(Double(high * 16 + v))
            }
        }
        return out
    }

    struct Pick {
        var index: Int?
        var closest = 65
    }

    static func pick(query: UInt64, queryAspect: Double, hashes: [UInt64], aspects: [Double]) -> Pick {
        var best = -1
        var bestDistance = 65
        var second = 65
        for index in hashes.indices {
            if queryAspect > 0, index < aspects.count, aspects[index] > 0,
               !aspectMatches(aspects[index], queryAspect) {
                continue
            }
            let distance = (query ^ hashes[index]).nonzeroBitCount
            if distance < bestDistance {
                second = bestDistance
                bestDistance = distance
                best = index
            } else if distance < second {
                second = distance
            }
        }
        guard best >= 0 else { return Pick() }
        let unique = bestDistance <= matchMax && second >= bestDistance + matchGap
        return Pick(index: unique ? best : nil, closest: bestDistance)
    }

    /// The camera file's stored shape can be the other way up from the screen.
    private static func aspectMatches(_ stored: Double, _ query: Double) -> Bool {
        if abs(stored - query) / query <= aspectTol { return true }
        let turned = 1 / query
        return abs(stored - turned) / turned <= aspectTol
    }

    private static func at(_ numer: Int, _ denom: Int, _ limit: Int) -> Int {
        if limit < 1 { return 0 }
        let value = numer / denom
        if value < 0 { return 0 }
        if value >= limit { return limit - 1 }
        return value
    }
}
