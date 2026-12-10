import Foundation
import Network
import Combine
import Photos
import UniformTypeIdentifiers
import CryptoKit

/// What the person picked to send: a file in Files, or a Photo Library item
/// (its identifier when Porthole can read the library, and the picker's
/// provider as the fallback).
enum SendPick {
    case file(URL)
    case photo(identifier: String?, provider: NSItemProvider?)
}

/// Uses the paired PC's pinned inbox and the per-file acknowledgements used by Share › Porthole.
/// File bodies are streamed; history is updated only after the PC returns OK.
final class OutboundFileSender: ObservableObject {
    private static var privateContainer: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PortholeTransfers", isDirectory: true)
    }

    static var storageContainers: [URL] {
        [PortholeAppGroup.containerURL, privateContainer].compactMap { $0 }
    }

    private static func pending(for peer: TrustedPeer, id: UUID? = nil) -> (OutboundTransferJournal.Batch, OutboundTransferManifest)? {
        for container in storageContainers {
            if let pending = OutboundTransferJournal(container: container).openPending(for: peer, id: id) { return pending }
        }
        return nil
    }

    enum Phase: Equatable { case idle, preparing, ready, sending, sent, failed, cancelled }
    struct Item: Identifiable {
        let id: UUID
        var url: URL
        var name: String
        var bytes: Int64
        var digest: String
        var sent = false
        var source: TransferSource = .staged
        var sourceIdentity: TransferFileIdentity? = nil
    }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var items: [Item] = []
    @Published private(set) var progress: Double = 0
    @Published private(set) var message = ""
    @Published private(set) var pendingCount = 0
    @Published private(set) var pendingBatches: [OutboundTransferManifest] = []
    @Published private(set) var unlistedSends: (count: Int, bytes: Int64) = (0, 0)
    /// The item being sent, how far into it, and the whole send in bytes.
    @Published private(set) var activeItemID: UUID?
    @Published private(set) var activeFraction: Double = 0
    @Published private(set) var sentBytes: Int64 = 0
    @Published private(set) var totalBytes: Int64 = 0
    @Published private(set) var secondsLeft: Double?
    private let queue = DispatchQueue(label: "porthole.sendFiles")
    private let preparation = TransferPreparation()
    private let preparationQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "porthole.prepareFiles"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        return queue
    }()
    private var preparationAttempt: UUID?
    private var preparationDeadline: DispatchWorkItem?
    private var generation = UUID()
    private var files: [Item] = []
    private var journalBatch: OutboundTransferJournal.Batch?
    private var manifest: OutboundTransferManifest?
    private var keepsPending = false
    private var link: NWConnection?
    private let readerLock = NSLock()
    private var currentReader: TransferBodyReader?
    /// Reading the item being sent; replacing it closes the old one.
    private var reader: TransferBodyReader? {
        get { readerLock.lock(); defer { readerLock.unlock() }; return currentReader }
        set {
            readerLock.lock()
            let old = currentReader
            currentReader = newValue
            readerLock.unlock()
            if let old, old !== newValue { old.close() }
        }
    }
    private var batchBytes: Int64 = 0
    private var doneBytes: Int64 = 0
    private var activeIndex: Int?
    private var activeDone: Int64 = 0
    private var rateBase: (at: DispatchTime, bytes: Int64)?
    private var smoothedLeft: Double?
    private var buffer = Data()
    private var timer: DispatchWorkItem?
    private var batch: [Int] = []
    private var destination: TrustedPeer?
    private var verifiedPeer: TrustedPeer?
    private var protocolVersion: Int?
    private var resumable: Bool { (protocolVersion ?? 1) >= 2 }
    private var awaitingReceipt = false
    /// Version 4: the checksum of the file being sent, taken as it goes.
    private var bodyHash: SHA256?
    private var openedFileIdentity: TransferFileIdentity?
    /// Bytes of the active file not read yet, and pieces on their way.
    private var unread: Int64 = 0
    private var inFlight = 0
    private var fileStartedAt: Date?
    private var watching = false
    private var lineWaiter: (() -> Void)?
    private var startOffset: Int64 = 0
    private var lastProgressAt = DispatchTime.now()
    private var onSaved: (() -> Void)?

    func prepare(_ urls: [URL], for peer: TrustedPeer) {
        prepare(urls.map(SendPick.file), for: peer)
    }

    /// Prepares file sizes and any checksums required by the PC. Files and
    /// accessible, unedited Photo Library items are read from their sources.
    func prepare(_ picks: [SendPick], for peer: TrustedPeer) {
        let attempt = preparation.begin()
        preparationQueue.cancelAllOperations()
        queue.async {
            guard !self.preparation.isCancelled(attempt) else { return }
            self.cleanUp()
            self.preparationAttempt = attempt
            self.publish(.preparing, message: "Preparing…")
            self.armPreparationDeadline(attempt)
            self.preparationQueue.addOperation {
                let result = Result { try self.stage(picks, for: peer, attempt: attempt) }
                self.queue.async {
                    guard self.preparationAttempt == attempt, !self.preparation.isCancelled(attempt) else {
                        if case .success(let (batch, _)) = result { try? batch.discard() }
                        return
                    }
                    self.stopPreparation()
                    switch result {
                    case .success(let (batch, reviewed)):
                        self.journalBatch = batch
                        self.destination = reviewed.destination
                        self.manifest = reviewed
                        self.protocolVersion = reviewed.version
                        self.files = reviewed.files.enumerated().map { index, file in
                            Item(id: file.id, url: batch.itemURL(named: file.name, index: index), name: file.name,
                                 bytes: file.bytes, digest: file.digest, source: file.source ?? .staged,
                                 sourceIdentity: file.sourceIdentity)
                        }
                        self.publish(.ready, message: "")
                    case .failure(let error):
                        DiagnosticLog.note("send: file preparation failed (\(error.localizedDescription))")
                        self.fail(error.localizedDescription)
                    }
                }
            }
        }
    }

    private func stage(_ picks: [SendPick], for peer: TrustedPeer, attempt: UUID) throws
        -> (OutboundTransferJournal.Batch, OutboundTransferManifest) {
        guard !preparation.isCancelled(attempt) else { throw TransferStaging.Failure.cancelled }
        guard !picks.isEmpty else { throw SendError.message("Nothing selected.") }
        guard picks.count <= TransferStaging.maxItems else { throw SendError.message("Send up to 500 items at a time.") }
        let journal = OutboundTransferJournal(container: PortholeAppGroup.containerURL ?? Self.privateContainer)
        let batch = try journal.makeBatch(for: peer)
        var complete = false
        defer { if !complete { try? batch.discard() } }
        var remaining = TransferStaging.maxBatchBytes
        var staged: [OutboundTransferManifest.File] = []
        let preparation = preparation
        let cancelled = {
            preparation.touch(attempt)
            return preparation.isCancelled(attempt) || batch.isRevoked
        }
        guard !TrustedPeerStore.isRevoked(peer, in: SavedPCStore.application.directory) else {
            throw TransferStaging.Failure.cancelled
        }
        let quick = peer.receiveVersion >= 4
        for (index, pick) in picks.enumerated() {
            if cancelled() { throw TransferStaging.Failure.cancelled }
            if picks.count > 1 {
                queue.async {
                    guard self.preparationAttempt == attempt else { return }
                    self.publish(.preparing, message: "Preparing \(index + 1) of \(picks.count)…")
                }
            }
            let item: Item
            switch pick {
            case .file(let url):
                item = try original(url, index: index, batch: batch, quick: quick, attempt: attempt, cancelled: cancelled)
            case .photo(let identifier, let provider):
                if let identifier, let photo = try libraryItem(identifier, picker: provider, index: index,
                                                               batch: batch, quick: quick, attempt: attempt, cancelled: cancelled) {
                    item = photo
                } else if let provider {
                    if cancelled() { throw TransferStaging.Failure.cancelled }
                    item = try copy(provider, index: index, batch: batch, remaining: remaining, quick: quick,
                                    attempt: attempt, cancelled: cancelled)
                    remaining -= item.bytes
                } else {
                    throw SendError.message("This item is no longer in your Photo Library.")
                }
            }
            staged.append(.init(id: item.id, name: item.name, bytes: item.bytes, digest: item.digest, sent: false,
                                source: item.source.isStaged ? nil : item.source, sourceIdentity: item.sourceIdentity))
        }
        if cancelled() || TrustedPeerStore.isRevoked(peer, in: SavedPCStore.application.directory) {
            throw TransferStaging.Failure.cancelled
        }
        let reviewed = try batch.saveSelection(.init(id: batch.id, destination: peer.remembered, files: staged),
                                               version: peer.receiveVersion)
        for (file, pick) in zip(reviewed.files, picks) {
            if file.isStaged, case .photo(let identifier?, _) = pick {
                ActivityThumbs.rememberSource(.photo(asset: identifier, resource: file.name), for: file.id)
            }
        }
        complete = true
        return (batch, reviewed)
    }

    private func armPreparationDeadline(_ attempt: UUID) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.preparationAttempt == attempt, !self.preparation.isCancelled(attempt) else { return }
            guard self.preparation.isIdle(attempt, for: .seconds(120)) else {
                self.armPreparationDeadline(attempt)
                return
            }
            self.stopPreparation()
            self.publish(.failed, message: "A selected item stopped preparing. Open it in Files or Photos and try again.")
        }
        preparationDeadline = work
        queue.asyncAfter(deadline: .now() + 15, execute: work)
    }

    private func stopPreparation() {
        preparationDeadline?.cancel()
        preparationDeadline = nil
        if let preparationAttempt { preparation.cancel(preparationAttempt) }
        preparationAttempt = nil
    }

    /// A file picked in Files: measured where it is and kept as a bookmark.
    private func original(_ url: URL, index: Int, batch: OutboundTransferJournal.Batch, quick: Bool,
                          attempt: UUID, cancelled: @escaping () -> Bool) throws -> Item {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let bookmark = try url.bookmarkData()
        let name = TransferFileName.make(url.lastPathComponent, index: index)
        if quick, let bytes = Self.localSize(of: url), bytes > 0 {
            let reader = try FileBodyReader(url: url)
            defer { reader.close() }
            let identity = try reader.identity()
            guard identity.bytes == bytes else { throw TransferStaging.Failure.changed }
            return Item(id: UUID(), url: batch.itemURL(named: name, index: index), name: name, bytes: bytes,
                        digest: "", source: .file(bookmark: bookmark), sourceIdentity: identity)
        }
        var coordinatorError: NSError?
        var measured: Result<(identity: TransferFileIdentity, digest: String), Error>?
        // Coordinated, so a file still in iCloud Drive is downloaded first.
        let coordinator = NSFileCoordinator()
        guard preparation.track(attempt, cancel: coordinator.cancel) else { throw TransferStaging.Failure.cancelled }
        defer { preparation.untrack(attempt) }
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinatorError) { coordinated in
            measured = Result {
                let reader = try FileBodyReader(url: coordinated)
                defer { reader.close() }
                let identity = try reader.identity()
                let body = try TransferMeasure.measure(reader, cancelled: cancelled)
                guard try reader.identity().matches(expectedBytes: body.bytes, reviewed: identity) else {
                    throw TransferStaging.Failure.changed
                }
                return (identity, body.digest)
            }
        }
        if let coordinatorError { throw coordinatorError }
        guard let measured else { throw SendError.message("Unable to read \(name).") }
        let result = try measured.get()
        return Item(id: UUID(), url: batch.itemURL(named: name, index: index), name: name,
                    bytes: result.identity.bytes, digest: result.digest, source: .file(bookmark: bookmark),
                    sourceIdentity: result.identity)
    }

    /// The size of a file already on this iPhone (not one still in iCloud).
    private static func localSize(of url: URL) -> Int64? {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]
        guard let values = try? url.resourceValues(forKeys: keys), let size = values.fileSize else { return nil }
        if values.isUbiquitousItem == true, values.ubiquitousItemDownloadingStatus != .current { return nil }
        return Int64(size)
    }

    /// Reads from Photos when the picked version can be identified directly.
    private func libraryItem(_ identifier: String, picker: NSItemProvider?, index: Int, batch: OutboundTransferJournal.Batch,
                             quick: Bool, attempt: UUID, cancelled: @escaping () -> Bool) throws -> Item? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject else { return nil }
        let resource: PHAssetResource?
        if let picker {
            resource = Self.pickerType(picker).flatMap { PhotoBodyReader.uneditedResource(of: asset, offeredAs: $0) }
        } else {
            resource = PhotoBodyReader.resource(of: asset, named: nil)
        }
        guard let resource else { return nil }
        let name = TransferFileName.make(resource.originalFilename, index: index)
        let source = TransferSource.photo(asset: identifier, resource: resource.originalFilename)
        if quick, let bytes = PhotoLibraryLookup.size(of: resource), bytes > 0 {
            return Item(id: UUID(), url: batch.itemURL(named: name, index: index), name: name, bytes: bytes,
                        digest: "", source: source)
        }
        do {
            let reader = try PhotoBodyReader(asset: identifier, resource: resource.originalFilename)
            defer { reader.close() }
            guard preparation.track(attempt, cancel: reader.close) else { throw TransferStaging.Failure.cancelled }
            defer { preparation.untrack(attempt) }
            let measured = try TransferMeasure.measure(reader, cancelled: cancelled)
            return Item(id: UUID(), url: batch.itemURL(named: name, index: index), name: name, bytes: measured.bytes,
                        digest: measured.digest, source: source)
        } catch {
            guard picker != nil, !cancelled() else { throw error }
            DiagnosticLog.note("send: could not read from Photos during preparation (\(error.localizedDescription))")
            return nil
        }
    }

    private static func pickerType(_ provider: NSItemProvider) -> UTType? {
        let types = provider.registeredTypeIdentifiers.compactMap(UTType.init)
        return types.first { $0.conforms(to: .movie) || $0.conforms(to: .image) } ?? types.first
    }

    /// Exports the version the picker offered, including edits.
    private func copy(_ provider: NSItemProvider, index: Int, batch: OutboundTransferJournal.Batch,
                      remaining: Int64, quick: Bool, attempt: UUID, cancelled: @escaping () -> Bool) throws -> Item {
        guard let type = Self.pickerType(provider) else {
            throw SendError.message("This item can't be sent.")
        }
        let done = DispatchSemaphore(value: 0)
        let outcome = ProviderOutcome()
        let directory = batch.folder.appendingPathComponent(String(index), isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let progress = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
            defer { done.signal() }
            guard !cancelled() else { return }
            guard let url else {
                outcome.set(.failure(error ?? SendError.message("Unable to prepare this item.")))
                return
            }
            outcome.set(Result {
                var wanted = provider.suggestedName ?? url.deletingPathExtension().lastPathComponent
                if (wanted as NSString).pathExtension.isEmpty, !url.pathExtension.isEmpty {
                    wanted += ".\(url.pathExtension)"
                }
                let name = TransferFileName.make(wanted, index: index)
                let target = directory.appendingPathComponent(name)
                if quick, let moved = try? TransferMeasure.takeOver(url, to: target) {
                    // Counted as Porthole's own copy, as a copy made here would be.
                    do { try batch.reserve(moved) }
                    catch {
                        try? FileManager.default.removeItem(at: target)
                        throw error
                    }
                    if cancelled() { throw TransferStaging.Failure.cancelled }
                    return Item(id: UUID(), url: target, name: name, bytes: moved, digest: "")
                }
                let snapshot = try TransferStaging.snapshot(url, to: target, remaining: remaining,
                                                            reserve: batch.reserve, cancelled: cancelled)
                return Item(id: UUID(), url: target, name: name, bytes: snapshot.bytes, digest: snapshot.digest)
            })
        }
        guard preparation.track(attempt, cancel: progress.cancel) else { throw TransferStaging.Failure.cancelled }
        defer { preparation.untrack(attempt) }
        var seenProgress = progress.completedUnitCount
        while done.wait(timeout: .now() + .milliseconds(250)) == .timedOut {
            if preparation.isCancelled(attempt) || batch.isRevoked {
                progress.cancel()
                throw TransferStaging.Failure.cancelled
            }
            let currentProgress = progress.completedUnitCount
            if seenProgress != currentProgress {
                seenProgress = currentProgress
                preparation.touch(attempt)
            }
        }
        guard !cancelled(), let result = outcome.get() else { throw TransferStaging.Failure.cancelled }
        return try result.get()
    }

    func refreshPending(for peer: TrustedPeer?) {
        queue.async {
            if self.link != nil, !self.checkRevocation() {
                self.publishPending()
                return
            }
            // The file transfer has its own connection: a moment without
            // Porthole's link to the PC doesn't stop it. Only another PC does.
            if peer != nil || self.link == nil { self.verifiedPeer = peer }
            if self.link != nil, let peer, let destination = self.destination, !destination.samePairing(as: peer) {
                self.fail("The PC changed. Choose the files again to send them to this PC.")
            }
            self.publishPending()
        }
    }

    private func publishPending() {
        let journals = Self.storageContainers.map(OutboundTransferJournal.init(container:))
        for journal in journals { journal.reclaimExpired() }
        let pending = journals.flatMap { $0.pendingBatches() }
        let unlisted = journals.compactMap { try? $0.unlistedSends() }.reduce((count: 0, bytes: Int64(0))) {
            (count: $0.count + $1.count, bytes: $0.bytes + $1.bytes)
        }
        let count = verifiedPeer.map { peer in
            pending.filter { $0.destination.samePairing(as: peer) }.reduce(0) { $0 + $1.pendingCount }
        } ?? 0
        DispatchQueue.main.async {
            self.pendingBatches = pending
            self.pendingCount = count
            self.unlistedSends = unlisted
        }
    }

    func discardUnlistedSends(completion: @escaping (String) -> Void) {
        queue.async {
            var removed = 0
            var failed = false
            for container in Self.storageContainers {
                do { removed += try OutboundTransferJournal(container: container).unlistedSends(discard: true).count }
                catch { failed = true }
            }
            let message: String
            if failed { message = "Some send storage couldn’t be cleared. Close Share and try again." }
            else if removed > 0 { message = "Unlisted sends cleared." }
            else { message = "No unlisted sends to clear." }
            self.publishPending()
            DispatchQueue.main.async { completion(message) }
        }
    }

    func restorePending(for peer: TrustedPeer, id: UUID? = nil, reference: OutboundTransferReference? = nil,
                        requireAuthorization: Bool = false, completion: ((Bool) -> Void)? = nil) {
        queue.async {
            guard self.link == nil else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            let requestedID = reference?.batchID ?? id
            if let manifest = self.manifest, manifest.id == requestedID, manifest.destination.samePairing(as: peer),
               (reference?.matches(manifest, requireAuthorization: requireAuthorization) ?? !requireAuthorization),
               self.journalBatch?.isRevoked == false,
               !TrustedPeerStore.isRevoked(peer, in: SavedPCStore.application.directory) {
                DispatchQueue.main.async { completion?(true) }
                return
            }
            guard !TrustedPeerStore.isRevoked(peer, in: SavedPCStore.application.directory),
                  let (batch, manifest) = Self.pending(for: peer, id: requestedID),
                  (reference?.matches(manifest, requireAuthorization: requireAuthorization) ?? !requireAuthorization) else {
                if completion == nil {
                    self.cleanUp()
                    self.publish(.failed, message: "This transfer is unavailable or open in another Porthole window.")
                }
                DispatchQueue.main.async { completion?(false) }
                return
            }
            self.cleanUp()
            self.journalBatch = batch
            self.manifest = manifest
            self.keepsPending = true
            self.destination = manifest.destination
            self.protocolVersion = manifest.version
            self.files = manifest.files.enumerated().map { index, file in
                Item(id: file.id, url: batch.itemURL(named: file.name, index: index), name: file.name,
                     bytes: file.bytes, digest: file.digest, sent: file.sent, source: file.source ?? .staged,
                     sourceIdentity: file.sourceIdentity)
            }
            self.publish(manifest.authorizedAt == nil ? .ready : .failed, message: "")
            DispatchQueue.main.async { completion?(true) }
        }
    }

    func discardPendingBatch(_ selected: OutboundTransferManifest, completion: @escaping (Bool) -> Void) {
        queue.async {
            let removed: Bool
            if let (batch, current) = Self.pending(for: selected.destination, id: selected.id),
               (try? batch.discard()) != nil {
                if let peer = self.verifiedPeer, peer.samePairing(as: current.destination),
                   peer.receiveVersion >= 4, peer.channelTicket != nil {
                    TransferDrop.send(current.files.filter { !$0.sent }.map(\.id), to: peer)
                }
                removed = true
            } else {
                removed = false
            }
            self.publishPending()
            DispatchQueue.main.async { completion(removed) }
        }
    }

    func send(to peer: TrustedPeer, onSaved: @escaping () -> Void) {
        queue.async {
            guard self.link == nil, !self.files.isEmpty else { return }
            guard !self.files.contains(where: { !$0.sent && $0.bytes > TransferStaging.desktopFileBytes }) else {
                self.fail(TransferStaging.Failure.desktopFileLimit.localizedDescription)
                return
            }
            guard let current = self.verifiedPeer, current.samePairing(as: peer),
                  current.channelTicket != nil else {
                self.fail("Reconnect to the reviewed PC and retry. Choose the files again to send them to another PC.")
                return
            }
            guard self.checkRevocation() else { return }
            if let destination = self.destination, !destination.samePairing(as: current) {
                self.fail("This transfer belongs to \(destination.name). Start a new transfer to use another PC.")
                return
            }
            let version = self.protocolVersion ?? current.receiveVersion
            guard version >= 2, current.receiveVersion >= version,
                  let batch = self.journalBatch, var manifest = self.manifest else {
                self.fail("Waiting for file transfer support from the paired PC. Retry after reconnecting.")
                return
            }
            manifest.version = version
            if manifest.authorizedAt == nil { manifest.authorizedAt = Date() }
            do { try batch.save(manifest) }
            catch { self.fail("Unable to save the transfer state on this iPhone."); return }
            self.manifest = manifest
            self.keepsPending = true
            self.destination = current
            self.protocolVersion = version
            self.batch = self.files.indices.filter { !self.files[$0].sent }
            guard !self.batch.isEmpty else { return }
            self.batchBytes = self.batch.reduce(0) { $0 + self.files[$1].bytes }
            self.doneBytes = 0
            self.activeIndex = nil
            self.activeDone = 0
            self.rateBase = nil
            self.smoothedLeft = nil
            let token = self.generation
            BackgroundSend.shared.begin(transferID: token.uuidString) { [weak self] byPerson in
                // The stop button cancels; iOS giving up only pauses.
                if byPerson { self?.cancel(expected: token) } else { self?.pauseForBackground(expected: token) }
            }
            SendNotice.clear()
            self.onSaved = onSaved
            self.buffer = Data()
            let connection = TrustedPeerTransport.connection(to: current, port: 47733)
            self.link = connection
            self.publish(.sending, progress: 0, message: "Connecting to \(peer.name)…")
            self.armTimeout(token)
            connection.stateUpdateHandler = { [weak self, weak connection] state in
                guard let self, self.generation == token, self.link === connection else { return }
                if case .ready = state {
                    guard let connection else { return }
                    self.armTimeout(token)
                    TrustedPeerTransport.authenticate(connection: connection, peer: current) { authorized in
                        self.queue.async {
                            guard self.generation == token, self.link === connection else { return }
                            guard authorized else { self.fail("The PC did not authorize this transfer. Reconnect to the PC and retry."); return }
                            guard let verified = self.verifiedPeer, verified.samePairing(as: current) else {
                                self.fail("The paired PC changed before the transfer started."); return
                            }
                            self.write(Data("PSHR \(version) \(self.batch.count)\n".utf8), token: token) {
                                self.sendFile(0, token: token)
                            }
                        }
                    }
                } else if case .failed = state { self.fail("Connection lost. Open Porthole on the PC, then reconnect.") }
            }
            connection.start(queue: self.queue)
        }
    }

    func cancel(expected: UUID? = nil) {
        if expected == nil {
            preparation.cancel()
            // A Photo Library read may be waiting on Photos: let it go at once.
            (reader as? PhotoBodyReader)?.close()
        }
        queue.async {
            if let expected {
                guard self.link != nil, self.generation == expected else { return }
            }
            let wasPreparing = self.preparationAttempt != nil
            self.stopPreparation()
            guard self.link != nil || !self.files.isEmpty else {
                if wasPreparing { self.publish(.cancelled, message: "") }
                return
            }
            let uncertain = self.awaitingReceipt && !self.resumable
            self.stopConnection()
            self.dropUnsentOnPC()
            try? self.journalBatch?.discard()
            self.journalBatch = nil
            DispatchQueue.main.async { self.pendingCount = 0 }
            if !self.files.isEmpty, self.files.allSatisfy(\.sent) {
                self.publish(.sent, progress: 1, message: "All files have already been saved on your PC.")
            } else if uncertain {
                self.publish(.cancelled, message: "Transfer canceled while confirming a file. Check the PC before retrying that file.")
            } else {
                self.publish(.cancelled, message: "Sending canceled. Items already sent stay on the PC.")
            }
        }
    }

    /// Stops sending for now, ready to continue where it stopped.
    func pause() {
        (reader as? PhotoBodyReader)?.close()
        queue.async {
            guard self.link != nil else { return }
            self.stopConnection()
            self.publish(.failed, message: "")
            self.announcePaused()
        }
    }

    func reset() {
        preparation.cancel()
        queue.async { self.cleanUp(); self.publish(.idle, message: "") }
    }

    /// Cancel Sending: cancelled means gone, on this iPhone and the PC.
    func discardPending() {
        preparation.cancel()
        (reader as? PhotoBodyReader)?.close()
        queue.async {
            self.stopConnection()
            self.dropUnsentOnPC()
            self.cleanUp(discard: true)
            self.publish(.idle, message: "")
            DispatchQueue.main.async { self.pendingCount = 0 }
        }
    }

    /// What reached the PC of the unsent files is deleted there, so nothing
    /// continues them later. Needs a PC that knows DROP (inbox 4).
    private func dropUnsentOnPC() {
        guard let destination else { return }
        let current = verifiedPeer.flatMap { $0.samePairing(as: destination) ? $0 : nil }
        let target = current ?? destination
        guard target.receiveVersion >= 4, target.channelTicket != nil else { return }
        TransferDrop.send(files.filter { !$0.sent }.map(\.id), to: target)
    }

    private func sendFile(_ cursor: Int, token: UUID) {
        guard generation == token, link != nil else { return }
        if cursor == batch.count {
            write(Data("DONE\n".utf8), token: token) {
                self.readLine(token: token) { line in
                    guard line == "BYE" else { self.fail("The PC did not confirm the transfer session."); return }
                    self.stopConnection(success: true)
                    self.publish(.sent, progress: 1, message: "")
                    self.announceSent()
                }
            }
            return
        }
        var file = files[batch[cursor]]
        activeIndex = batch[cursor]
        activeDone = 0
        bodyHash = protocolVersion == 4 ? SHA256() : nil
        openedFileIdentity = nil
        do {
            // Picked for a newer PC and sent to an older one: it needs the
            // checksum first after all.
            if protocolVersion == 3, file.digest.isEmpty {
                let measuring = try Self.reader(for: file)
                defer { measuring.close() }
                file.digest = try TransferMeasure.measure(measuring, cancelled: { self.generation != token }).digest
                files[batch[cursor]].digest = file.digest
            }
            let opened = try Self.reader(for: file)
            if let opened = opened as? FileBodyReader {
                let identity = try opened.identity()
                guard identity.matches(expectedBytes: file.bytes, reviewed: file.sourceIdentity) else {
                    throw TransferStaging.Failure.changed
                }
                openedFileIdentity = identity
            }
            reader = opened
        }
        catch { fail("\(file.name): \(error.localizedDescription)"); return }
        let ticket = file.id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let header: String
        switch protocolVersion {
        case 4: header = "ITEM \(ticket) FILE \(file.bytes) \(file.name)\n"
        case 3: header = "ITEM \(ticket) \(file.digest) \(file.bytes) \(file.name)\n"
        case 2: header = "ITEM \(ticket) FILE \(file.bytes) \(file.name)\n"
        default: header = "FILE \(file.bytes) \(file.name)\n"
        }
        write(Data(header.utf8), token: token) {
            if !self.resumable { self.pump(cursor, remaining: file.bytes, token: token); return }
            // Continuing a large file, the PC first checks what it kept.
            self.readLine(token: token, wait: TransferStaging.receiptWait(file.bytes)) { response in
                if response == "SAVED" { self.accept(cursor, token: token); return }
                guard response.hasPrefix("OFFSET "), let offset = Int64(response.dropFirst(7)), (0...file.bytes).contains(offset) else {
                    self.fail("The PC could not resume this transfer."); return
                }
                // What the PC already has counts as sent, not toward the speed.
                self.activeDone = offset
                self.rateBase = nil
                if self.bodyHash != nil {
                    // The checksum covers the whole file: read again what the
                    // PC kept, without sending it.
                    self.hashKept(cursor, left: offset, token: token)
                    return
                }
                do { try self.reader?.seek(to: offset) }
                catch { self.fail("Unable to read \(file.name)."); return }
                self.pump(cursor, remaining: file.bytes - offset, token: token)
            }
        }
    }

    private func accept(_ cursor: Int, token: UUID) {
        awaitingReceipt = false
        reader = nil
        let index = batch[cursor], file = files[index]
        doneBytes += file.bytes
        activeIndex = nil
        activeDone = 0
        guard let journalBatch, var manifest else {
            fail("The PC saved this file. The receipt couldn’t be recorded on this iPhone. Retry to confirm the transfer.")
            return
        }
        do {
            try journalBatch.record(ShareReceipt(id: file.id, date: Date(), peerName: manifest.destination.name,
                                            name: file.name, bytes: file.bytes,
                                            pairingID: manifest.destination.stableID,
                                            pc: manifest.destination.fingerprint))
            let source = file.source.isStaged ? ActivityThumbs.meta(for: file.id)?.source ?? .staged : file.source
            ActivityThumbs.rememberSource(source, for: file.id)
            manifest.files[index].sent = true
            try journalBatch.save(manifest)
        } catch {
            fail("The PC saved this file. The receipt couldn’t be recorded on this iPhone. Retry to confirm the transfer.")
            return
        }
        self.manifest = manifest
        files[index].sent = true
        let callback = onSaved
        DispatchQueue.main.async { callback?() }
        publish(.sending, progress: batchBytes > 0 ? Double(doneBytes) / Double(batchBytes) : 1, message: "")
        let sent = manifest.files[index]
        if sent.isStaged {
            ActivityThumbs.captureStaged(id: file.id, at: file.url) { [weak self] in
                guard let self else { return }
                self.queue.async {
                    guard self.generation == token else { return }
                    journalBatch.discardSentCopy(sent, index: index)
                    self.sendFile(cursor + 1, token: token)
                }
            }
        } else {
            Task.detached(priority: .utility) { await ActivityThumbs.captureSent(id: file.id, source: file.source, url: file.url) }
            sendFile(cursor + 1, token: token)
        }
    }

    /// Reads what the PC already has into the checksum, a piece per turn
    /// so the connection's own work goes on in between.
    private func hashKept(_ cursor: Int, left: Int64, token: UUID) {
        guard generation == token, link != nil else { return }
        let file = files[batch[cursor]]
        if left == 0 {
            pump(cursor, remaining: file.bytes - activeDone, token: token)
            return
        }
        armTimeout(token, seconds: 120)
        do {
            guard let data = try reader?.read(upTo: Int(min(left, 8 << 20))), !data.isEmpty else {
                fail("Unable to finish reading \(file.name)."); return
            }
            bodyHash?.update(data: data)
            queue.async { self.hashKept(cursor, left: left - Int64(data.count), token: token) }
        } catch { fail("\(file.name): \(error.localizedDescription)") }
    }

    /// Sends the rest of the file: `remaining` bytes from where the reader
    /// is. Up to three pieces are on their way at once, so reading the next
    /// overlaps sending this one; small pieces from Photos are joined first.
    private func pump(_ cursor: Int, remaining: Int64, token: UUID) {
        guard generation == token, link != nil else { return }
        unread = remaining
        watchForCancel(token)
        if fileStartedAt == nil {
            fileStartedAt = Date()
            startOffset = files[batch[cursor]].bytes - remaining
        }
        fill(cursor, token: token)
    }

    private func fill(_ cursor: Int, token: UUID) {
        guard generation == token, link != nil else { return }
        let file = files[batch[cursor]]
        while inFlight < 3, unread > 0 {
            let data: Data
            do { data = try readPiece(Int(min(unread, 1 << 20))) }
            catch { fail("\(file.name): \(error.localizedDescription)"); return }
            guard !data.isEmpty else { fail("Unable to finish reading \(file.name)."); return }
            unread -= Int64(data.count)
            bodyHash?.update(data: data)
            if unread == 0, bodyHash == nil { awaitingReceipt = true }
            inFlight += 1
            write(data, token: token) {
                self.inFlight -= 1
                self.activeDone += Int64(data.count)
                let now = DispatchTime.now()
                if now.uptimeNanoseconds - self.lastProgressAt.uptimeNanoseconds >= 150_000_000 {
                    self.lastProgressAt = now
                    self.measureRate(now)
                    let fraction = self.batchBytes > 0 ? Double(self.doneBytes + self.activeDone) / Double(self.batchBytes) : 0
                    self.publish(.sending, progress: fraction, message: "")
                    let sent = ByteCountFormatter.string(fromByteCount: self.doneBytes + self.activeDone, countStyle: .file)
                    let total = ByteCountFormatter.string(fromByteCount: self.batchBytes, countStyle: .file)
                    BackgroundSend.shared.update(transferID: token.uuidString, fraction: fraction, amount: "\(sent) of \(total)")
                }
                self.fill(cursor, token: token)
            }
            guard generation == token, link != nil else { return }
        }
        if unread == 0, inFlight == 0 { finishBody(cursor, token: token) }
    }

    /// Up to `count` bytes, joining the reader's smaller pieces.
    private func readPiece(_ count: Int) throws -> Data {
        guard let reader else { return Data() }
        var data = Data()
        while data.count < count {
            let part = try reader.read(upTo: count - data.count)
            if part.isEmpty { break }
            data.append(part)
        }
        return data
    }

    /// Every byte is out: the checksum (version 4), then the PC's answer.
    private func finishBody(_ cursor: Int, token: UUID) {
        guard generation == token, link != nil else { return }
        let file = files[batch[cursor]]
        awaitingReceipt = true
        if let hash = bodyHash {
            do {
                guard let reader, try reader.read(upTo: 1).isEmpty else { throw TransferStaging.Failure.changed }
                if let reader = reader as? FileBodyReader {
                    guard try reader.identity().matches(expectedBytes: file.bytes, reviewed: openedFileIdentity) else {
                        throw TransferStaging.Failure.changed
                    }
                }
            } catch {
                fail("\(file.name): \(error.localizedDescription)")
                return
            }
            reader = nil
            bodyHash = nil
            let hex = hash.finalize().map { String(format: "%02x", $0) }.joined()
            write(Data("SUM \(hex)\n".utf8), token: token) { self.finishBody(cursor, token: token) }
            return
        }
        reader = nil
        if let started = fileStartedAt {
            let seconds = max(0.001, Date().timeIntervalSince(started))
            let where_ = BackgroundSend.appInForeground ? "Porthole open" : "in the background"
            DiagnosticLog.note(String(format: "send: %@ sent in %.1f s (%.1f MB/s, %@); waiting for the PC to save it",
                                      file.name, seconds, Double(file.bytes - startOffset) / seconds / 1_000_000, where_))
            fileStartedAt = nil
        }
        // The PC checks and saves the whole file before it answers.
        readLine(token: token, wait: TransferStaging.receiptWait(file.bytes)) { line in
            guard line == "OK" else { self.fail("The PC did not save \(file.name). Reconnect and retry unsent files."); return }
            self.accept(cursor, token: token)
        }
    }

    private func write(_ data: Data, token: UUID, then completion: @escaping () -> Void) {
        guard generation == token, let connection = link else { return }
        guard checkRevocation() else { return }
        if let verifiedPeer, let destination, !verifiedPeer.samePairing(as: destination) {
            fail("The PC changed. Choose the files again to send them to this PC.")
            return
        }
        armTimeout(token)
        connection.send(content: data, completion: .contentProcessed { [weak self, weak connection] error in
            guard let self, self.generation == token, self.link === connection else { return }
            if error != nil { self.fail("Connection lost during transfer. Retry unsent files.") }
            else { completion() }
        })
    }

    private func readLine(token: UUID, wait seconds: Double = 30, completion: @escaping (String) -> Void) {
        armTimeout(token, seconds: seconds)
        readLineFragment(token: token, completion: completion)
    }

    private func readLineFragment(token: UUID, completion: @escaping (String) -> Void) {
        guard generation == token, let connection = link else { return }
        if let end = buffer.firstIndex(of: 10) {
            guard buffer.distance(from: buffer.startIndex, to: end) <= 128,
                  let text = String(data: buffer.prefix(upTo: end), encoding: .ascii) else { fail("Invalid PC response."); return }
            buffer.removeSubrange(buffer.startIndex...end)
            completion(text)
            return
        }
        guard buffer.count <= 128 else { fail("Invalid PC response."); return }
        if buffer.starts(with: Data("CANCELLED".utf8)) { cancelledOnPC(); return }
        // The listener started with the file gets the PC's next words.
        if watching {
            lineWaiter = { [weak self] in self?.readLineFragment(token: token, completion: completion) }
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256) { [weak self, weak connection] data, _, complete, error in
            guard let self, self.generation == token, self.link === connection else { return }
            if let data, !data.isEmpty { self.buffer.append(data) }
            if (complete || error != nil) && !self.buffer.contains(10) { self.fail("PC connection closed before confirmation.") }
            else { self.readLineFragment(token: token, completion: completion) }
        }
    }

    /// Listens while the file goes: the PC may say CANCELLED (the person
    /// cancelled it there). Anything else waits for the line reader.
    private func watchForCancel(_ token: UUID) {
        guard generation == token, let connection = link, !watching else { return }
        watching = true
        connection.receive(minimumIncompleteLength: 1, maximumLength: 512) { [weak self, weak connection] data, _, complete, error in
            guard let self else { return }
            self.watching = false
            guard self.generation == token, self.link === connection else { return }
            if let data, !data.isEmpty { self.buffer.append(data) }
            if self.buffer.starts(with: Data("CANCELLED".utf8)) { self.cancelledOnPC(); return }
            if let waiter = self.lineWaiter {
                self.lineWaiter = nil
                waiter()
            } else if !complete, error == nil {
                self.watchForCancel(token)
            }
        }
    }

    /// Cancelled on the PC: it deleted what arrived, so nothing continues.
    private func cancelledOnPC() {
        let name = activeIndex.map { files[$0].name } ?? ""
        DiagnosticLog.note("send: \(name) cancelled on the PC")
        stopConnection()
        try? journalBatch?.discard()
        journalBatch = nil
        DispatchQueue.main.async { self.pendingCount = 0 }
        publish(.cancelled, message: "Canceled on \(destination?.name ?? "the PC"). Items already sent stay there.")
    }

    private func armTimeout(_ token: UUID, seconds: Double = 30) {
        timer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token, self.link != nil else { return }
            self.fail("The PC stopped responding. Retry unsent files.")
        }
        timer = work
        queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func stopConnection(success: Bool = false) {
        if link != nil {
            if (manifest?.pendingCount ?? 0) > 0 { journalBatch?.markInterrupted() }
            BackgroundSend.shared.finish(transferID: generation.uuidString, success: success)
        }
        generation = UUID()
        timer?.cancel(); timer = nil
        link?.cancel(); link = nil
        reader = nil
        activeIndex = nil
        buffer = Data()
        awaitingReceipt = false
        bodyHash = nil
        openedFileIdentity = nil
        unread = 0
        inFlight = 0
        fileStartedAt = nil
        watching = false
        lineWaiter = nil
    }

    private func checkRevocation() -> Bool {
        let pairingRevoked = destination.map {
            TrustedPeerStore.isRevoked($0, in: SavedPCStore.application.directory)
        } ?? false
        guard pairingRevoked || journalBatch?.isRevoked == true else { return true }
        cleanUp(discard: true)
        publish(.failed, message: "This transfer was removed when its PC was forgotten.")
        return false
    }

    private func cleanUp(discard: Bool = false) {
        stopPreparation()
        stopConnection()
        if discard || !keepsPending || (manifest?.pendingCount ?? 0) == 0 { try? journalBatch?.discard() }
        journalBatch = nil
        manifest = nil
        keepsPending = false
        files = []
        batch = []
        onSaved = nil
        destination = nil
        protocolVersion = nil
    }

    private func fail(_ text: String) {
        let uncertain = awaitingReceipt && !resumable
        let wasSending = link != nil
        stopConnection(success: !files.isEmpty && files.allSatisfy(\.sent))
        if wasSending, !files.allSatisfy(\.sent) { announcePaused() }
        if !files.isEmpty, files.allSatisfy(\.sent) {
            publish(.sent, progress: 1, message: "All files were saved on your PC. The transfer connection closed.")
        } else {
            publish(.failed, message: uncertain ? "\(text) The last file may have been saved. Check the PC before retrying." : text)
        }
    }

    private func publish(_ phase: Phase, progress: Double? = nil, message: String) {
        let files = files
        let activeID = activeIndex.flatMap { files.indices.contains($0) ? files[$0].id : nil }
        let activeFraction = activeIndex.flatMap { files.indices.contains($0) && files[$0].bytes > 0
            ? Double(activeDone) / Double(files[$0].bytes) : nil } ?? 0
        let sent = doneBytes + activeDone
        let total = batchBytes > 0 ? batchBytes : files.filter { !$0.sent }.reduce(0) { $0 + $1.bytes }
        let left = phase == .sending ? smoothedLeft : nil
        DispatchQueue.main.async {
            self.items = files; self.phase = phase; self.message = message
            if let progress { self.progress = progress }
            else if phase == .preparing || phase == .ready || phase == .idle { self.progress = 0 }
            self.activeItemID = phase == .sending ? activeID : nil
            self.activeFraction = activeFraction
            self.sentBytes = phase == .sending || phase == .sent ? sent : 0
            self.totalBytes = total
            self.secondsLeft = left
        }
    }

    /// Time left from the speed since sending (or resuming) began, smoothed
    /// so the estimate doesn't jump about.
    private func measureRate(_ now: DispatchTime) {
        let sent = doneBytes + activeDone
        guard let base = rateBase else { rateBase = (now, sent); return }
        let seconds = Double(now.uptimeNanoseconds - base.at.uptimeNanoseconds) / 1e9
        guard seconds >= 2, sent > base.bytes else { return }
        let speed = Double(sent - base.bytes) / seconds
        let left = Double(batchBytes - sent) / speed
        smoothedLeft = smoothedLeft.map { $0 * 0.8 + left * 0.2 } ?? left
    }

    private static func reader(for file: Item) throws -> TransferBodyReader {
        switch file.source {
        case .staged: return try FileBodyReader(url: file.url)
        case .file(let bookmark): return try FileBodyReader(bookmark: bookmark)
        case .photo(let asset, let resource): return try PhotoBodyReader(asset: asset, resource: resource)
        }
    }

    /// iOS stopped the background work: pause, ready to continue.
    private func pauseForBackground(expected token: UUID) {
        queue.async {
            guard self.link != nil, self.generation == token else { return }
            self.stopConnection()
            self.publish(.failed, message: "")
            self.announcePaused()
        }
    }

    private func announceSent() {
        if let destination { ShareRecipientSuggestions.donate(to: destination) }
        guard !BackgroundSend.appInForeground,
              let first = batch.first.flatMap({ files.indices.contains($0) ? files[$0] : nil }) ?? files.first else { return }
        let pc = destination?.name ?? "your PC"
        let more = max(0, batch.count - 1)
        Self.notify(about: first) { SendNotice.sent(to: pc, first: first.name, more: more, thumbnail: $0) }
    }

    private func announcePaused() {
        guard !BackgroundSend.appInForeground, let manifest, manifest.authorizedAt != nil,
              manifest.pendingCount > 0 else { return }
        SendNotice.paused(OutboundTransferReference(batchID: manifest.id, destination: manifest.destination))
    }

    /// Posts with the item's thumbnail, made off the sending queue. Nothing,
    /// not even the thumbnail, while File notifications are off.
    private static func notify(about item: Item?, _ post: @escaping (URL?) -> Void) {
        guard PhoneNotice.enabled else { return }
        Task {
            var thumbnail: URL?
            if let item { thumbnail = await TransferThumbnail.attachmentFile(for: item.source, url: item.url, id: item.id) }
            post(thumbnail)
        }
    }

    private enum SendError: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
    }

    private final class ProviderOutcome {
        private let lock = NSLock()
        private var result: Result<Item, Error>?

        func set(_ result: Result<Item, Error>) {
            lock.lock(); defer { lock.unlock() }
            self.result = result
        }

        func get() -> Result<Item, Error>? {
            lock.lock(); defer { lock.unlock() }
            return result
        }
    }
}
