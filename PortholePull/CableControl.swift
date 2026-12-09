import Foundation

/// The PC can show an iPhone's screen through a USB cable. Any iPhone can be on
/// the cable, so before its mouse and keyboard work there, the PC asks the
/// connected app whether the cable picture is this iPhone's screen. Only an
/// iPhone whose screen iOS reports as captured can say yes, and the person
/// confirms it once for each PC.
///
/// PC: `CABLE SHOWN <serial>` when the cable picture appears, `CABLE GONE
/// <serial>` when it goes. iPhone: `CABLE YES|NO <serial>`.
enum CableControl {
    /// Sent with the other capabilities after the greeting.
    static let capabilityLine = "CABLE 1\n"

    struct Notice: Equatable {
        let serial: UInt32
        let peerID: UUID
    }

    struct Question: Equatable {
        let serial: UInt32
        let pcName: String
    }

    /// This iPhone confirmed the cable picture: it is shared through the cable.
    struct Sharing: Equatable {
        let serial: UInt32
        let peerID: UUID
        let since: Date
    }

    /// `CABLE SHOWN 4` is (true, 4); `CABLE GONE 4` is (false, 4).
    static func parse(_ line: String) -> (shown: Bool, serial: UInt32)? {
        let parts = line.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "CABLE", let serial = UInt32(parts[2]) else { return nil }
        switch parts[1] {
        case "SHOWN": return (true, serial)
        case "GONE": return (false, serial)
        default: return nil
        }
    }

    static func answerLine(mine: Bool, serial: UInt32) -> String {
        "CABLE \(mine ? "YES" : "NO") \(serial)\n"
    }

    /// Stop sharing: the PC drops the cable picture; it can be shown again.
    static func stopLine(serial: UInt32) -> String {
        "CABLE STOP \(serial)\n"
    }

    /// Over Cable: show this iPhone's screen through the cable.
    static let startLine = "CABLE START\n"

    /// `HELD?`: the PC wants to know how the phone is held while its cable
    /// picture is shown, to aim the pointer on it (the USB picture comes with
    /// no turn reports). The app answers `HELD <n>` (HeldOrientation) on
    /// each change. An older PC never asks.
    static let heldQuestion = "HELD?"
    static func heldLine(_ held: UInt8) -> String { "HELD \(held)\n" }

    /// The app's link through the cable (CableTunnel): the PC reaches
    /// `tunnelPort` through the iPhone's USB service; the app's own TLS
    /// connections enter at a relay port for each of the PC's services.
    static let tunnelPort: UInt16 = 47739
    static let relayPort: UInt16 = 47740 // the app's session (PC 47731)
    static let filesRelayPort: UInt16 = 47741 // files (PC 47733)
    static let relays: [UInt16: UInt16] = [relayPort: 47731, filesRelayPort: 47733]

    /// Which of the PC's services a link through the cable is for.
    static func useLine(_ pcPort: UInt16) -> String { "USE \(pcPort)\n" }

    /// The ways the app can reach the PC now: through USB, over Wi-Fi.
    static func routesLine(usb: Bool, wifi: Bool) -> String { "ROUTES \(usb ? 1 : 0) \(wifi ? 1 : 0)\n" }

    /// `ROUTE USB|WIFI`: the PC asks the app to move its connection (true: USB).
    static func parseRoute(_ line: String) -> Bool? {
        switch line {
        case "ROUTE USB": return true
        case "ROUTE WIFI": return false
        default: return nil
        }
    }

    /// `PORTHOLE CABLE 1 <fingerprint>`, the PC's first line through the
    /// cable: its normalized certificate fingerprint.
    static func parseHello(_ line: String) -> String? {
        let prefix = "PORTHOLE CABLE 1 "
        guard line.hasPrefix(prefix) else { return nil }
        let digits = line.dropFirst(prefix.count).lowercased()
        guard digits.utf8.count == 64,
              digits.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return digits
    }

    /// `CABLE READY 1`: an iPhone on the PC's cable can be shown (Over Cable);
    /// `CABLE READY 0`: not any more.
    static func parseReady(_ line: String) -> Bool? {
        switch line {
        case "CABLE READY 1": return true
        case "CABLE READY 0": return false
        default: return nil
        }
    }

    enum Decision: Equatable {
        /// This iPhone is on the cable, and this PC was allowed before.
        case yes
        /// This iPhone's screen isn't being captured: another iPhone is on the cable.
        case no
        /// Ask the person.
        case ask
        /// Decide later: right after the notice, or while Porthole is in the background.
        case wait
    }

    /// `captured`: iOS reports this screen as captured. A Porthole broadcast is
    /// a capture too, so then only the person can tell. `settled`: a moment has
    /// passed since the notice, so a quick switch back doesn't ask. In the
    /// background iOS may not report the capture, and can't ask.
    static func decide(captured: Bool, broadcasting: Bool, allowedBefore: Bool,
                       settled: Bool, foreground: Bool) -> Decision {
        if captured && !broadcasting && allowedBefore { return .yes }
        guard settled, foreground else { return .wait }
        return captured ? .ask : .no
    }
}

/// PCs the person allowed to use their mouse and keyboard over the cable, by
/// certificate fingerprint.
struct CableAllowance {
    static let key = "porthole.cableControlPCs"
    var defaults: UserDefaults = .standard

    func allowed(_ fingerprint: String) -> Bool {
        stored.contains(fingerprint.lowercased())
    }

    func allow(_ fingerprint: String) {
        var pcs = stored
        guard !pcs.contains(fingerprint.lowercased()) else { return }
        pcs.append(fingerprint.lowercased())
        defaults.set(pcs, forKey: Self.key)
    }

    func forget(_ fingerprint: String) {
        let pcs = stored.filter { $0 != fingerprint.lowercased() }
        defaults.set(pcs, forKey: Self.key)
    }

    private var stored: [String] { defaults.stringArray(forKey: Self.key) ?? [] }
}
