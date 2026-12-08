import CryptoKit
import Foundation
import Network
import Security

enum TrustedPeerTransport {
    private static let trustQueue = DispatchQueue(label: "porthole.identity")

    /// The fingerprint comes from the desktop QR or an explicit manual entry.
    /// A pinned leaf identifies this peer even on a local IP or with a self-signed cert.
    /// The shared screen goes as interactive video and the controls as
    /// responsive data, so they keep the Wi-Fi first.
    /// Set by the app, not its extensions: the loopback port that carries a
    /// connection to this PC port through the USB cable, when it does now.
    static var cableRoute: ((TrustedPeer, NWEndpoint.Port) -> NWEndpoint.Port?)?

    /// `host` overrides the peer's address (the cable link's loopback relay);
    /// the pinned certificate still decides.
    static func connection(to peer: TrustedPeer, port: NWEndpoint.Port, wifiOnly: Bool = false,
                           host: String? = nil) -> NWConnection {
        let options = NWProtocolTLS.Options()
        let security = options.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv13)
        sec_protocol_options_set_tls_resumption_enabled(security, false)
        sec_protocol_options_set_peer_authentication_required(security, true)
        sec_protocol_options_set_verify_block(security, { _, trust, complete in
            let reference = sec_trust_copy_ref(trust).takeRetainedValue()
            SecTrustSetNetworkFetchAllowed(reference, false)
            guard let chain = SecTrustCopyCertificateChain(reference) as? [SecCertificate], let leaf = chain.first,
                  let fingerprint = TrustedPeer.normalizeFingerprint(peer.fingerprint) else { complete(false); return }
            let digest = SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
            let presented = digest.map { String(format: "%02x", $0) }.joined()
            complete(presented == fingerprint)
        }, trustQueue)
        let parameters = NWParameters(tls: options, tcp: .init())
        if wifiOnly { parameters.requiredInterfaceType = .wifi }
        switch port {
        case 47733:
            // Files go at full speed; while the screen is shared the PC reads
            // them more gently (it knows for sure when it's showing it).
            parameters.serviceClass = .bestEffort
        case 47732: parameters.serviceClass = .interactiveVideo
        default: parameters.serviceClass = .responsiveData
        }
        if host == nil, !wifiOnly, let relay = cableRoute?(peer, port) {
            return NWConnection(host: "127.0.0.1", port: relay, using: parameters)
        }
        return NWConnection(host: NWEndpoint.Host(host ?? peer.host), port: port, using: parameters)
    }

    /// Call once after TLS becomes ready, with the caller's connection deadline active.
    static func authenticate(connection: NWConnection, peer: TrustedPeer, completion: @escaping (Bool) -> Void) {
        guard let ticket = peer.channelTicket, TrustedPeer.isChannelTicket(ticket) else { completion(false); return }
        connection.send(content: Data("AUTH \(ticket)\n".utf8), completion: .contentProcessed { error in
            guard error == nil else { completion(false); return }
            connection.receive(minimumIncompleteLength: 3, maximumLength: 3) { data, _, complete, error in
                completion(error == nil && !complete && data == Data("OK\n".utf8))
            }
        })
    }
}

/// Connection check: opens the PC's inbox as a send would and asks whether a
/// file could be saved there now ("PROBE 1 <id>"). Nothing is sent or stored.
/// Answers once with ok, folder, space, denied, unreachable or timeout.
enum InboxProbe {
    static func run(to peer: TrustedPeer, id: String, seconds: Double = 8,
                    completion: @escaping (String) -> Void) {
        let queue = DispatchQueue(label: "porthole.check.inbox")
        let connection = TrustedPeerTransport.connection(to: peer, port: 47733)
        var finished = false
        var secured = false
        func finish(_ word: String) {
            guard !finished else { return }
            finished = true
            connection.stateUpdateHandler = nil
            connection.cancel()
            completion(word)
        }
        func readLine(_ received: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256) { data, _, done, error in
                var buffer = received
                if let data { buffer.append(data) }
                if let end = buffer.firstIndex(of: 10) {
                    switch String(decoding: buffer[..<end], as: UTF8.self) {
                    case "READY \(id)": finish("ok")
                    case "NOTREADY \(id) space": finish("space")
                    case "NOTREADY \(id) folder": finish("folder")
                    default: finish("timeout")
                    }
                } else if done || error != nil || buffer.count > 256 {
                    finish("timeout")
                } else {
                    readLine(buffer)
                }
            }
        }
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                secured = true
                TrustedPeerTransport.authenticate(connection: connection, peer: peer) { authorized in
                    queue.async {
                        guard !finished else { return }
                        guard authorized else { finish("denied"); return }
                        connection.send(content: Data("PROBE 1 \(id)\n".utf8), completion: .contentProcessed { error in
                            queue.async {
                                if error != nil { finish("timeout") } else if !finished { readLine(Data()) }
                            }
                        })
                    }
                }
            case .waiting, .failed:
                // Refused, no route, or Local Network access off: the inbox can't be reached.
                finish(secured ? "timeout" : "unreachable")
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + seconds) { finish(secured ? "timeout" : "unreachable") }
    }
}

/// Forget PC: asks that PC, with its upload grant, to forget this iPhone too
/// ("REVOKE 1"). Best effort: a PC that is off or older keeps its pairing until
/// it is forgotten there, and the grant is already deleted here.
enum PairingRevocation {
    static func send(to destination: TrustedPeer) {
        guard destination.channelTicket.map(TrustedPeer.isChannelTicket) == true else { return }
        let queue = DispatchQueue(label: "porthole.revoke")
        let connection = TrustedPeerTransport.connection(to: destination, port: 47733)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                TrustedPeerTransport.authenticate(connection: connection, peer: destination) { authorized in
                    guard authorized else { connection.cancel(); return }
                    connection.send(content: Data("REVOKE 1\n".utf8), completion: .contentProcessed { _ in
                        // "REVOKED", or "NO" from a PC that keeps it.
                        connection.receive(minimumIncompleteLength: 1, maximumLength: 32) { _, _, _, _ in
                            connection.cancel()
                        }
                    })
                }
            case .waiting, .failed:
                connection.cancel()
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 10) { connection.cancel() }
    }
}

/// Deletes on the PC what arrived of files the person cancelled here, so
/// nothing continues them later. Only a PC that takes the checksum after
/// the file (inbox 4) knows DROP; an older one keeps the part.
enum TransferDrop {
    static func send(_ ids: [UUID], to peer: TrustedPeer) {
        guard !ids.isEmpty, ids.count <= 500 else { return }
        let queue = DispatchQueue(label: "porthole.transfer.drop")
        let connection = TrustedPeerTransport.connection(to: peer, port: 47733)
        let lines = ids.map { "DROP \($0.uuidString.replacingOccurrences(of: "-", with: "").lowercased())\n" }.joined()
        var received = Data()
        func read() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, done, error in
                if let data { received.append(data) }
                // The PC answers DROPPED for each, then BYE.
                if done || error != nil || String(decoding: received, as: UTF8.self).contains("BYE\n") {
                    connection.cancel()
                } else {
                    read()
                }
            }
        }
        connection.stateUpdateHandler = { state in
            guard case .ready = state else { return }
            TrustedPeerTransport.authenticate(connection: connection, peer: peer) { authorized in
                guard authorized else { connection.cancel(); return }
                connection.send(content: Data("PSHR 4 \(ids.count)\n\(lines)DONE\n".utf8),
                                completion: .contentProcessed { _ in read() })
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 20) { connection.cancel() }
    }
}
