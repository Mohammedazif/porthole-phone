import Foundation
#if canImport(Compression)
import Compression
#endif

struct ZIPPreview {
    struct Entry: Identifiable {
        let id: Int
        let path: String
        let bytes: UInt64
        let compressed: UInt64
        let localHeader: UInt64
        let method: UInt16
        let flags: UInt16
        let checksum: UInt32
        var isFolder: Bool { path.hasSuffix("/") }
        var canRead: Bool {
            !isFolder && flags & 1 == 0 && (method == 0 || method == 8) &&
                bytes <= ZIPPreview.entryLimit && compressed <= ZIPPreview.entryLimit
        }
    }

    let entries: [Entry]
    let count: UInt64
    private static let entryLimit: UInt64 = 16 * 1024 * 1024
    private enum Failure: Error { case invalid, unsupported }

    static func read(_ url: URL) throws -> ZIPPreview {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        let tailOffset = size - min(size, 65_557)
        let tail = try read(file, at: tailOffset, length: Int(size - tailOffset))
        guard tail.count >= 22, let end = (0...(tail.count - 22)).reversed().first(where: {
            tail.u32($0) == 0x06054b50 && $0 + 22 + Int(tail.u16($0 + 20)) == tail.count
        }), tail.u16(end + 4) == 0, tail.u16(end + 6) == 0,
            tail.u16(end + 8) == tail.u16(end + 10) else { throw Failure.invalid }
        var count = UInt64(tail.u16(end + 10))
        var length = UInt64(tail.u32(end + 12))
        var offset = UInt64(tail.u32(end + 16))
        let endOffset = tailOffset + UInt64(end)
        if count == UInt16.max || length == UInt32.max || offset == UInt32.max {
            guard endOffset >= 20 else { throw Failure.invalid }
            let locator = try read(file, at: endOffset - 20, length: 20)
            let recordOffset = locator.u64(8)
            guard locator.u32(0) == 0x07064b50, locator.u32(4) == 0, locator.u32(16) == 1,
                  endOffset >= 76, recordOffset <= endOffset - 76 else { throw Failure.invalid }
            let record = try read(file, at: recordOffset, length: 56)
            guard record.u32(0) == 0x06064b50, record.u32(16) == 0, record.u32(20) == 0,
                  record.u64(24) == record.u64(32) else { throw Failure.invalid }
            count = record.u64(32)
            length = record.u64(40)
            offset = record.u64(48)
        }
        guard offset <= endOffset, length <= endOffset - offset else { throw Failure.invalid }
        let directory = try read(file, at: offset, length: Int(min(length, 4 * 1024 * 1024)))
        var entries: [Entry] = []
        var position = 0
        for index in 0..<Int(min(count, 512)) {
            guard position + 46 <= directory.count, directory.u32(position) == 0x02014b50 else {
                if length > directory.count { break }
                throw Failure.invalid
            }
            let nameEnd = position + 46 + Int(directory.u16(position + 28))
            let extraEnd = nameEnd + Int(directory.u16(position + 30))
            let next = extraEnd + Int(directory.u16(position + 32))
            guard next <= directory.count else {
                if length > directory.count { break }
                throw Failure.invalid
            }
            let name = directory.subdata(in: (position + 46)..<nameEnd)
            let path = String(data: name, encoding: .utf8) ?? String(decoding: name, as: UTF8.self)
            let values = zip64(directory, extra: nameEnd..<extraEnd, values: [directory.u32(position + 24),
                directory.u32(position + 20), directory.u32(position + 42)])
            entries.append(Entry(id: index, path: path, bytes: values[0], compressed: values[1],
                                 localHeader: values[2], method: directory.u16(position + 10),
                                 flags: directory.u16(position + 8), checksum: directory.u32(position + 16)))
            position = next
        }
        return ZIPPreview(entries: entries, count: count)
    }

    private static func zip64(_ data: Data, extra: Range<Int>, values: [UInt32]) -> [UInt64] {
        var pos = extra.lowerBound
        while pos + 4 <= extra.upperBound {
            let next = pos + 4 + Int(data.u16(pos + 2))
            guard next <= extra.upperBound else { break }
            if data.u16(pos) == 1 {
                var cursor = pos + 4
                return values.map { value in
                    guard value == UInt32.max else { return UInt64(value) }
                    guard cursor + 8 <= next else { return UInt64.max }
                    defer { cursor += 8 }
                    return data.u64(cursor)
                }
            }
            pos = next
        }
        return values.map { $0 == UInt32.max ? UInt64.max : UInt64($0) }
    }

    static func contents(of entry: Entry, in url: URL) throws -> Data {
        guard entry.canRead else { throw Failure.unsupported }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        guard size >= 30, entry.localHeader <= size - 30 else { throw Failure.invalid }
        let header = try read(file, at: entry.localHeader, length: 30)
        guard header.u32(0) == 0x04034b50, header.u16(6) & 1 == 0, header.u16(8) == entry.method else {
            throw Failure.invalid
        }
        let start = entry.localHeader + 30 + UInt64(header.u16(26)) + UInt64(header.u16(28))
        guard start <= size, entry.compressed <= size - start else { throw Failure.invalid }
        let source = try read(file, at: start, length: Int(entry.compressed))
        let output = entry.method == 0 ? source : try inflate(source, count: Int(entry.bytes))
        guard output.count == entry.bytes, crc(output) == entry.checksum else { throw Failure.invalid }
        return output
    }

    private static func inflate(_ source: Data, count: Int) throws -> Data {
        #if canImport(Compression)
        guard !source.isEmpty else { throw Failure.invalid }
        var result = Data(count: count + 1)
        let decoded = result.withUnsafeMutableBytes { out in
            source.withUnsafeBytes { input in
                compression_decode_buffer(out.bindMemory(to: UInt8.self).baseAddress!, out.count,
                                          input.bindMemory(to: UInt8.self).baseAddress!, input.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        guard decoded == count else { throw Failure.invalid }
        result.count = count
        return result
        #else
        throw Failure.unsupported
        #endif
    }

    private static func read(_ file: FileHandle, at offset: UInt64, length: Int) throws -> Data {
        if length == 0 { return Data() }
        try file.seek(toOffset: offset)
        guard let data = try file.read(upToCount: length), data.count == length else { throw Failure.invalid }
        return data
    }

    private static let crcTable: [UInt32] = (0..<256).map { index in
        (0..<8).reduce(UInt32(index)) { crc, _ in (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xedb88320) }
    }

    private static func crc(_ data: Data) -> UInt32 {
        ~data.reduce(UInt32.max) { crc, byte in (crc >> 8) ^ crcTable[Int((crc ^ UInt32(byte)) & 255)] }
    }
}

private extension Data {
    func u16(_ i: Int) -> UInt16 { UInt16(self[i]) | (UInt16(self[i + 1]) << 8) }
    func u32(_ i: Int) -> UInt32 { UInt32(u16(i)) | (UInt32(u16(i + 2)) << 16) }
    func u64(_ i: Int) -> UInt64 { UInt64(u32(i)) | (UInt64(u32(i + 4)) << 32) }
}
