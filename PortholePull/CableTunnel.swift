import Foundation
import Network

/// Porthole's link to a PC through the USB cable. While the iPhone is plugged
/// in, the PC keeps one link open to `CableControl.tunnelPort` through the
/// iPhone's USB service (only a PC this iPhone trusts can) and says which PC
/// it is. A connection the app makes to that PC (its session, or a file) can
/// enter at a loopback relay port instead of going over Wi-Fi: the waiting
/// link then says which of the PC's services it's for and carries the app's
/// own pinned TLS end to end. All ports are loopback only.
final class CableTunnel {
    /// One link from the PC: waiting until it's joined to an app connection.
    private final class Link {
        let outer: NWConnection
        var fingerprint: String?
        /// The hello, then any bytes from the PC before the link is joined.
        var held = Data()
        var inner: NWConnection?
        init(_ outer: NWConnection) { self.outer = outer }
    }

    private let queue = DispatchQueue(label: "porthole.cable-tunnel")
    private var listeners: [UInt16: NWListener] = [:]
    private var restartScheduled = false
    /// The link the PC keeps open for the next connection.
    private var spare: Link?
    /// App connections waiting a moment for the PC's next link.
    private var waitingRelays: [(inner: NWConnection, pcPort: UInt16)] = []
    private let lock = NSLock()
    private var carriedFingerprint: String?
    /// The last PC that held a link open, and when.
    private var seen: (fingerprint: String, at: Date)?
    /// A PC said hello through the cable (its normalized fingerprint). Set
    /// before `start()`; called on the tunnel's queue.
    var onArrival: ((String) -> Void)?

    /// Listens on all ports; again after they fail (Porthole was suspended).
    func start() {
        queue.async { self.listen() }
    }

    /// Whether a link from the PC with this normalized fingerprint is waiting.
    func isWaiting(for fingerprint: String) -> Bool {
        queue.sync { spare?.fingerprint == fingerprint }
    }

    /// Whether this PC reaches the app through the cable now: a link waits, or
    /// one did moments ago (each is used up and the next follows at once).
    func isAvailable(for fingerprint: String) -> Bool {
        queue.sync {
            if spare?.fingerprint == fingerprint { return true }
            guard let seen, seen.fingerprint == fingerprint else { return false }
            return Date().timeIntervalSince(seen.at) < 8
        }
    }

    /// The app's session with this PC (normalized fingerprint) runs through
    /// the cable, or with none (nil): its other connections follow it.
    func setCarried(_ fingerprint: String?) {
        lock.lock()
        carriedFingerprint = fingerprint
        lock.unlock()
    }

    func carries(_ fingerprint: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return carriedFingerprint == fingerprint
    }

    var carriesAny: Bool {
        lock.lock()
        defer { lock.unlock() }
        return carriedFingerprint != nil
    }

    private func listen() {
        if listeners[CableControl.tunnelPort] == nil {
            listeners[CableControl.tunnelPort] = makeListener(port: CableControl.tunnelPort) { [weak self] in
                self?.acceptTunnel($0)
            }
        }
        for (relay, pcPort) in CableControl.relays where listeners[relay] == nil {
            listeners[relay] = makeListener(port: relay) { [weak self] in self?.acceptRelay($0, pcPort: pcPort) }
        }
    }

    private func makeListener(port: UInt16, accept: @escaping (NWConnection) -> Void) -> NWListener? {
        guard let number = NWEndpoint.Port(rawValue: port) else { return nil }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: number)
        parameters.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: parameters) else {
            restartLater()
            return nil
        }
        listener.newConnectionHandler = accept
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, case .failed = state else { return }
            listener.cancel()
            for (key, value) in self.listeners where value === listener { self.listeners[key] = nil }
            self.restartLater()
        }
        listener.start(queue: queue)
        return listener
    }

    private func restartLater() {
        guard !restartScheduled else { return }
        restartScheduled = true
        queue.asyncAfter(deadline: .now() + 5) {
            self.restartScheduled = false
            self.listen()
        }
    }

    private func acceptTunnel(_ outer: NWConnection) {
        let link = Link(outer)
        outer.start(queue: queue)
        read(link)
    }

    /// The most passed on at once. A video moves through here whole, and each piece waits
    /// for the one before it.
    private static let pieceSize = 1 << 20

    /// Reads from the PC for as long as the link lasts: the hello first, then
    /// what goes to the app's connection once joined.
    private func read(_ link: Link) {
        link.outer.receive(minimumIncompleteLength: 1, maximumLength: Self.pieceSize) { [weak self] data, _, complete, error in
            guard let self else { return }
            let ended = complete || error != nil
            if let data, !data.isEmpty {
                if let inner = link.inner {
                    inner.send(content: data, completion: .contentProcessed { sendError in
                        if ended || sendError != nil { self.end(link) } else { self.read(link) }
                    })
                    return
                }
                link.held.append(data)
                if link.fingerprint == nil {
                    if let newline = link.held.firstIndex(of: 10) {
                        guard let fingerprint = CableControl.parseHello(
                            String(decoding: link.held[link.held.startIndex..<newline], as: UTF8.self))
                        else { self.end(link); return }
                        link.fingerprint = fingerprint
                        link.held = Data(link.held[link.held.index(after: newline)...])
                        if !ended { self.offer(link) }
                    } else if link.held.count > 256 {
                        self.end(link)
                        return
                    }
                }
            }
            if ended { self.end(link) } else { self.read(link) }
        }
    }

    /// A new link from the PC: for an app connection waiting for one, or kept.
    private func offer(_ link: Link) {
        guard let fingerprint = link.fingerprint else { return }
        seen = (fingerprint, Date())
        if !waitingRelays.isEmpty {
            let relay = waitingRelays.removeFirst()
            join(link, to: relay.inner, pcPort: relay.pcPort)
            return
        }
        // The PC keeps one: a newer link means it gave up on the older one.
        if let old = spare, old !== link { end(old) }
        spare = link
        onArrival?(fingerprint)
    }

    private func end(_ link: Link) {
        link.outer.cancel()
        link.inner?.cancel()
        if spare === link { spare = nil }
    }

    /// One of the app's own TLS connections, for one of the PC's services.
    private func acceptRelay(_ inner: NWConnection, pcPort: UInt16) {
        inner.start(queue: queue)
        if let link = spare {
            spare = nil
            join(link, to: inner, pcPort: pcPort)
            return
        }
        // The PC opens its next link at once after the last one was used.
        waitingRelays.append((inner, pcPort))
        queue.asyncAfter(deadline: .now() + 3) { [weak self, weak inner] in
            guard let self, let inner,
                  let index = self.waitingRelays.firstIndex(where: { $0.inner === inner }) else { return }
            self.waitingRelays.remove(at: index)
            inner.cancel()
        }
    }

    private func join(_ link: Link, to inner: NWConnection, pcPort: UInt16) {
        link.inner = inner
        link.outer.send(content: Data(CableControl.useLine(pcPort).utf8), completion: .idempotent)
        if !link.held.isEmpty {
            inner.send(content: link.held, completion: .idempotent)
            link.held = Data()
        }
        pipe(from: inner, to: link)
    }

    private func pipe(from inner: NWConnection, to link: Link) {
        inner.receive(minimumIncompleteLength: 1, maximumLength: Self.pieceSize) { [weak self] data, _, complete, error in
            guard let self else { return }
            let ended = complete || error != nil
            guard let data, !data.isEmpty else {
                if ended { self.end(link) } else { self.pipe(from: inner, to: link) }
                return
            }
            link.outer.send(content: data, completion: .contentProcessed { sendError in
                if ended || sendError != nil { self.end(link) } else { self.pipe(from: inner, to: link) }
            })
        }
    }
}
