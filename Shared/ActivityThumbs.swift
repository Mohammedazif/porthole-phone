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

    /// Points on the shorter side; rows draw 48 pt, so this stays sharp at 2x.
    static let side: CGFloat = 96
    private static let cache = NSCache<NSUUID, UIImage>()
    private static let metaLock = NSLock()
    private static var metaCache: [UUID: Meta] = [:]
    private static let queue = DispatchQueue(label: "porthole.activity-thumbs", qos: .utility)

    private static var folder: URL? {
        PortholeAppGroup.containerURL?.appendingPathComponent("ActivityThumbs", isDirectory: true)
    }

    private static func file(_ id: UUID, _ ext: String) -> URL? {
        folder?.appendingPathComponent("\(id.uuidString).\(ext)")
    }

    /// Saves a row's picture and details. A nil image keeps the type icon.
    static func store(_ image: UIImage?, meta: Meta?, for id: UUID) {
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
                }
            }
            if let meta, let url = file(id, "json") {
                try JSONEncoder().encode(meta).write(to: url, options: .atomic)
                metaLock.lock(); metaCache[id] = meta; metaLock.unlock()
            }
            DispatchQueue.main.async { NotificationCenter.default.post(name: .portholeActivityThumb, object: id) }
        } catch {
            DiagnosticLog.note("activity thumbnail: could not save (\(error.localizedDescription))")
        }
    }

    static func image(for id: UUID) async -> UIImage? {
        if let hit = cache.object(forKey: id as NSUUID) { return hit }
        guard let url = file(id, "jpg") else { return nil }
        let image: UIImage? = await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: UIImage(contentsOfFile: url.path)?.preparingForDisplay()) }
        }
        if let image { cache.setObject(image, forKey: id as NSUUID) }
        return image
    }

    static func meta(for id: UUID) -> Meta? {
        metaLock.lock()
        let known = metaCache[id]
        metaLock.unlock()
        if let known { return known }
        guard let url = file(id, "json"), let data = try? Data(contentsOf: url),
              let meta = try? JSONDecoder().decode(Meta.self, from: data) else { return nil }
        metaLock.lock(); metaCache[id] = meta; metaLock.unlock()
        return meta
    }

    static func rememberSource(_ source: TransferSource, for id: UUID) {
        guard !source.isStaged else { return }
        var details = meta(for: id) ?? Meta()
        guard details.source != source else { return }
        details.source = source
        store(nil, meta: details, for: id)
    }

    static func remove(_ ids: [UUID]) {
        for id in ids {
            cache.removeObject(forKey: id as NSUUID)
            metaLock.lock(); metaCache[id] = nil; metaLock.unlock()
            for ext in ["jpg", "json"] {
                if let url = file(id, ext) { try? FileManager.default.removeItem(at: url) }
            }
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
            }
        }
    }

    /// The picture iOS draws for a file, and its length if it plays.
    static func capture(id: UUID, fileAt url: URL, source: TransferSource? = nil) async {
        let image = await thumbnail(of: url)
        let length = await duration(of: url)
        store(image, meta: Meta(duration: length, source: source), for: id)
    }

    static func thumbnail(of url: URL) async -> UIImage? {
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: side, height: side),
                                                   scale: 2, representationTypes: .thumbnail)
        return try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage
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
        let shorter = min(pixels.width, pixels.height)
        let target = side * 2
        guard shorter > target else { return image }
        let factor = target / shorter
        let size = CGSize(width: (pixels.width * factor).rounded(), height: (pixels.height * factor).rounded())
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
