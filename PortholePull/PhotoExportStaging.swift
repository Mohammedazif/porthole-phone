import AVFoundation
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

/// Bounds a PhotoKit resource download before it reaches the transport.
final class PhotoExportStaging {
    let file: URL
    let sourceIdentifier: String
    private let lock = NSLock()
    private let handle: FileHandle
    private var bytes: Int64 = 0
    private var request: PHAssetResourceDataRequestID?
    private var active = true
    private var cancelled = false
    private var session: AVAssetExportSession?
    private var reached: Float = 0
    private var lastReport = Date()
    private var lastData = Date()

    /// Seconds since Photos last delivered data (or since the start).
    var idleSeconds: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return Date().timeIntervalSince(lastData)
    }

    init(file: URL, sourceIdentifier: String) throws {
        self.file = file
        self.sourceIdentifier = sourceIdentifier
        let manager = FileManager.default
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard manager.createFile(atPath: file.path, contents: nil, attributes: [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
        ]) else { throw CocoaError(.fileWriteUnknown) }
        do { handle = try FileHandle(forWritingTo: file) }
        catch { try? manager.removeItem(at: file); throw error }
    }

    func canReadSource(verifyExistence: Bool = false) -> Bool {
        let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard access == .authorized || access == .limited else { return false }
        if access == .authorized, !verifyExistence { return true }
        return PHAsset.fetchAssets(withLocalIdentifiers: [sourceIdentifier], options: nil).firstObject != nil
    }

    func start(resource: PHAssetResource, options: PHAssetResourceRequestOptions,
               completion: @escaping (Int64?) -> Void) {
        let manager = PHAssetResourceManager.default()
        let id = manager.requestData(for: resource, options: options, dataReceivedHandler: { [weak self] data in
            guard let self else { return }
            if self.append(data) == false {
                self.cancel()
                completion(nil)
            }
        }, completionHandler: { [weak self] error in
            guard let self, let size = self.finish(error: error) else { return }
            completion(size > 0 ? size : nil)
        })
        lock.lock()
        if active {
            request = id
            lock.unlock()
        } else {
            lock.unlock()
            manager.cancelDataRequest(id)
        }
    }

    // MARK: The item as it looks in Photos

    /// Prepares the item with its edits, as the type of file it is in Photos. Photos keeps
    /// most edits as a file of their own, which can be a JPEG for a HEIC photo. Slow motion
    /// it keeps only as a change to the video, so that is applied here.
    /// Calls back with the size, or nil, and the name of the file.
    func startShown(_ asset: PHAsset, resources: [PHAssetResource], original: PHAssetResource,
                    completion: @escaping (Int64?, String) -> Void) {
        let name = original.originalFilename
        let video = asset.mediaType == .video
        let editedType: PHAssetResourceType = video ? .fullSizeVideo : .fullSizePhoto
        let changed = resources.contains(where: { $0.type == .adjustmentData })
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        if let edited = resources.first(where: { $0.type == editedType }) {
            start(resource: edited, options: options) { size in
                guard let size else { completion(nil, name); return }
                self.settle(size, savedAs: edited.originalFilename, original: original, video: video, completion: completion)
            }
        } else if video, changed || asset.mediaSubtypes.contains(.videoHighFrameRate) {
            startChangedVideo(asset, original: original, options: options, completion: completion)
        } else if asset.mediaType == .image, changed {
            startChangedPhoto(asset, original: original, completion: completion)
        } else {
            start(resource: original, options: options) { completion($0, name) }
        }
    }

    /// Gives the edited file the item's own type. When iOS can't write that type, such as a
    /// camera's raw format, the file stays as Photos saved it, with the name to match.
    private func settle(_ size: Int64, savedAs savedName: String, original: PHAssetResource, video: Bool,
                        completion: @escaping (Int64?, String) -> Void) {
        let name = original.originalFilename
        let ext = (name as NSString).pathExtension
        let savedExt = (savedName as NSString).pathExtension
        guard !savedExt.isEmpty, UTType(filenameExtension: savedExt) != UTType(filenameExtension: ext) else {
            completion(size, name)
            return
        }
        let asSaved = TransferFileName.edited(name, savedAs: savedName)
        DispatchQueue.global(qos: .userInitiated).async {
            let folder = self.file.deletingLastPathComponent()
            let made = folder.appendingPathComponent("shown." + ext)
            let finish: (Int64?) -> Void = { converted in
                DiagnosticLog.note("drag: the edit is \(savedExt), " + (converted != nil ? "sent as \(ext)" : "sent as it is"))
                completion(converted ?? size, converted != nil ? name : asSaved)
            }
            guard video else {
                let type = UTType(original.uniformTypeIdentifier)
                finish(type.map({ Self.writePhoto(self.file, as: $0, to: made) }) == true ? self.take(made) : nil)
                return
            }
            // The same video in the other kind of file, without encoding it again.
            let source = folder.appendingPathComponent("saved." + savedExt)
            guard (try? FileManager.default.copyItem(at: self.file, to: source)) != nil,
                  let session = AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPresetPassthrough)
            else { finish(nil); return }
            self.run(session, as: AVFileType(rawValue: original.uniformTypeIdentifier), to: made, completion: finish)
        }
    }

    /// Writes a photo as another type, with its date, place and orientation, and its HDR.
    private static func writePhoto(_ source: URL, as type: UTType, to target: URL) -> Bool {
        guard let writable = CGImageDestinationCopyTypeIdentifiers() as? [String], writable.contains(type.identifier),
              let input = CGImageSourceCreateWithURL(source as CFURL, nil), CGImageSourceGetCount(input) > 0 else { return false }
        let index = CGImageSourceGetPrimaryImageIndex(input)
        let gainMap = CGImageSourceCopyAuxiliaryDataInfoAtIndex(input, index, kCGImageAuxiliaryDataTypeHDRGainMap)
        func write(keepsGainMap: Bool, adding map: CFDictionary?) -> Bool {
            guard let output = CGImageDestinationCreateWithURL(target as CFURL, type.identifier as CFString, 1, nil) else { return false }
            let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.95,
                                            kCGImageDestinationPreserveGainMap: keepsGainMap]
            CGImageDestinationAddImageFromSource(output, input, index, options as CFDictionary)
            if let map { CGImageDestinationAddAuxiliaryDataInfo(output, kCGImageAuxiliaryDataTypeHDRGainMap, map) }
            return CGImageDestinationFinalize(output)
        }
        guard write(keepsGainMap: true, adding: nil) else { return false }
        // iOS promises to carry the HDR part over only from a HEIC file: look, and add it if it's gone.
        if let gainMap, let output = CGImageSourceCreateWithURL(target as CFURL, nil),
           CGImageSourceCopyAuxiliaryDataInfoAtIndex(output, 0, kCGImageAuxiliaryDataTypeHDRGainMap) == nil {
            return write(keepsGainMap: false, adding: gainMap)
        }
        return true
    }

    /// An edit without a file of its own: Photos draws it.
    private func startChangedPhoto(_ asset: PHAsset, original: PHAssetResource, completion: @escaping (Int64?, String) -> Void) {
        let options = PHImageRequestOptions()
        options.version = .current
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        options.progressHandler = { [weak self] _, _, _, _ in self?.noteProgress() }
        PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, type, _, _ in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let data, self.append(data) == true, let size = self.finish(error: nil), size > 0 else {
                    completion(nil, original.originalFilename)
                    return
                }
                let ext = type.flatMap({ UTType($0) })?.preferredFilenameExtension ?? ""
                let same = type == original.uniformTypeIdentifier
                self.settle(size, savedAs: same ? original.originalFilename : "edited." + (ext == "jpeg" ? "jpg" : ext),
                            original: original, video: false, completion: completion)
            }
        }
    }

    /// Slow motion, and other changes Photos applies while it plays the video.
    private func startChangedVideo(_ asset: PHAsset, original: PHAssetResource, options: PHAssetResourceRequestOptions,
                                   completion: @escaping (Int64?, String) -> Void) {
        let name = original.originalFilename
        let shown = PHVideoRequestOptions()
        shown.version = .current
        shown.deliveryMode = .highQualityFormat
        shown.isNetworkAccessAllowed = true
        shown.progressHandler = { [weak self] _, _, _, _ in self?.noteProgress() }
        PHImageManager.default().requestAVAsset(forVideo: asset, options: shown) { video, _, _ in
            guard let video else { completion(nil, name); return }
            // Photos plays the file itself: nothing to apply, such as with slow motion turned off.
            if video is AVURLAsset {
                self.start(resource: original, options: options) { completion($0, name) }
                return
            }
            Task {
                let track = try? await video.loadTracks(withMediaType: .video).first
                let formats = (try? await track?.load(.formatDescriptions)) ?? []
                let hevc = formats.contains(where: { CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_HEVC })
                self.exportVideo(asset, original: original, options: shown,
                                 presets: (hevc ? [AVAssetExportPresetHEVCHighestQuality] : []) + [AVAssetExportPresetHighestQuality],
                                 completion: completion)
            }
        }
    }

    private func exportVideo(_ asset: PHAsset, original: PHAssetResource, options: PHVideoRequestOptions, presets: [String],
                             completion: @escaping (Int64?, String) -> Void) {
        let name = original.originalFilename
        guard let preset = presets.first, !isCancelled else { completion(nil, name); return }
        PHImageManager.default().requestExportSession(forVideo: asset, options: options, exportPreset: preset) { session, _ in
            let next = {
                self.exportVideo(asset, original: original, options: options, presets: Array(presets.dropFirst()), completion: completion)
            }
            guard let session else { next(); return }
            if session.metadata?.isEmpty ?? true { session.metadata = Self.dateAndPlace(of: asset) }
            let made = self.file.deletingLastPathComponent().appendingPathComponent("shown." + (name as NSString).pathExtension)
            let started = Date()
            self.run(session, as: AVFileType(rawValue: original.uniformTypeIdentifier), to: made) { size in
                guard let size else { next(); return }
                DiagnosticLog.note(String(format: "drag: video exported as Photos plays it in %.1f s", Date().timeIntervalSince(started)))
                completion(size, name)
            }
        }
    }

    /// An exported video has neither by itself.
    private static func dateAndPlace(of asset: PHAsset) -> [AVMetadataItem] {
        func item(_ identifier: AVMetadataIdentifier, _ text: String) -> AVMetadataItem {
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            item.value = text as NSString
            return item
        }
        var items: [AVMetadataItem] = []
        if let date = asset.creationDate {
            items.append(item(.quickTimeMetadataCreationDate, ISO8601DateFormatter().string(from: date)))
        }
        if let place = asset.location?.coordinate {
            items.append(item(.quickTimeMetadataLocationISO6709, String(format: "%+09.5f%+010.5f/", place.latitude, place.longitude)))
        }
        return items
    }

    /// Runs an export and puts its file in place. Calls back with the size, or nil.
    private func run(_ session: AVAssetExportSession, as type: AVFileType, to target: URL,
                     completion: @escaping (Int64?) -> Void) {
        guard session.supportedFileTypes.contains(type) else {
            DiagnosticLog.note("drag: iOS can't export this video as \(type.rawValue)")
            completion(nil)
            return
        }
        try? FileManager.default.removeItem(at: target)
        session.outputURL = target
        session.outputFileType = type
        lock.lock()
        if cancelled {
            lock.unlock()
            completion(nil)
            return
        }
        self.session = session
        reached = 0
        lastData = Date()
        lock.unlock()
        let watch = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        watch.schedule(deadline: .now() + 1, repeating: 1)
        watch.setEventHandler { [weak self, weak session] in
            guard let self, let session else { return }
            self.noteProgress(session.progress)
        }
        watch.resume()
        session.exportAsynchronously {
            watch.cancel()
            self.lock.lock()
            self.session = nil
            self.lock.unlock()
            if session.status != .completed, !self.isCancelled {
                DiagnosticLog.note("drag: the video export failed (\(session.error?.localizedDescription ?? "no reason given"))")
            }
            completion(session.status == .completed ? self.take(target) : nil)
        }
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    private func noteProgress() {
        lock.lock()
        lastData = Date()
        lock.unlock()
    }

    /// Only an export that gets further counts as going on.
    private func noteProgress(_ progress: Float) {
        lock.lock()
        if progress > reached {
            reached = progress
            lastData = Date()
        }
        lock.unlock()
    }

    /// True every five seconds while the file is getting further.
    func reportDue() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        guard now.timeIntervalSince(lastReport) >= 5, now.timeIntervalSince(lastData) < 6 else { return false }
        lastReport = now
        return true
    }

    /// Puts a file made here in the place of the one from Photos.
    private func take(_ made: URL) -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, let size = try? made.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, Int64(size) <= TransferStaging.maxFileBytes else { return nil }
        if active {
            active = false
            try? handle.close()
        }
        guard (try? FileManager.default.replaceItemAt(file, withItemAt: made)) != nil else { return nil }
        lastData = Date()
        return Int64(size)
    }

    private func append(_ data: Data) -> Bool? {
        lock.lock()
        defer { lock.unlock() }
        guard active else { return nil }
        guard Int64(data.count) <= TransferStaging.maxFileBytes - bytes else { return false }
        lastData = Date()
        do {
            try handle.write(contentsOf: data)
            bytes += Int64(data.count)
            return true
        } catch { return false }
    }

    private func finish(error: Error?) -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        guard active else { return nil }
        active = false
        let closed: Bool
        do { try handle.close(); closed = true }
        catch { closed = false }
        if error == nil, closed, bytes > 0 { return bytes }
        try? FileManager.default.removeItem(at: file)
        return 0
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let session = self.session
        self.session = nil
        let id = active ? request : nil
        if active {
            active = false
            try? handle.close()
        }
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        lock.unlock()
        if let id { PHAssetResourceManager.default().cancelDataRequest(id) }
        session?.cancelExport()
    }
}
