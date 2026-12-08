import Foundation
import Network

/// Porthole's link to a PC through the USB cable. The PC opens
/// `CableControl.tunnelPort` through the iPhone's USB service (only a PC this
/// iPhone trusts can) and says which PC it is. The app's usual TLS connection,
/// pinned to that PC, then enters at `CableControl.relayPort` and runs through
/// it end to end, so the cable needs no Wi-Fi. Both ports are loopback only.
final class CableTunnel {
    private let queue = DispatchQueue(label: "porthole.cable-tunnel")
    private var tunnelListener: NWListener?
    private var relayListener: NWListener?
    private var restartScheduled = false
    /// A link from the PC not used yet: the PC's fingerprint, and any bytes after its hello.
    private var waiting: (link: NWConnection, fingerprint: String, extra: Data)?
    /// The PC said hello through the cable (its normalized fingerprint). Set
    /// before `start()`; called on the tunnel's queue.
    var onArrival: ((String) -> Void)?

    /// Listens on both ports; again after they fail (Porthole was suspended).
    func start() {
        queue.async { self.listen() }
    }

    /// Whether a link from the PC with this normalized fingerprint waits to be used.
    func isWaiting(for fingerprint: String) -> Bool {
        queue.sync { waiting?.fingerprint == fingerprint }
    }

    /// Not now: the PC tries again later.
    func decline() {
        queue.async {
            self.waiting?.link.cancel()
            self.waiting = nil
        }
    }

    private func listen() {
        if tunnelListener == nil {
            tunnelListener = makeListener(port: CableControl.tunnelPort) { [weak self] in self?.acceptTunnel($0) }
        }
        if relayListener == nil {
            relayListener = makeListener(port: CableControl.relayPort) { [weak self] in self?.acceptRelay($0) }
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
            if self.tunnelListener === listener { self.tunnelListener = nil }
            if self.relayListener === listener { self.relayListener = nil }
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

    private func acceptTunnel(_ link: NWConnection) {
        link.start(queue: queue)
        readHello(link, buffer: Data())
    }

    private func readHello(_ link: NWConnection, buffer: Data) {
        link.receive(minimumIncompleteLength: 1, maximumLength: 256) { [weak self] data, _, complete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let newline = buffer.firstIndex(of: 10) {
                guard let fingerprint = CableControl.parseHello(String(decoding: buffer[..<newline], as: UTF8.self))
                else { link.cancel(); return }
                self.waiting?.link.cancel()
                self.waiting = (link, fingerprint, Data(buffer[buffer.index(after: newline)...]))
                // The PC gives up on a link the app doesn't take within 5 s.
                self.queue.asyncAfter(deadline: .now() + 4) { [weak link] in
                    guard let link, self.waiting?.link === link else { return }
                    link.cancel()
                    self.waiting = nil
                }
                self.onArrival?(fingerprint)
                return
            }
            guard !complete, error == nil, buffer.count < 256 else { link.cancel(); return }
            self.readHello(link, buffer: buffer)
        }
    }

    /// The app's own TLS connection: joined to the waiting link from the PC.
    private func acceptRelay(_ inner: NWConnection) {
        guard let tunnel = waiting else { inner.cancel(); return }
        waiting = nil
        inner.start(queue: queue)
        let outer = tunnel.link
        if !tunnel.extra.isEmpty { inner.send(content: tunnel.extra, completion: .idempotent) }
        pipe(from: outer, to: inner)
        pipe(from: inner, to: outer)
    }

    private func pipe(from source: NWConnection, to target: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self else { return }
            let ended = complete || error != nil
            guard let data, !data.isEmpty else {
                if ended { source.cancel(); target.cancel() } else { self.pipe(from: source, to: target) }
                return
            }
            target.send(content: data, completion: .contentProcessed { sendError in
                if ended || sendError != nil {
                    source.cancel()
                    target.cancel()
                } else {
                    self.pipe(from: source, to: target)
                }
            })
        }
    }
}
