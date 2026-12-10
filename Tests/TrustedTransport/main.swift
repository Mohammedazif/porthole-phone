import Foundation

func require(_ condition: Bool, _ message: String) {
    guard condition else {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }
}

let pin = String(repeating: "a1", count: 32)
require(TrustedPeer.computerName("  Studio-PC ") == "Studio-PC", "Use the computer name")
require(TrustedPeer.computerName("Porthole") == "Porthole", "Accept Porthole as a computer name")
require(TrustedPeer.computerName("Porthole PC") == "Porthole PC", "Show the name the PC gives")
require(TrustedPeer.computerName("192.0.2.42") == nil && TrustedPeer.computerName("2001:db8::42") == nil,
        "IP addresses are endpoints, not computer names")
require(TrustedPeer.computerName("UNKNOWN") == "UNKNOWN" && TrustedPeer.computerName("-") == "-",
        "Show any computer name as it is")
require(TrustedPeer.computerName("\u{3164}") == "\u{3164}" && TrustedPeer.computerName("  ") == "  ",
        "Keep names made of blank-looking characters")
require(TrustedPeer.computerName("") == nil && TrustedPeer.computerName(nil) == nil, "No name is not a name")
let standardGroup = "group.local.porthole.pull"
require(!PortholeAppGroup.isInstallerConfiguration(explicit: false, installerGroups: [],
                                                 signedGroups: [standardGroup, standardGroup + ".widgets"],
                                                 inferredGroup: nil),
        "A native companion and Widget group must remain separate")
let profileGroup = standardGroup + ".A1B2C3D4E5"
require(PortholeAppGroup.isInstallerConfiguration(explicit: false, installerGroups: [],
                                                signedGroups: [profileGroup], inferredGroup: profileGroup),
        "An inferred installer group must be the exact group for the signed app")
let xml = try PropertyListSerialization.data(
    fromPropertyList: ["Entitlements": ["com.apple.security.application-groups": [profileGroup]]],
    format: .xml, options: 0)
require(PortholeAppGroup.appGroups(inProvisioningProfile: Data([0x30, 0x80]) + xml + Data([0, 0])) == [profileGroup],
        "Read the provisioned app group from an embedded signing profile")
require(PortholeAppGroup.appGroups(inProvisioningProfile: Data([0, 1, 2])).isEmpty,
        "Ignore a missing or unsupported signing profile")
let alternatives = SavedPCLAN.alternateAddresses(for: "192.168.0.50", localAddresses: ["192.168.0.49"])
require(Array(alternatives.prefix(3)) == ["192.168.0.51", "192.168.0.48", "192.168.0.52"],
        "Try the saved PC's closest alternate addresses, excluding the phone")
require(SavedPCLAN.alternateAddresses(for: "192.168.0.50", localAddresses: ["192.168.1.49"]).isEmpty,
        "Only recover an address in the saved network range")
require(SavedPCLAN.alternateAddresses(for: "desk.local", localAddresses: ["192.168.0.51"]).isEmpty,
        "Do not scan a subnet when the saved hostname uses DNS")
let installerApp = "local.porthole.pull.A1B2C3D4E5"
for bundleID in [installerApp, installerApp + ".broadcast", installerApp + ".share", installerApp + ".widgets"] {
    require(PortholeAppGroup.installerGroup(for: bundleID, configuredGroup: standardGroup) == "group." + installerApp,
            "iLoader's app and companion extensions use the same provisioned group")
}
for bundleID in ["local.porthole.pull", installerApp + ".unrelated", "local.porthole.pull.custom",
                 "local.other.app.A1B2C3D4E5"] {
    require(PortholeAppGroup.installerGroup(for: bundleID, configuredGroup: standardGroup) == nil,
            "Only the expected team-suffixed companion bundles use the installer group")
}
let spaced = Array(repeating: "A1", count: 32).joined(separator: ":")
require(TrustedPeer.normalizeFingerprint(spaced) == pin, "Normalize an explicitly displayed certificate fingerprint")
require(TrustedPeer.normalizeFingerprint(String(pin.dropLast())) == nil, "Reject an incomplete fingerprint")
require(TrustedPeer.normalizeFingerprint(String(repeating: "j", count: 64)) == nil, "Reject a non-hex fingerprint")
require(TrustedPeer.isChannelTicket(pin), "Accept only the canonical channel ticket shape")
require(!TrustedPeer.isChannelTicket(spaced), "Reject display-formatted tickets")

require(TrustedPeer.pairingHost("192.168.0.50:47731") == "192.168.0.50", "Accept the address copied on the PC")
require(TrustedPeer.pairingHost("host.local:47732") == nil, "Reject the wrong companion port")
require(TrustedPeer.pairingHost("[::1]:47731") == "::1", "Accept bracketed IPv6 endpoints")
require(TrustedPeer.pairingHost("192.168.0.50:") == nil, "Rejected malformed endpoint")
let firstPeer = TrustedPeer(host: "192.168.0.50", name: "PC", fingerprint: pin, id: UUID())
let newSession = firstPeer.newSession(host: "192.168.0.51")
require(newSession.id != firstPeer.id && newSession.samePairing(as: firstPeer), "Change transport identity while retaining the same approved pairing")
require(newSession.credentialProfile == firstPeer.credentialProfile, "Preserve the credential profile after an address change")
let replacement = TrustedPeer(host: firstPeer.host, name: "PC", fingerprint: pin, id: UUID())
let authorization = PairedChannelAuthorization(peer: firstPeer, ticket: pin)!
require(authorization.connectionPeer(for: newSession.remembered)?.channelTicket == pin,
        "Extensions can connect after the foreground ticket has been discarded")
require(authorization.connectionPeer(for: replacement) == nil,
        "A Share credential cannot be reused for a replacement pairing")
require(PairedChannelAuthorization(peer: firstPeer, ticket: "malformed") == nil,
        "Reject an invalid Share credential")
require(!replacement.samePairing(as: firstPeer), "Explicit pairing has a new authorization identity")
require(replacement.credentialProfile != firstPeer.credentialProfile, "Explicit pairing cannot reuse the previous credential")
let screen = UUID()
let offer = OriginalPhotoOffer(peer: firstPeer, assetIDs: ["reviewed-photo"], screenSessionID: screen)
let later = OriginalPhotoOffer(peer: firstPeer, assetIDs: offer.assetIDs, screenSessionID: screen)
require(offer.permits("reviewed-photo", offerID: offer.id, transportID: firstPeer.id, screenID: screen) &&
        !later.permits("reviewed-photo", offerID: offer.id, transportID: firstPeer.id, screenID: screen) &&
        !offer.permits("another-photo", offerID: offer.id, transportID: firstPeer.id, screenID: screen) &&
        !offer.permits("reviewed-photo", offerID: offer.id, transportID: newSession.id, screenID: screen) &&
        !offer.permits("reviewed-photo", offerID: offer.id, transportID: firstPeer.id, screenID: UUID()),
        "Original approval belongs to the exact offer, mate, candidate and screen session")
require(offer.permits("reviewed-photo", offerID: offer.id, transportID: firstPeer.id, screenID: screen,
                      now: offer.expiresAt.advanced(by: .nanoseconds(-1))) &&
        !offer.permits("reviewed-photo", offerID: offer.id, transportID: firstPeer.id, screenID: screen,
                       now: offer.expiresAt),
        "An offer expires at its deadline before the UI timeout executes")
let publishedAt = Date()
let broadcast = TrustedBroadcastStatus(peerID: firstPeer.stableID, phase: .live, message: nil,
                                       updatedAt: publishedAt, audioSent: false, sessionID: screen)
require(broadcast.liveSession(for: newSession, now: publishedAt) == screen &&
        broadcast.liveSession(for: replacement, now: publishedAt) == nil &&
        broadcast.liveSession(for: firstPeer, now: publishedAt.addingTimeInterval(8)) == nil,
        "A live screen session belongs to its pairing and expires without updates")
let restriction = BroadcastInputRestriction(pairingID: firstPeer.stableID, fingerprint: firstPeer.fingerprint,
                                            commandID: "restrict", deadline: publishedAt.addingTimeInterval(1))
require(!restriction.requiresStop(for: firstPeer, now: publishedAt) &&
        restriction.requiresStop(for: newSession, now: publishedAt.addingTimeInterval(1)) &&
        !restriction.requiresStop(for: replacement, now: publishedAt.addingTimeInterval(1)),
        "An unacknowledged restrictive input deadline stops only its pairing's Broadcast")

let preparation = TransferPreparation()
let blocked = preparation.begin()
var cancellations = 0
require(preparation.track(blocked) { cancellations += 1 }, "Track the provider for the active preparation")
let nextPreparation = preparation.begin()
require(preparation.isCancelled(blocked) && cancellations == 1 && !preparation.isCancelled(nextPreparation),
        "A new selection cancels the blocked provider")
require(!preparation.track(blocked) { cancellations += 1 } && cancellations == 2,
        "A late provider handle is canceled immediately")
preparation.cancel(blocked)
require(!preparation.isCancelled(nextPreparation), "A stale cancellation cannot cancel a new selection")
require(preparation.track(nextPreparation) { cancellations += 1 }, "Track the replacement provider")
preparation.cancel()
require(cancellations == 3 && preparation.isCancelled(nextPreparation), "Cancel the current provider once")
require(IncomingTransfer.chunkLength("CHUNK 65536", remaining: 65536) == 65536, "Accept a full interleaved chunk")
require(IncomingTransfer.chunkLength("CHUNK 65537", remaining: 65537) == nil, "Reject oversized chunks")
require(IncomingTransfer.chunkLength("CHUNK 1", remaining: 0) == nil, "Reject chunks beyond declared size")
let fileID = String(repeating: "b", count: 32)
let header = "PUSH2 \(fileID) \(pin) 10 Original name.pdf"
let transfer = IncomingTransfer(header: header)!
require(transfer.name == "Original name.pdf", "Preserve a valid filename containing spaces")
require(IncomingTransfer(header: "PUSH2 \(fileID) \(pin) 1 ../private.pdf") == nil, "Reject directory syntax")
require(IncomingTransfer(header: "PUSH2 \(fileID) \(pin) 536870913 large.pdf") != nil, "Accept a file over 512 MB")
require(IncomingTransfer(header: "PUSH2 \(fileID) \(pin) \(TransferStaging.maxFileBytes + 1) large.pdf") == nil, "Reject a file above the declared limit")

let root = FileManager.default.temporaryDirectory.appendingPathComponent("incoming-tests-" + UUID().uuidString)
defer { try? FileManager.default.removeItem(at: root) }
let store = IncomingTransferStore(root: root)

guard case .staged(let started) = try store.prepare(transfer, profile: pin) else { fatalError("New transfer must stage") }
require(started.offset == 0, "New transfer starts empty")
try started.handle.write(contentsOf: Data("12345".utf8))
try started.handle.close()
guard case .staged(let resumed) = try store.prepare(transfer, profile: pin) else { fatalError("Incomplete transfer must resume") }
require(resumed.offset == 5, "Interrupted body resumes from written bytes")
try resumed.handle.close()

let changed = IncomingTransfer(header: "PUSH2 \(fileID) \(pin) 11 Original name.pdf")!
do {
    _ = try store.prepare(changed, profile: pin)
    require(false, "An existing ID cannot change its manifest")
} catch { }

let receipt = try store.record(ReceivedFileReference(name: transfer.name, bytes: 10),
                               from: "Test PC", at: resumed.receipt)
require(store.unimportedReceipts().map { $0.1.reference.id } == [receipt.reference.id],
        "A committed file with pending Activity write has a stable import identity")
try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-8 * 86_400)],
                                      ofItemAtPath: resumed.receipt.path)
store.reclaimExpired()
if case .saved(let pending, let path) = try store.prepare(transfer, profile: pin) {
    require(pending?.reference.id == receipt.reference.id && path == resumed.receipt,
            "An old saved receipt still needs Activity import when replayed")
} else { fatalError("Expiration discarded an unimported receipt") }
try store.markImported(resumed.receipt)
require(store.unimportedReceipts().isEmpty, "An imported record stays absent after clearing Activity")
if case .saved(let pending, _) = try store.prepare(transfer, profile: pin) {
    require(pending == nil, "Replaying a completed transfer must not resurrect history")
}
else { require(false, "A saved transfer must return the same durable result") }
let otherPin = String(repeating: "c", count: 64)
guard case .staged(let elsewhere) = try store.prepare(transfer, profile: otherPin) else { fatalError("Another PC must get a separate transfer") }
require(elsewhere.offset == 0, "Transfer IDs are scoped to the pinned PC")
try elsewhere.handle.write(contentsOf: Data("partial".utf8))
try elsewhere.handle.close()
require(store.unfinishedBytes() >= 7, "Storage includes what an unfinished receive has written")
try store.discardUnfinished()
require(!FileManager.default.fileExists(atPath: elsewhere.data.path), "Discard removes the hidden partial body")
require(FileManager.default.fileExists(atPath: resumed.receipt.path), "Discard keeps completed receipts")
guard case .staged(let expiredPartial) = try store.prepare(transfer, profile: otherPin) else {
    fatalError("Discarded receive must start from the beginning")
}
try expiredPartial.handle.write(contentsOf: Data("partial".utf8))
try expiredPartial.handle.close()
try FileManager.default.setAttributes(
    [.modificationDate: Date().addingTimeInterval(-TransferStaging.resumeLifetime - 60)],
    ofItemAtPath: expiredPartial.data.path
)
guard case .staged(let restarted) = try store.prepare(transfer, profile: otherPin) else {
    fatalError("An expired receive must restart")
}
require(restarted.offset == 0, "Retry after the resume window starts from the beginning")
try restarted.handle.close()

let folder = root.appendingPathComponent("saved", isDirectory: true)
let storage = ReceivedFileStorage(defaultFolder: folder, previewFolder: root.appendingPathComponent("previews"))
let source = root.appendingPathComponent("interrupted-body")
try Data("published".utf8).write(to: source)
var intent: ReceivedFileStorage.PublicationIntent?
let completed = try storage.save(source, named: "Document.txt", planStage: { staging in
    require(!FileManager.default.fileExists(atPath: ReceivedFileWriter.stagingFolder(staging.id, in: folder).path),
            "The intent must be durable before creating the staging directory")
    try store.planStaging(staging)
}, clearStage: store.completeStaging, plan: { intent = $0 })
require(store.pendingStaging().isEmpty, "Success removes the staging journal")
let recovered = storage.recover(intent!)!
require(recovered.reference.id == completed.reference.id, "A committed rename can be reconciled after loss of the receipt")
require(recovered.localURL == completed.localURL, "Reconciliation returns the same file")
let detached = folder.appendingPathComponent("Moved.txt")
try FileManager.default.moveItem(at: recovered.localURL!, to: detached)
try Data("different".utf8).write(to: recovered.localURL!)
require(storage.recover(intent!) == nil, "Do not import a replacement with the same name")

let interruptedID = UUID()
let interruptedOwner = UUID()
let interruptedFolder = ReceivedFileWriter.stagingFolder(interruptedID, in: folder)
try store.planStaging(.init(id: interruptedID, bookmark: nil, token: interruptedOwner))
try FileManager.default.createDirectory(at: interruptedFolder, withIntermediateDirectories: false)
try Data().write(to: ReceivedFileWriter.stagingMarker(interruptedOwner, in: interruptedFolder))
try Data("partial copy".utf8).write(to: interruptedFolder.appendingPathComponent("body"))
let snapshot = store.pendingStaging().first { $0.id == interruptedID }!
try storage.recoverStaging(snapshot)
store.completeStaging(interruptedID)
require(!FileManager.default.fileExists(atPath: interruptedFolder.path) && store.pendingStaging().isEmpty,
        "Restart removes the owned interrupted copy and its journal")
try FileManager.default.createDirectory(at: interruptedFolder, withIntermediateDirectories: false)
let replacementBody = interruptedFolder.appendingPathComponent("body")
try Data("keep".utf8).write(to: replacementBody)
try storage.recoverStaging(snapshot)
require(FileManager.default.fileExists(atPath: replacementBody.path), "Staging cleanup must not remove a replacement")

let outbound = OutboundTransferJournal(container: root)
var lease: OutboundTransferJournal.Batch? = try outbound.makeBatch(for: firstPeer)
try lease!.reserve(10)
let outgoingID = UUID()
let batch = OutboundTransferManifest(id: lease!.id, destination: firstPeer.remembered,
                                    files: [.init(id: outgoingID, name: "Report.pdf", bytes: 10, digest: pin, sent: false)],
                                    version: 3)
let reference = OutboundTransferReference(batchID: batch.id, destination: firstPeer)
require(OutboundTransferReference(notification: reference.notification) == reference &&
        OutboundTransferReference(notification: ["porthole.send.batch": batch.id.uuidString]) == nil,
        "Resume notices require the exact batch, pairing and pin")
require(reference.belongs(to: newSession) && !reference.belongs(to: replacement) &&
        !reference.matches(batch, requireAuthorization: true) && reference.matches(batch, requireAuthorization: false),
        "A draft can be manually reviewed but cannot satisfy a paused-send notice")
var authorizedBatch = batch
authorizedBatch.authorizedAt = Date()
require(reference.matches(authorizedBatch, requireAuthorization: true) &&
        !OutboundTransferReference(batchID: UUID(), destination: firstPeer)
            .matches(authorizedBatch, requireAuthorization: true),
        "An authorized batch cannot satisfy a notice about another batch")

let handoffs = root.appendingPathComponent("handoff-fixtures")
try FileManager.default.createDirectory(at: handoffs, withIntermediateDirectories: true)
let review = ShareHandoff(id: UUID(), date: Date(), destination: firstPeer.remembered, batchID: batch.id,
                          items: [.init(name: "Unavailable.mov", bytes: nil)])
let anotherReview = ShareHandoff(id: UUID(), date: Date().addingTimeInterval(1),
                                 destination: replacement.remembered, batchID: nil,
                                 items: [.init(name: "Unavailable.mov", bytes: nil)])
try ShareHandoff.save(review, in: handoffs)
try ShareHandoff.save(anotherReview, in: handoffs)
require(ShareHandoff.load(in: handoffs, id: review.id) == review &&
        ShareHandoff.load(in: handoffs, id: review.id, for: replacement) == nil &&
        ShareHandoff.load(in: handoffs, for: newSession) == review,
        "A Share handoff retains the exact batch and cannot follow another PC or reused filename")
ShareHandoff.clear(id: review.id, in: handoffs)
require(ShareHandoff.load(in: handoffs, id: review.id) == nil &&
        ShareHandoff.load(in: handoffs, id: anotherReview.id) == anotherReview,
        "Clearing one Share review leaves any newer review intact")

require(!FileNotificationPreference.allowsShareNotification(in: handoffs), "Missing shared notification policy defaults off")
try FileNotificationPreference.save(true, in: handoffs)
require(FileNotificationPreference.allowsShareNotification(in: handoffs), "Share reads the app's true notification choice")
try FileNotificationPreference.save(false, in: handoffs)
require(!FileNotificationPreference.allowsShareNotification(in: handoffs), "Share reads the app's false notification choice")

let original = handoffs.appendingPathComponent("Reviewed.txt")
try Data("item".utf8).write(to: original)
let originalReader = try FileBodyReader(url: original)
let reviewedIdentity = try originalReader.identity()
require(reviewedIdentity.matches(expectedBytes: 4, reviewed: reviewedIdentity), "An unchanged file remains eligible")
try Data("edited".utf8).write(to: original)
require(try !originalReader.identity().matches(expectedBytes: 4, reviewed: reviewedIdentity),
        "A file growing after review cannot match the earlier size")
originalReader.close()
try Data("same".utf8).write(to: original, options: .atomic)
let replacementReader = try FileBodyReader(url: original)
require(try !replacementReader.identity().matches(expectedBytes: 4, reviewed: reviewedIdentity),
        "A same-size replacement cannot match the reviewed file identity")
replacementReader.close()

try lease!.save(batch)
require(outbound.openPending(for: firstPeer) == nil, "The Share and main app cannot claim the same pending batch")
lease = nil
require(outbound.openPending(for: replacement) == nil, "A new pairing must not inherit an approved old batch")
let (opened, stagedBatch) = outbound.openPending(for: newSession)!
require(stagedBatch.files.first?.id == outgoingID && stagedBatch.version == 3,
        "Reopened retries retain item IDs and negotiated integrity version")
require(stagedBatch.destination.channelTicket == nil, "A durable queue never stores a session ticket")
try opened.discard()

var old: OutboundTransferJournal.Batch? = try outbound.makeBatch(for: firstPeer)
try old!.reserve(10)
try old!.save(OutboundTransferManifest(id: old!.id, destination: firstPeer.remembered, files: batch.files))
let oldFolder = old!.folder
old = nil
try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-TransferStaging.resumeLifetime - 60)],
                                      ofItemAtPath: oldFolder.appendingPathComponent("batch.json").path)
require(outbound.openPending(for: firstPeer) == nil, "Expired batches cannot be reopened")
outbound.reclaimExpired()
require(!FileManager.default.fileExists(atPath: oldFolder.path), "Launch cleanup removes expired pending batches")

var mixed: OutboundTransferJournal.Batch? = try outbound.makeBatch(for: firstPeer)
try mixed!.reserve(10)
try mixed!.reserve(10)
let mixedFiles: [OutboundTransferManifest.File] = [
    .init(id: UUID(), name: "Acknowledged.jpg", bytes: 10, digest: pin, sent: true),
    .init(id: UUID(), name: "Pending.jpg", bytes: 10, digest: pin, sent: false)
]
let stagedURLs = try mixedFiles.enumerated().map { index, file in
    let url = mixed!.itemURL(named: file.name, index: index)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 0, count: 10).write(to: url)
    return url
}
try mixed!.save(.init(id: mixed!.id, destination: firstPeer.remembered, files: mixedFiles, version: 3))
let mixedID = mixed!.id
mixed = nil
outbound.reclaimExpired()
require(!FileManager.default.fileExists(atPath: stagedURLs[0].path), "Cleanup removes acknowledged staging")
require(FileManager.default.fileExists(atPath: stagedURLs[1].path), "Cleanup keeps staging for pending items")
if let (batch, manifest) = outbound.openPending(for: firstPeer, id: mixedID) {
    require(manifest.pendingStagedBytes == 10, "Storage shows only pending staged bytes")
    try batch.save(manifest)
    try batch.discard()
} else { fatalError("Cleanup must leave the pending send resumable") }

var unreadable: OutboundTransferJournal.Batch? = try outbound.makeBatch(for: firstPeer)
let savedUnreadable = unreadable!.folder
let unreadableBody = unreadable!.itemURL(named: "Copy.mov", index: 0)
try FileManager.default.createDirectory(at: unreadableBody.deletingLastPathComponent(), withIntermediateDirectories: true)
try Data(repeating: 0, count: 256).write(to: unreadableBody)
try Data("Invalid metadata".utf8).write(to: savedUnreadable.appendingPathComponent("batch.json"))
require(try outbound.unlistedSends(discard: true).count == 0, "Unlisted cleanup skips active batches")
unreadable = nil
var resumable: OutboundTransferJournal.Batch? = try outbound.makeBatch(for: firstPeer)
try resumable!.reserve(10)
try resumable!.save(.init(id: resumable!.id, destination: firstPeer.remembered, files: batch.files, version: 3))
let resumableID = resumable!.id
resumable = nil
let orphanStorage = try outbound.unlistedSends()
require(orphanStorage.count == 1 && orphanStorage.bytes >= 256, "Report storage even when a batch cannot be listed")
require(try outbound.unlistedSends(discard: true).count == 1, "Explicit cleanup finds the unlisted batch")
require(!FileManager.default.fileExists(atPath: savedUnreadable.path), "Clear unlisted storage deletes the orphaned copy")
if let (valid, _) = outbound.openPending(for: firstPeer, id: resumableID) {
    try valid.discard()
} else { fatalError("Clear unlisted storage must keep resumable sends") }

var interruptedSend: OutboundTransferJournal.Batch? = try outbound.makeBatch(for: firstPeer)
let providerItem = OutboundTransferManifest.File(id: UUID(), name: "File-20261123-090011-1.jpg", bytes: 10,
                                                 digest: pin, sent: false, generatedName: true)
try interruptedSend!.reserve(10)
try interruptedSend!.save(.init(id: interruptedSend!.id, destination: firstPeer.remembered,
                                files: [providerItem], version: 3))
interruptedSend = nil
let renewed = try outbound.makeBatch(for: newSession)
try renewed.reserve(10)
let newName = "File-20261123-090123-2.jpg"
let newItem = renewed.itemURL(named: newName, index: 0)
try FileManager.default.createDirectory(at: newItem.deletingLastPathComponent(), withIntermediateDirectories: true)
try Data(repeating: 42, count: 10).write(to: newItem)
let selected = try renewed.saveSelection(.init(id: renewed.id, destination: newSession.remembered,
                                               files: [.init(id: UUID(), name: newName, bytes: 10,
                                                             digest: pin, sent: false, generatedName: true)]), version: 3)
require(selected.files[0].id == providerItem.id && selected.files[0].name == providerItem.name,
        "Re-selecting a provider file must resume the original file identity and wire name")
require(FileManager.default.fileExists(atPath: renewed.itemURL(named: providerItem.name, index: 0).path),
        "A re-selected snapshot must be available under its original wire name")
let shareReceipts = ShareReceiptJournal(containerURL: root)
try shareReceipts.record(.init(id: providerItem.id, date: Date(), peerName: firstPeer.name,
                               name: providerItem.name, bytes: 10, pairingID: firstPeer.stableID))
try shareReceipts.markImported(providerItem.id)
require(outbound.openPending(for: firstPeer) == nil, "An imported receipt must clear the earlier pending item")
try renewed.discard()
outbound.reclaimExpired()

var active: OutboundTransferJournal.Batch? = try outbound.makeBatch(for: firstPeer)
let activeFolder = active!.folder
try active!.reserve(TransferStaging.maxFileBytes)
try active!.reserve(TransferStaging.maxFileBytes)
let otherBatch = try outbound.makeBatch(for: replacement)
do {
    try otherBatch.reserve(1)
    require(false, "The staging quota must be shared across both active batches")
} catch TransferStaging.Failure.sharedBudget { }
outbound.discard(for: firstPeer)
require(active!.isRevoked && !otherBatch.isRevoked, "Forget marks only batches from the old pairing, even while leased")
active = nil
require(!FileManager.default.fileExists(atPath: activeFolder.path), "Releasing a revoked lease removes its staged files")
try otherBatch.reserve(1)
try otherBatch.discard()

var drafts = try (1...8).map { _ in try outbound.makeBatch(for: firstPeer) }
do {
    _ = try outbound.makeBatch(for: firstPeer)
    require(false, "The ninth pending send should hit the batch limit")
} catch TransferStaging.Failure.pendingBatchLimit { }
try drafts.removeLast().discard()
let freedSlot = try outbound.makeBatch(for: firstPeer)
try freedSlot.discard()
for draft in drafts { try draft.discard() }

let deferredChecksumVersions: [Int?] = [nil, 4]
for version in deferredChecksumVersions {
    var pending: OutboundTransferJournal.Batch? = try outbound.makeBatch(for: firstPeer)
    try pending!.reserve(10)
    let id = pending!.id
    try pending!.save(.init(id: id, destination: firstPeer.remembered,
                            files: [.init(id: UUID(), name: "Video.mp4", bytes: 10, digest: "", sent: false)],
                            version: version))
    pending = nil
    require(outbound.pendingBatches().map(\.id) == [id], "Pending sends must show version 4 files before their end-of-transfer checksum")
    let (batch, restored) = outbound.openPending(for: newSession, id: id)!
    require(restored.version == version && restored.files[0].digest.isEmpty, "Resuming must preserve the transfer version and deferred checksum")
    try batch.discard()
    require(outbound.pendingBatches().isEmpty, "Discard must free the pending slot")
}

print("Trusted transport and incoming receipt tests passed")
