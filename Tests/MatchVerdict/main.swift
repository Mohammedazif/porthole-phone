import Foundation

/// The scores here are ones an iPhone reported for real drags.
struct Random { var state: UInt64
    mutating func next() -> Double { state = state &* 6364136223846793005 &+ 1442695040888963407; return Double(state >> 33) / Double(1 << 31) } }

/// A smooth picture of its own for each seed; shift moves it, as in the next shot of a burst.
func picture(_ seed: UInt64, width: Int, height: Int, shift: Double = 0) -> [UInt8] {
    var random = Random(state: seed &* 7919)
    for _ in 0..<4 { _ = random.next() }
    let blobs = (0..<14).map { _ in (x: random.next(), y: random.next(), r: 0.05 + random.next() * 0.2, light: random.next() * 220 - 110) }
    return (0..<(width * height)).map { i in
        let x = (Double(i % width) + 0.5) / Double(width) + shift, y = (Double(i / width) + 0.5) / Double(height)
        let light = blobs.reduce(128.0) { $0 + $1.light * exp(-((x - $1.x) * (x - $1.x) + (y - $1.y) * (y - $1.y)) / ($1.r * $1.r)) }
        return UInt8(min(255, max(0, light)))
    }
}
func pattern(_ seed: UInt64, shift: Double = 0) -> PictureHash.Pattern {
    PictureHash.pattern(PictureHash.cells(luma: picture(seed, width: 96, height: 96, shift: shift), width: 96, height: 96,
                                          placement: .crop(aspect: 1), side: 64), side: 64)
}
func judge(_ items: [(Double, PictureHash.Pattern)], lead: Double = 0) -> MatchVerdict { MatchVerdict.judge(items, roughLead: lead) }

let a = pattern(1), b = pattern(2), c = pattern(3), next = pattern(1, shift: 0.04)
let shots = PictureHash.similarity(a, next)
precondition(shots >= MatchVerdict.alike && shots < PictureHash.copyMin, "the burst shots must be alike but no copies: \(shots)")
precondition(PictureHash.similarity(a, b) < MatchVerdict.alike)

// Different pictures close together: none is the one, so nobody is asked.
for (best, second) in [(0.762, 0.758), (0.771, 0.767), (0.636, 0.631), (0.814, 0.800), (0.930, 0.928)] {
    precondition(judge([(best, a), (second, b), (second - 0.01, c)]) == .none, "asked about unrelated items at \(best)")
}
// The right item, far ahead.
for (best, second) in [(0.814, 0.324), (0.820, 0.342), (0.883, 0.497), (0.956, 0.450), (0.888, 0.510)] {
    precondition(judge([(best, a), (second, b)]) == .sure, "not sure at \(best)")
}
precondition(judge([(0.959, a)], lead: 0.4) == .sure)
// A likely one: the person confirms it.
precondition(judge([(0.750, a), (0.400, b)]) == .ask([0]))
precondition(judge([(0.690, a), (0.200, b)]) == .none)
// Two shots of a burst: only the person can tell. An unrelated item isn't offered with them.
precondition(judge([(0.960, a), (0.950, next)]) == .ask([0, 1]))
precondition(judge([(0.960, a), (0.955, b), (0.950, next)]) == .ask([0, 2]))
// A copy doesn't compete with the original.
precondition(judge([(0.960, a), (0.960, a), (0.500, b)]) == .sure)
precondition(judge([]) == .none)

// A whole screen: the item between Photos' bars, on black.
func screen(_ luma: [UInt8], _ width: Int, _ height: Int, side: Int) -> [Double] {
    var cells = PictureHash.cells(luma: luma, width: width, height: height,
                                  placement: .fit(screen: 0.462, background: 0), side: side)
    for row in Array(0..<(side / 16)) + Array((side - side / 10)..<side) { for column in 0..<side where column % 7 < 4 { cells[row * side + column] = 200 } }
    return cells
}
for (width, height) in [(240, 320), (320, 240), (180, 320), (320, 180), (240, 240)] {
    let query = screen(picture(11, width: width, height: height), width, height, side: 64)
    let shown = PictureHash.pattern(query, side: 64)
    func score(_ seed: UInt64) -> Double {
        PictureHash.compare(query, pattern: shown, side: 64, luma: picture(seed, width: width, height: height),
                            width: width, height: height, placement: .fit(screen: 0.462, background: 0)).score
    }
    precondition(score(11) >= MatchVerdict.certain, "\(width)x\(height): the right item scored \(score(11))")
    for other in UInt64(12)..<24 {
        precondition(score(other) < PictureHash.insideMin, "\(width)x\(height): another item of its shape scored \(score(other))")
    }
}
print("Match verdict checks passed")
