import Foundation

func require(_ condition: Bool, _ message: String) {
    guard condition else {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }
}

let pinA = String(repeating: "a1", count: 32), pinB = String(repeating: "b2", count: 32)
let grant = String(repeating: "c3", count: 32)
let home = TrustedPeer(host: "192.168.1.20", name: "HOME-PC", fingerprint: pinA, id: UUID(), pairingID: UUID())
let work = TrustedPeer(host: "10.0.0.8", name: "HOME-PC", fingerprint: pinB, id: UUID(), pairingID: UUID())

// Remember, select, rename, and names that collide.
var registry = SavedPCRegistry()
require(registry.remember(home) && registry.remember(work), "Save two verified PCs")
require(registry.pcs.count == 2 && registry.selectedPC == nil, "Saving does not select")
let homeID = home.credentialProfile, workID = work.credentialProfile
require(registry.pc(homeID)?.id == homeID && registry.pc(matching: work)?.id == workID,
        "A saved PC is keyed like its Keychain account")
require(registry.displayName(of: registry.pcs[0]) == "HOME-PC (192.168.1.20)",
        "Two PCs with one name are told apart by address")
require(registry.rename(workID, to: "  Work  ") && registry.pc(workID)?.name == "Work",
        "Rename trims and shows the new name")
require(registry.displayName(of: registry.pc(homeID)!) == "HOME-PC", "Renamed, the names no longer collide")
require(!registry.rename(workID, to: String(repeating: "x", count: 41)) && !registry.rename(workID, to: "a\nb"),
        "A name is one short line")
require(registry.rename(workID, to: "") && registry.pc(workID)?.name == "HOME-PC", "An empty name restores the PC's own")
require(registry.select(workID) && registry.selectedPC?.id == workID && !registry.select("missing"),
        "Select a saved PC only")

// A verified reconnection updates the address and keeps the person's name.
_ = registry.rename(homeID, to: "Home")
var moved = home.reached(at: "192.168.1.77")
moved.inboxVersion = 4
require(registry.remember(moved) && registry.pcs.count == 2, "Reconnecting doesn't add a second entry")
require(registry.pc(homeID)?.host == "192.168.1.77" && registry.pc(homeID)?.name == "Home" &&
        registry.pc(homeID)?.inboxVersion == 4, "The new verified address and capability are saved")

// One PC on two networks (Wi-Fi and a VPN): both addresses are kept, the last one first.
require(registry.remember(home.reached(at: "100.101.102.103")) &&
        registry.pc(homeID)?.addresses == ["100.101.102.103", "192.168.1.77", "192.168.1.20"],
        "Another network's address joins the PC's addresses")
require(registry.remember(home.reached(at: "192.168.1.77")) &&
        registry.pc(homeID)?.addresses == ["192.168.1.77", "100.101.102.103", "192.168.1.20"],
        "Back on Wi-Fi, its address comes first again without repeats")
for last in 1...6 { _ = registry.remember(home.reached(at: "10.9.9.\(last)")) }
require(registry.pc(homeID)?.addresses.count == 1 + SavedPCRegistry.otherHostLimit &&
        registry.pc(homeID)?.addresses.first == "10.9.9.6", "Only the most recent addresses are kept")
_ = registry.remember(home.reached(at: "192.168.1.77"))
_ = registry.remember(home.reached(at: "100.101.102.103"))
_ = registry.remember(moved)

// The PC reports its own addresses (a VPN's too): saved after the verified one.
var reported = SavedPCRegistry()
_ = reported.remember(home)
require(reported.learnAddresses(["192.168.1.20", "100.70.1.2", "127.0.0.1", "169.254.3.4", "bogus", "1.2.3"], for: home) &&
        reported.pc(homeID)?.addresses == ["192.168.1.20", "100.70.1.2"], "Reported addresses join, unusable ones don't")
require(!reported.learnAddresses(["100.70.1.2"], for: home), "Nothing new, nothing saved")
require(!reported.learnAddresses(["10.0.0.5"], for: work), "Only a saved PC learns addresses")
require(reported.learnAddresses(["100.70.9.9"], for: home) &&
        reported.pc(homeID)?.addresses == ["192.168.1.20", "100.70.9.9", "100.70.1.2"],
        "A newly reported address comes before older ones")
require(SavedPCRegistry.isReachableIPv4("100.68.164.118") && !SavedPCRegistry.isReachableIPv4("0.0.0.0") &&
        !SavedPCRegistry.isReachableIPv4("192.168.1.256") && !SavedPCRegistry.isReachableIPv4("1.2.3.4.5"),
        "Only usable IPv4 addresses")

// A different certificate at the same pairing ID is a different PC.
let replaced = TrustedPeer(host: home.host, name: home.name, fingerprint: pinB, id: UUID(), pairingID: home.stableID)
require(registry.pc(matching: replaced) == nil, "A changed certificate never matches a saved PC")

// Upload grants: files only, bound to their own PC.
require(registry.pc(homeID)?.uploadDestination == nil, "No grant, no Share destination")
require(registry.setUploadGrant(grant, for: home) && !registry.setUploadGrant("short", for: home) &&
        !registry.setUploadGrant(grant, for: replaced), "A grant is stored only for its own PC")
let destination = registry.pc(homeID)?.uploadDestination
require(destination?.channelTicket == grant && destination?.fingerprint == pinA &&
        destination?.stableID == home.stableID && destination?.host == "192.168.1.77",
        "Share sends to the saved PC with its grant and pin")
require(registry.pc(homeID)?.peer.channelTicket == nil, "The reconnect identity carries no ticket")

// Forget: the PC, its grant and the selection go.
require(registry.forget(workID)?.id == workID && registry.selected == nil && registry.forget(workID) == nil,
        "Forgetting the selected PC leaves none selected")
require(registry.pc(homeID)?.uploadGrant == grant, "Other PCs keep their grants")

// Pairing with a saved PC again (it forgot this iPhone): one entry, the new pairing.
var again = SavedPCRegistry()
_ = again.remember(home)
_ = again.remember(work)
_ = again.rename(homeID, to: "Home")
_ = again.setUploadGrant(grant, for: home)
_ = again.select(homeID)
let repaired = TrustedPeer(host: "192.168.1.30", name: "HOME-PC", fingerprint: pinA, id: UUID(), pairingID: UUID())
require(again.earlierPairings(of: repaired).map(\.id) == [homeID] && again.earlierPairings(of: home).isEmpty,
        "The PC's certificate finds its earlier pairing")
require(again.remember(repaired) && again.pcs.count == 2 && again.pc(homeID) == nil, "The new pairing replaces the earlier one")
let repairedPC = again.pc(matching: repaired)
require(again.pcs.first?.id == repaired.credentialProfile && repairedPC?.name == "Home" &&
        repairedPC?.host == "192.168.1.30" && repairedPC?.uploadGrant == nil,
        "It keeps the place and the person's name, not the old grant")
require(again.selected == repaired.credentialProfile && again.pc(workID) != nil, "The selection follows; other PCs stay")
require(repairedPC?.addresses == ["192.168.1.30", "192.168.1.20"], "Paired again elsewhere, the earlier address stays")

// The list has a limit; an existing PC can always reconnect.
var full = SavedPCRegistry()
for index in 0..<SavedPCRegistry.limit {
    let pin = String(repeating: "0", count: 62) + String(format: "%02d", index)
    require(full.remember(TrustedPeer(host: "10.0.0.\(index)", name: "PC \(index)", fingerprint: pin, id: UUID(),
                                      pairingID: UUID())), "Save up to the limit")
}
let known = TrustedPeer(host: "10.0.0.99", name: "PC 0", fingerprint: full.pcs[0].fingerprint, id: UUID(),
                        pairingID: full.pcs[0].pairingID)
let refused = full.remember(work)
let accepted = full.remember(known)
require(!refused && accepted && full.pcs[0].host == "10.0.0.99", "A full list refuses a new PC, not a known one")
let paired = TrustedPeer(host: "10.0.0.98", name: "PC 1", fingerprint: full.pcs[1].fingerprint, id: UUID(), pairingID: UUID())
require(full.remember(paired) && full.pcs.count == SavedPCRegistry.limit && full.pcs[1].matches(paired),
        "A full list takes a saved PC paired again")

// Migration from the single saved PC of earlier versions.
let legacy = home.newSession(host: "192.168.1.20")
let authorization = PairedChannelAuthorization(peer: legacy, ticket: grant)
let migrated = SavedPCRegistry.migrated(from: legacy, fileShare: authorization)
require(migrated.pcs.count == 1 && migrated.selected == homeID && migrated.pcs[0].id == homeID,
        "The earlier PC stays selected under the same Keychain account")
require(migrated.pcs[0].uploadGrant == grant && migrated.pcs[0].lastVerified == nil, "Its Share authorization moves with it")
let stranger = TrustedPeer(host: "10.1.1.1", name: "Other", fingerprint: pinB, id: UUID(), pairingID: UUID())
require(SavedPCRegistry.migrated(from: legacy, fileShare: PairedChannelAuthorization(peer: stranger, ticket: grant))
            .pcs[0].uploadGrant == nil, "Another PC's authorization is not carried over")
require(SavedPCRegistry.migrated(from: nil, fileShare: nil).pcs.isEmpty, "Nothing to migrate")

// The store: migrate once, atomically; a damaged or newer file isn't overwritten.
let root = FileManager.default.temporaryDirectory.appendingPathComponent("porthole-pcs-\(UUID().uuidString)")
defer { try? FileManager.default.removeItem(at: root) }
let store = SavedPCStore(directory: root)
var legacyReads = 0
let first = store.load { legacyReads += 1; return (legacy, authorization) }
require(first.persisted && first.registry.selected == homeID && legacyReads == 1, "First launch migrates and saves")
let second = store.load { legacyReads += 1; return (nil, nil) }
require(second.registry == first.registry && legacyReads == 1, "Later launches read the saved list")
require(store.update { _ = $0.rename(homeID, to: "Home") }?.pc(homeID)?.name == "Home" && store.read()?.pc(homeID)?.name == "Home",
        "Changes are saved")
let file = root.appendingPathComponent("pcs.json")
try! Data("{not json".utf8).write(to: file)
let damaged = store.load { (legacy, authorization) }
require(damaged.failure == .unreadable && damaged.registry.selected == homeID && store.update({ _ in }) == nil &&
        (try? Data(contentsOf: file)) == Data("{not json".utf8), "A damaged list is kept, not overwritten")
let newer = Data("{\"version\":\(SavedPCRegistry.currentVersion + 1),\"unknownShape\":[1,2,3]}".utf8)
try! newer.write(to: file)
let fromNewer = store.load { (legacy, authorization) }
var mutated = false
require(fromNewer.failure == .newerVersion && fromNewer.registry.selected == homeID && store.read() == nil &&
        store.update({ _ in mutated = true }) == nil && !mutated && (try? Data(contentsOf: file)) == newer,
        "A future registry stays byte-for-byte intact through launch and mutation")
try! FileManager.default.removeItem(at: file)
require(store.read() == nil, "No list yet")
try! FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
require(store.load { (legacy, authorization) }.failure == .unavailable && store.update { _ in } == nil,
        "An existing store that cannot be read is never treated as missing")

require(!TrustedPeerStore.isRevoked(home, in: root), "A missing revocation marker leaves a valid pairing available")
require(TrustedPeerStore.revoke(home, in: root), "Revocation survives losing the registry update")
require(TrustedPeerStore.isRevoked(home.newSession(host: "192.168.1.22"), in: root),
        "Revocation covers every session of the exact pairing and pin")
require(!TrustedPeerStore.isRevoked(work, in: root) && !TrustedPeerStore.isRevoked(repaired, in: root),
        "Another pairing or a fresh pairing with the same PC stays available")
print("Saved PCs: remember, rename, select, grants, forget, limit, migration and storage passed")
