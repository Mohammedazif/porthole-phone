import Foundation

/// Reads archive metadata for file types that Quick Look cannot render.
struct ZIPContents {
    struct Entry: Identifiable {
        let id: Int
        let path: String
        let bytes: UInt64?

        var isFolder: Bool { path.hasSuffix("/") }
        var fileExtension: String { (path as NSString).pathExtension.lowercased() }
    }

    let entries: [Entry]

    func containsOnlyFiles(withExtensions extensions: Set<String>) -> Bool {
        entries.allSatisfy { $0.isFolder || extensions.contains($0.fileExtension) }
    }

    private enum Failure: Error { case invalid }

    static func read(_ url: URL) throws -> ZIPContents? {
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
            guard endOffset >= 76 else { throw Failure.invalid }
            let locator = try read(file, at: endOffset - 20, length: 20)
            let recordOffset = locator.u64(8)
            guard locator.u32(0) == 0x07064b50, locator.u32(4) == 0, locator.u32(16) == 1,
                  recordOffset <= endOffset - 76 else { throw Failure.invalid }
            let record = try read(file, at: recordOffset, length: 56)
            guard record.u32(0) == 0x06064b50, record.u32(16) == 0, record.u32(20) == 0,
                  record.u64(24) == record.u64(32) else { throw Failure.invalid }
            count = record.u64(32)
            length = record.u64(40)
            offset = record.u64(48)
        }
        // A partial directory cannot establish that all the entries are unsupported.
        guard count <= 512, length <= 4 * 1024 * 1024 else { return nil }
        guard offset <= endOffset, length <= endOffset - offset else { throw Failure.invalid }
        let directory = try read(file, at: offset, length: Int(length))
        var entries: [Entry] = []
        var position = 0
        for index in 0..<Int(count) {
            guard position + 46 <= directory.count, directory.u32(position) == 0x02014b50 else { throw Failure.invalid }
            let start = position + 46
            let nameEnd = start + Int(directory.u16(position + 28))
            let extraEnd = nameEnd + Int(directory.u16(position + 30))
            let next = extraEnd + Int(directory.u16(position + 32))
            guard nameEnd > start, next <= directory.count else { throw Failure.invalid }
            let name = directory.subdata(in: start..<nameEnd)
            let path = String(decoding: name, as: UTF8.self)
            let size = directory.u32(position + 24)
            let bytes = size == UInt32.max ? zip64Size(directory, extra: nameEnd..<extraEnd) : UInt64(size)
            entries.append(Entry(id: index, path: path, bytes: bytes))
            position = next
        }
        guard position == directory.count else { return nil }
        return ZIPContents(entries: entries)
    }

    private static func zip64Size(_ data: Data, extra: Range<Int>) -> UInt64? {
        var position = extra.lowerBound
        while position + 4 <= extra.upperBound {
            let next = position + 4 + Int(data.u16(position + 2))
            guard next <= extra.upperBound else { break }
            if data.u16(position) == 1, position + 12 <= next {
                return data.u64(position + 4)
            }
            position = next
        }
        return nil
    }

    private static func read(_ file: FileHandle, at offset: UInt64, length: Int) throws -> Data {
        if length == 0 { return Data() }
        try file.seek(toOffset: offset)
        guard let data = try file.read(upToCount: length), data.count == length else { throw Failure.invalid }
        return data
    }
}

private extension Data {
    func u16(_ i: Int) -> UInt16 { UInt16(self[i]) | (UInt16(self[i + 1]) << 8) }
    func u32(_ i: Int) -> UInt32 { UInt32(u16(i)) | (UInt32(u16(i + 2)) << 16) }
    func u64(_ i: Int) -> UInt64 { UInt64(u32(i)) | (UInt64(u32(i + 4)) << 32) }
}
