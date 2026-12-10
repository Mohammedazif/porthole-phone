import Foundation

/// A PC this iPhone has paired with and verified. Keyed like its Keychain account
/// (stable pairing ID and pinned certificate), so saving, switching and forgetting
/// never mixes two PCs up, even when both have the same name.
struct SavedPC: Codable, Equatable, Identifiable {
    var pairingID: UUID
    var fingerprint: String
    /// The name the PC gives itself when it is verified.
    var computerName: String
    /// The person's own name for it (Rename); nil uses the computer name.
    var alias: String?
    /// The last address the PC was verified at. Bonjour only suggests addresses;
    /// a new one is saved after the pinned certificate matches there.
    var host: String
    /// Other addresses the PC was verified at, most recent first: the same PC
    /// on another network, such as a VPN. Tried together with `host`.
    var otherHosts: [String]?
    var resumable: Bool
    var inboxVersion: Int?
    /// This PC's upload grant: its file ticket, good only for its inbox (port 47733).
    /// Share › Porthole uses it to send here while another PC is connected.
    var uploadGrant: String?
    var lastVerified: Date?

    var id: String { "\(pairingID.uuidString.lowercased())/\(fingerprint)" }

    /// Every address to try, the last verified one first.
    var addresses: [String] { [host] + (otherHosts ?? []).filter { $0 != host } }

    var name: String {
        if let alias, !alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return alias }
        return computerName
    }

    /// The identity to reconnect with: no session ticket.
    var peer: TrustedPeer {
        var peer = TrustedPeer(host: host, name: name, fingerprint: fingerprint, id: pairingID, pairingID: pairingID)
        peer.resumable = resumable
        peer.inboxVersion = inboxVersion
        return peer
    }

    /// Where Share › Porthole sends files for this PC, or nil before Porthole has
    /// received this PC's upload grant.
    var uploadDestination: TrustedPeer? {
        guard let uploadGrant, TrustedPeer.isChannelTicket(uploadGrant) else { return nil }
        var destination = peer
        destination.channelTicket = uploadGrant
        destination.resumable = true
        destination.inboxVersion = max(3, inboxVersion ?? 3)
        return destination
    }

    func matches(_ peer: TrustedPeer) -> Bool {
        pairingID == peer.stableID && fingerprint == peer.fingerprint
    }
}

/// Every saved PC, and the one selected for screen sharing, clipboard and
/// Bluetooth verification. Files can go to any saved PC with an upload grant.
struct SavedPCRegistry: Codable, Equatable {
    static let currentVersion = 1
    static let limit = 8
    static let nameLimit = 40
    static let otherHostLimit = 4

    /// The addresses other than `host`, most recent first, without repeats.
    static func otherHosts(than host: String, from addresses: [String]) -> [String]? {
        var seen: Set<String> = [host]
        let others = addresses.filter { seen.insert($0).inserted }
        return others.isEmpty ? nil : Array(others.prefix(otherHostLimit))
    }

    var version = SavedPCRegistry.currentVersion
    var pcs: [SavedPC] = []
    var selected: String?

    var selectedPC: SavedPC? { selected.flatMap(pc) }

    func pc(_ id: String) -> SavedPC? { pcs.first { $0.id == id } }
    func pc(matching peer: TrustedPeer) -> SavedPC? { pcs.first { $0.matches(peer) } }

    /// Names as shown in a list: two PCs with the same name get their address added.
    func displayName(of pc: SavedPC) -> String {
        let same = pcs.filter { $0.name.localizedCaseInsensitiveCompare(pc.name) == .orderedSame }
        return same.count > 1 ? "\(pc.name) (\(pc.host))" : pc.name
    }

    /// Earlier pairings with the PC this peer is: same certificate, another
    /// pairing ID. Pairing with a PC again (after it forgot this iPhone, or by
    /// scanning its code again) leaves its earlier pairing unusable.
    func earlierPairings(of peer: TrustedPeer) -> [SavedPC] {
        pcs.filter { $0.fingerprint == peer.fingerprint && $0.pairingID != peer.stableID }
    }

    /// A verified connection: saves the PC, or brings its name, address and
    /// capabilities up to date. A new pairing with a saved PC takes the earlier
    /// one's place, name and selection. False only when it is new and the list is full.
    @discardableResult
    mutating func remember(_ peer: TrustedPeer, verifiedAt date: Date = Date()) -> Bool {
        let computerName = TrustedPeer.computerName(peer.name) ?? peer.name
        if let index = pcs.firstIndex(where: { $0.matches(peer) }) {
            pcs[index].computerName = computerName
            pcs[index].otherHosts = Self.otherHosts(than: peer.host, from: pcs[index].addresses)
            pcs[index].host = peer.host
            pcs[index].resumable = pcs[index].resumable || peer.resumable
            if let version = peer.inboxVersion { pcs[index].inboxVersion = max(version, pcs[index].inboxVersion ?? 0) }
            pcs[index].lastVerified = date
            return true
        }
        guard TrustedPeer.normalizeFingerprint(peer.fingerprint) != nil else { return false }
        let earlier = earlierPairings(of: peer)
        guard pcs.count < Self.limit || !earlier.isEmpty else { return false }
        let pc = SavedPC(pairingID: peer.stableID, fingerprint: peer.fingerprint, computerName: computerName,
                         alias: earlier.first?.alias, host: peer.host,
                         otherHosts: Self.otherHosts(than: peer.host, from: earlier.flatMap(\.addresses)),
                         resumable: peer.resumable, inboxVersion: peer.inboxVersion, uploadGrant: nil,
                         lastVerified: date)
        guard let place = pcs.firstIndex(where: { $0.id == earlier.first?.id }) else {
            pcs.append(pc)
            return true
        }
        pcs[place] = pc
        let replaced = Set(earlier.map(\.id))
        pcs.removeAll { replaced.contains($0.id) }
        if let selected, replaced.contains(selected) { self.selected = pc.id }
        return true
    }

    @discardableResult
    mutating func select(_ id: String) -> Bool {
        guard pc(id) != nil else { return false }
        selected = id
        return true
    }

    /// An empty name goes back to the computer's own name.
    @discardableResult
    mutating func rename(_ id: String, to name: String) -> Bool {
        guard let index = pcs.firstIndex(where: { $0.id == id }) else { return false }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= Self.nameLimit, !trimmed.contains(where: { $0.isNewline }) else { return false }
        pcs[index].alias = trimmed.isEmpty ? nil : trimmed
        return true
    }

    /// Removes the PC and its upload grant. Forgetting the selected PC leaves none selected.
    @discardableResult
    mutating func forget(_ id: String) -> SavedPC? {
        guard let index = pcs.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = pcs.remove(at: index)
        if selected == id { selected = nil }
        return removed
    }

    /// The addresses the PC reports for itself (ADDRESSES), such as its VPN
    /// address: tried with the verified ones, so one QR scan on Wi-Fi also finds
    /// the PC over a VPN. Every connection still checks the pinned certificate.
    /// False when nothing changed.
    @discardableResult
    mutating func learnAddresses(_ reported: [String], for peer: TrustedPeer) -> Bool {
        guard let index = pcs.firstIndex(where: { $0.matches(peer) }) else { return false }
        let usable = reported.filter(Self.isReachableIPv4)
        let others = Self.otherHosts(than: pcs[index].host, from: usable + pcs[index].addresses.dropFirst())
        guard others != pcs[index].otherHosts else { return false }
        pcs[index].otherHosts = others
        return true
    }

    /// A dotted IPv4 address other than loopback, link-local or unspecified.
    static func isReachableIPv4(_ address: String) -> Bool {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        let values = parts.compactMap { $0.count <= 3 && $0.allSatisfy(\.isNumber) ? Int($0) : nil }
        guard parts.count == 4, values.count == 4, values.allSatisfy({ (0...255).contains($0) }) else { return false }
        return values[0] != 127 && values[0] != 0 && !(values[0] == 169 && values[1] == 254)
    }

    @discardableResult
    mutating func setUploadGrant(_ grant: String, for peer: TrustedPeer) -> Bool {
        guard TrustedPeer.isChannelTicket(grant), let index = pcs.firstIndex(where: { $0.matches(peer) }) else { return false }
        pcs[index].uploadGrant = grant
        return true
    }

    @discardableResult
    mutating func setInboxVersion(_ version: Int, for peer: TrustedPeer) -> Bool {
        guard let index = pcs.firstIndex(where: { $0.matches(peer) }) else { return false }
        pcs[index].inboxVersion = max(version, pcs[index].inboxVersion ?? 0)
        return true
    }

    /// The single saved PC of earlier versions becomes the first entry, selected,
    /// with its Keychain account (pairing ID and pin) and its Share authorization.
    static func migrated(from legacy: TrustedPeer?, fileShare: PairedChannelAuthorization?) -> SavedPCRegistry {
        var registry = SavedPCRegistry()
        guard let legacy else { return registry }
        let peer = legacy.remembered
        guard registry.remember(peer, verifiedAt: Date(timeIntervalSince1970: 0)) else { return registry }
        registry.pcs[0].lastVerified = nil
        if let fileShare, let destination = fileShare.connectionPeer(for: peer), let grant = destination.channelTicket {
            registry.setUploadGrant(grant, for: peer)
        }
        registry.selected = registry.pcs[0].id
        return registry
    }
}

/// Saved PCs on disk: one versioned file, written atomically, in the App Group so
/// Share › Porthole sees the same list. The single-PC files of earlier versions are
/// left in place, so an interrupted migration simply runs again, and an older build
/// still finds its PC.
struct SavedPCStore {
    enum Failure: Error, Equatable { case unavailable, unreadable, newerVersion }

    struct LoadResult {
        let registry: SavedPCRegistry
        let failure: Failure?
        var persisted: Bool { failure == nil }
    }

    enum Contents {
        case missing
        case registry(SavedPCRegistry)
        case failure(Failure)
    }

    private struct Version: Decodable {
        let version: Int
    }

    let directory: URL
    private var url: URL { directory.appendingPathComponent("pcs.json") }
    private static let lock = NSLock()

    init(directory: URL) { self.directory = directory }

    /// The App Group copy, shared with Share › Porthole; nil without the App Group.
    static func shared() -> SavedPCStore? {
        PortholeAppGroup.containerURL.map { SavedPCStore(directory: $0.appendingPathComponent("Pairing", isDirectory: true)) }
    }

    private static let local = SavedPCStore(directory: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("PortholePairing", isDirectory: true))

    static var application: SavedPCStore { shared() ?? local }

    /// Migrate the earlier single-PC record only when the list is missing.
    /// The fallback shown for an unreadable list never replaces its bytes.
    func load(migrating legacy: () -> (TrustedPeer?, PairedChannelAuthorization?)) -> LoadResult {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let contents = readContents()
        if case .registry(let registry) = contents {
            return LoadResult(registry: registry, failure: nil)
        }
        let (peer, share) = legacy()
        let registry = SavedPCRegistry.migrated(from: peer, fileShare: share)
        if case .failure(let failure) = contents {
            return LoadResult(registry: registry, failure: failure)
        }
        return LoadResult(registry: registry, failure: write(registry) ? nil : .unavailable)
    }

    /// Reads without migrating: what the Share extension uses.
    func read() -> SavedPCRegistry? {
        guard case .registry(let registry) = contents() else { return nil }
        return registry
    }

    func contents() -> Contents {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return readContents()
    }

    /// Applies a change to the list on disk and saves it. Nil when it couldn't be saved.
    @discardableResult
    func update(missingRegistry: () -> SavedPCRegistry = { SavedPCRegistry() },
                _ change: (inout SavedPCRegistry) -> Void) -> SavedPCRegistry? {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let previous: SavedPCRegistry?
        switch readContents() {
        case .missing: previous = nil
        case .registry(let stored): previous = stored
        case .failure: return nil
        }
        var registry = previous ?? missingRegistry()
        change(&registry)
        if registry == previous { return registry }
        return write(registry) ? registry : nil
    }

    private func readContents() -> Contents {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            (error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError) {
            return .missing
        } catch {
            return .failure(.unavailable)
        }
        let decoder = JSONDecoder()
        if let version = try? decoder.decode(Version.self, from: data),
           version.version > SavedPCRegistry.currentVersion {
            return .failure(.newerVersion)
        }
        guard let registry = try? decoder.decode(SavedPCRegistry.self, from: data),
              registry.version == SavedPCRegistry.currentVersion else { return .failure(.unreadable) }
        return .registry(registry)
    }

    private func write(_ registry: SavedPCRegistry) -> Bool {
        guard let data = try? JSONEncoder().encode(registry) else { return false }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            #if os(iOS)
            var parent = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try parent.setResourceValues(values)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: url, options: .atomic)
            #endif
            return true
        } catch {
            return false
        }
    }
}

extension TrustedPeerStore {
    /// PCs Share › Porthole can send to now, the selected one first: every saved PC
    /// with an upload grant, and the selected PC through its current authorization.
    static func shareDestinations() -> [SavedPC] {
        let active = load()
        let activeReady = active.map { fileSharePeer(matching: $0) != nil } ?? false
        guard let contents = SavedPCStore.shared()?.contents() else { return [] }
        let registry: SavedPCRegistry
        switch contents {
        case .registry(let stored): registry = stored
        case .missing:
            // Data from an earlier version: only the selected PC.
            guard let active, activeReady else { return [] }
            return SavedPCRegistry.migrated(from: active, fileShare: nil).pcs
        case .failure: return []
        }
        let usable = registry.pcs.filter { pc in
            !isRevoked(pc.peer) &&
                (pc.uploadDestination != nil || (activeReady && active.map { pc.matches($0) } == true))
        }
        let firstID = (active.flatMap { peer in usable.first { $0.matches(peer) } } ?? registry.selectedPC)?.id
        return usable.filter { $0.id == firstID } + usable.filter { $0.id != firstID }
    }

    /// Where a reviewed batch goes: the PC it was reviewed for, if it is still saved
    /// with the same pinned certificate. Nil once that PC is forgotten or re-paired.
    static func uploadDestination(matching reviewed: TrustedPeer) -> TrustedPeer? {
        guard !isRevoked(reviewed), let contents = SavedPCStore.shared()?.contents() else { return nil }
        switch contents {
        case .registry(let registry):
            guard let pc = registry.pc(matching: reviewed) else { return nil }
            return fileSharePeer(matching: reviewed) ?? pc.uploadDestination
        case .missing: return fileSharePeer(matching: reviewed)
        case .failure: return nil
        }
    }
}
