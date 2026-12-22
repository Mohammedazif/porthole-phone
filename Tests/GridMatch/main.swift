import Foundation

func require(_ condition: Bool, _ message: String) {
    guard condition else {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }
}

/// The same pictures on every run.
struct Dice {
    var state: UInt64
    mutating func next(_ below: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int((state >> 33) % UInt64(below))
    }
}

/// A made-up photo: soft blobs, the way a small copy of a real one looks.
/// Shots of a burst share a scene and differ by a moving subject.
func picture(scene: Int, shot: Int, width w: Int, height h: Int) -> GridMatch.Picture {
    var dice = Dice(state: UInt64(scene) &* 7919 &+ 17)
    let blobs = (0..<9).map { _ in
        (x: Double(dice.next(100)) / 100, y: Double(dice.next(100)) / 100, r: 0.08 + Double(dice.next(25)) / 100,
         v: Double(dice.next(400)) - 200)
    }
    let subject = (x: 0.2 + 0.09 * Double(shot), y: 0.5 + 0.03 * Double(shot % 3))
    var luma = [UInt8](repeating: 0, count: w * h)
    for y in 0..<h {
        for x in 0..<w {
            let u = Double(x) / Double(w), v = Double(y) / Double(h)
            var sum = 120.0
            for b in blobs { sum += b.v * exp(-((u - b.x) * (u - b.x) + (v - b.y) * (v - b.y)) / (b.r * b.r)) }
            sum += 110 * exp(-((u - subject.x) * (u - subject.x) + (v - subject.y) * (v - subject.y)) / 0.012)
            luma[y * w + x] = UInt8(max(0, min(255, sum)))
        }
    }
    return GridMatch.Picture(luma: luma, width: w, height: h)
}

/// The thumbnail Photos draws for it, as the PC cuts it out: square, with a little noise.
func onScreen(_ p: GridMatch.Picture, _ dice: inout Dice, along: Double = 0.5) -> [UInt8] {
    let crop = PictureHash.crop(width: p.width, height: p.height, aspect: 1, along: along)
    return PictureHash.thumb(luma: p.luma, width: p.width, crop: crop, side: GridMatch.side).map {
        UInt8(max(0, min(255, $0 + Double(dice.next(5)) - 2)))
    }
}

// 1,200 items; every sixth run of ten is a burst.
let count = 1200
let pictures: [GridMatch.Picture] = Parallel.map(count) { i in
    let burst = i / 10 % 6 == 0
    return picture(scene: burst ? 100_000 + i / 10 : i, shot: burst ? i % 10 : 0,
                   width: i % 4 == 0 ? 64 : 48, height: i % 4 == 0 ? 48 : 64)
}
let library = GridMatch.Library(pictures)
let byDate = GridMatch.Order(name: "library", items: (0..<Int32(count)).map { $0 })
let album = GridMatch.Order(name: "album", items: stride(from: Int32(count) - 1, to: 0, by: -7).map { $0 })
var dice = Dice(state: 99)

func screen(_ items: [Int], columns: Int, pressed: Int) -> GridMatch.Query {
    GridMatch.Query(columns: columns, pressed: pressed,
                    cells: items.map { onScreen(pictures[$0], &dice, along: $0 % 5 == 0 ? 0.35 : 0.5) })!
}

// Every thumbnail of a burst, in the middle of the library.
for pressed in 0..<18 {
    let first = 597
    let found = GridMatch.find(screen(Array(first..<(first + 18)), columns: 3, pressed: pressed), in: library, orders: [byDate, album])
    require(found.item == first + pressed, "burst thumbnail \(pressed): \(found)")
}
// The first and last screens of the library, and one part way.
for first in [0, 333, count - 40] {
    let found = GridMatch.find(screen(Array(first..<(first + 40)), columns: 5, pressed: 21), in: library, orders: [byDate, album])
    require(found.item == first + 21, "library at \(first): \(found)")
}
// An album has its own order, and can run the other way.
let shown = album.items[30..<48].map(Int.init)
require(GridMatch.find(screen(shown, columns: 3, pressed: 7), in: library, orders: [byDate, album]).item == shown[7], "album")
require(GridMatch.find(screen(shown.reversed(), columns: 3, pressed: 7), in: library, orders: [byDate, album]).item
    == shown.reversed()[7], "album, other way round")

// A thumbnail the library doesn't hold moves everything after it one place on.
for pressed in [2, 12] {
    var items = Array(700..<718)
    items.insert(5, at: 6)
    items.removeLast()
    let found = GridMatch.find(screen(items, columns: 3, pressed: pressed), in: library, orders: [byDate])
    require(found.item == items[pressed], "item beside one that isn't in the library: \(found)")
}
// Dragging that thumbnail itself must not send its neighbour.
do {
    var cells = (700..<718).map { onScreen(pictures[$0], &dice) }
    cells.insert(onScreen(picture(scene: 777_777, shot: 0, width: 48, height: 64), &dice), at: 8)
    cells.removeLast()
    let found = GridMatch.find(GridMatch.Query(columns: 3, pressed: 8, cells: cells)!, in: library, orders: [byDate])
    require(found.item == nil, "an item that isn't in the library: \(found)")
}
// An item without a small copy is known by its place.
do {
    let missing = 710
    var items = byDate.items
    items[missing] = Int32(count)
    let found = GridMatch.find(screen(Array(702..<720), columns: 3, pressed: 8), in: library,
                               orders: [GridMatch.Order(name: "library", items: items)])
    require(found.item == count, "an item without a small copy: \(found)")
}
// Thumbnails from somewhere else, and a stopped search, find nothing.
do {
    let cells = (0..<18).map { onScreen(picture(scene: 500_000 + $0, shot: 0, width: 48, height: 64), &dice) }
    let other = GridMatch.find(GridMatch.Query(columns: 3, pressed: 4, cells: cells)!, in: library, orders: [byDate, album])
    require(other.item == nil && other.choices.isEmpty, "another library: \(other)")
    let query = screen(Array(100..<118), columns: 3, pressed: 4)
    require(GridMatch.find(query, in: library, orders: [byDate]) { false }.item == nil, "stopped search")
    require(GridMatch.find(query, in: library, orders: []).item == nil, "no orders")
    require(GridMatch.find(query, in: GridMatch.Library([]), orders: [byDate]).item == nil, "empty library")
}

// The PC's line: GRID <columns> <pressed> <count> <hex>.
let hex = String(repeating: "0a", count: 256) + String(repeating: "ff", count: 5 * 256)
let parsed = GridMatch.Query(line: "GRID 3 4 6 " + hex)
require(parsed?.columns == 3 && parsed?.pressed == 4 && parsed?.cells.count == 6, "PC line")
require(parsed?.cells[0].allSatisfy { $0 == 10 } == true && parsed?.cells[5].allSatisfy { $0 == 255 } == true, "PC line cells")
for line in ["GRID 3 4 6 " + hex.dropLast(), "GRID 3 6 6 " + hex, "GRID 3 -1 6 " + hex, "GRID 4 4 6 " + hex,
             "GRID 1 4 6 " + hex, "GRID 3 4 41 " + hex, "GRID 3 4 0 ", "GRID 3 4 6 " + hex.uppercased(),
             "GRID 3 4 6", "GRID", "PULL 3 4 6 " + hex, "GRID 3 4 6 " + hex + " 1"] {
    require(GridMatch.Query(line: line) == nil, "accepted \(line.prefix(24))")
}
print("Grid match checks passed")
