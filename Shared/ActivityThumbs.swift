import AVFoundation
import Foundation
import QuickLookThumbnailing
import UIKit
import UniformTypeIdentifiers

/// The picture beside a file in Activity: the photo, a video's frame, a
/// document's first page, as iOS draws it. Saved when the file is sent or
/// received, so the row keeps it after the original moves. Kept in the app
/// group, so the Share Sheet can save one for what it sends too.
enum ActivityThumbs {
    struct Meta: Codable, Equatable {
        /// A video's or a recording's length, for the badge.
        var duration: TimeInterval? = nil
        /// Where a sent item came from, so it can be previewed later.
        var source: TransferSource? = nil
    }

    /// Rows draw 48 pt; fit the cached picture within 192 × 192 pixels.
    static let side: CGFloat = 96
    private static let diskLimit = 16 * 1024 * 1024
    private static let cache: NSCache<NSUUID, UIImage> = {
        let cache = NSCache<NSUUID, UIImage>()
        cache.countLimit = 24
        return cache
    }()
    private static let queue = DispatchQueue(label: "porthole.activity-thumbs", qos: .utility)
    private static var trimScheduled = false

    private static var folder: URL? {
        PortholeAppGroup.containerURL?.appendingPathComponent("ActivityThumbs", isDirectory: true)
    }

    private static func file(_ id: UUID, _ ext: String) -> URL? {
        folder?.appendingPathComponent("\(id.uuidString).\(ext)")
    }

    /// Saves a row's picture and details. A nil image keeps the type icon.
    static func store(_ image: UIImage?, meta: Meta?, for id: UUID) {
        queue.sync { write(image, meta: meta, for: id) }
    }

    private static func write(_ image: UIImage?, meta: Meta?, for id: UUID) {
        guard let folder else { return }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var excluded = folder
            try? excluded.setResourceValues(values)
            if let image, let url = file(id, "jpg") {
                let small = scaled(image)
                if let data = small.jpegData(compressionQuality: 0.82) {
                    try data.write(to: url, options: .atomic)
                    cache.setObject(small, forKey: id as NSUUID)
                    scheduleTrim(in: folder)
                }
            }
            if let meta, let url = file(id, "json") {
                let previous = self.meta(for: id)
                let details = Meta(duration: meta.duration ?? previous?.duration,
                                   source: meta.source ?? previous?.source)
                try JSONEncoder().encode(details).write(to: url, options: .atomic)
            }
            DispatchQueue.main.async { NotificationCenter.default.post(name: .portholeActivityThumb, object: id) }
        } catch {
            DiagnosticLog.note("activity thumbnail: could not save (\(error.localizedDescription))")
        }
    }

    static func image(for id: UUID) async -> UIImage? {
        if let hit = cache.object(forKey: id as NSUUID) { return hit }
        guard let url = file(id, "jpg") else { return nil }
        return await withCheckedContinuation { continuation in
            queue.async {
                let image = UIImage(contentsOfFile: url.path).map(scaled)?.preparingForDisplay()
                if let image { cache.setObject(image, forKey: id as NSUUID) }
                continuation.resume(returning: image)
            }
        }
    }

    static func meta(for id: UUID) -> Meta? {
        guard let url = file(id, "json"), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Meta.self, from: data)
    }

    static func rememberSource(_ source: TransferSource, for id: UUID) {
        guard !source.isStaged else { return }
        guard meta(for: id)?.source != source else { return }
        store(nil, meta: Meta(source: source), for: id)
    }

    static func remove(_ ids: [UUID]) {
        queue.sync {
            for id in ids {
                cache.removeObject(forKey: id as NSUUID)
                for ext in ["jpg", "json"] {
                    if let url = file(id, ext) { try? FileManager.default.removeItem(at: url) }
                }
            }
        }
    }

    static func clearImages() throws {
        try queue.sync {
            cache.removeAllObjects()
            if let folder, FileManager.default.fileExists(atPath: folder.path) {
                try trimImages(in: folder, limit: 0)
            }
        }
    }

    private static func scheduleTrim(in folder: URL) {
        guard !trimScheduled else { return }
        trimScheduled = true
        queue.asyncAfter(deadline: .now() + .milliseconds(250)) {
            trimScheduled = false
            try? trimImages(in: folder)
        }
    }

    private static func trimImages(in folder: URL, limit: Int = diskLimit) throws {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        let images = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
            .compactMap { url -> (url: URL, id: UUID, bytes: Int, date: Date)? in
                guard url.pathExtension == "jpg", let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                      let values = try? url.resourceValues(forKeys: keys) else { return nil }
                return (url, id, max(1, values.totalFileAllocatedSize ?? values.fileSize ?? 0),
                        values.contentModificationDate ?? .distantPast)
            }
        var bytes = images.reduce(0) { $0 + $1.bytes }
        guard bytes > limit else { return }
        for image in images.sorted(by: { $0.date < $1.date }) {
            do { try FileManager.default.removeItem(at: image.url) }
            catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
            cache.removeObject(forKey: image.id as NSUUID)
            bytes -= image.bytes
            if bytes <= limit { break }
        }
    }

    /// Drops pictures whose rows are gone. Anything from the last day stays,
    /// as a Share Sheet send can land in Activity a little later.
    static func prune(keeping ids: Set<UUID>) {
        queue.async {
            guard let folder,
                  let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
            let cutoff = Date().addingTimeInterval(-86_400)
            for name in names {
                guard let id = UUID(uuidString: (name as NSString).deletingPathExtension), !ids.contains(id) else { continue }
                let url = folder.appendingPathComponent(name)
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if let modified, modified > cutoff { continue }
                try? FileManager.default.removeItem(at: url)
                if url.pathExtension == "jpg" { cache.removeObject(forKey: id as NSUUID) }
            }
            try? trimImages(in: folder)
        }
    }

    /// The picture iOS draws for a file, and its length if it plays.
    static func capture(id: UUID, fileAt url: URL, source: TransferSource? = nil) async {
        let image = await thumbnail(of: url)
        let length = await duration(of: url)
        store(image, meta: Meta(duration: length, source: source), for: id)
    }

    static func thumbnail(of url: URL) async -> UIImage? {
        try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request(for: url)).uiImage
    }

    private static func request(for url: URL) -> QLThumbnailGenerator.Request {
        QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: side, height: side),
                                     scale: 2, representationTypes: .thumbnail)
    }

    /// Give Quick Look a bounded window to read a file before its transfer deletes it.
    static func captureStaged(id: UUID, at url: URL, completion: @escaping () -> Void) {
        queue.async {
            if let picture = file(id, "jpg"), FileManager.default.fileExists(atPath: picture.path) {
                completion()
                return
            }
            let request = Self.request(for: url)
            let generator = QLThumbnailGenerator.shared
            let timeout = DispatchWorkItem {
                generator.cancel(request)
                completion()
            }
            queue.asyncAfter(deadline: .now() + 1) {
                guard !timeout.isCancelled else { return }
                timeout.perform()
                timeout.cancel()
            }
            generator.generateBestRepresentation(for: request) { representation, _ in
                queue.async {
                    guard !timeout.isCancelled else { return }
                    timeout.cancel()
                    if let representation { write(representation.uiImage, meta: nil, for: id) }
                    completion()
                }
            }
        }
    }

    static func duration(of url: URL) async -> TimeInterval? {
        guard let type = UTType(filenameExtension: url.pathExtension),
              type.conforms(to: .audiovisualContent) else { return nil }
        guard let time = try? await AVURLAsset(url: url).load(.duration), time.isNumeric else { return nil }
        return time.seconds > 0 ? time.seconds : nil
    }

    /// 4:12, or 2:18:40 past an hour.
    static func format(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        let hours = total / 3600, minutes = (total % 3600) / 60, rest = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest)
                         : String(format: "%d:%02d", minutes, rest)
    }

    private static func scaled(_ image: UIImage) -> UIImage {
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let longest = max(pixels.width, pixels.height)
        let target = side * 2
        guard longest > target else { return image }
        let factor = target / longest
        let size = CGSize(width: max(1, (pixels.width * factor).rounded()),
                          height: max(1, (pixels.height * factor).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

extension Notification.Name {
    /// A row's picture was saved; its id is the notification's object.
    static let portholeActivityThumb = Notification.Name("porthole.activityThumb")
}
