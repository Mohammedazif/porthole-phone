import Foundation

/// A PC with several saved iPhones works with one of them at a time. These
/// lines tell a saved iPhone that the PC is using another one; the iPhone keeps
/// its pairing either way.
enum CompanionSwitch: Equatable {
    /// Before the greeting: the PC is using another iPhone. Answering
    /// `claimLine` asks to become the active one.
    case otherIPhone
    /// Before the greeting: the PC is asking the person whether to switch.
    case waitingForApproval
    /// Before the greeting: the PC stays with the other iPhone.
    case busy
    /// During a session: the PC switched to another iPhone.
    case switched

    init?(line: String, greeted: Bool) {
        switch (line, greeted) {
        case ("PAIR OTHER", false): self = .otherIPhone
        case ("WAIT", false): self = .waitingForApproval
        case ("PAIR BUSY", false): self = .busy
        case ("SWITCHED", true): self = .switched
        default: return nil
        }
    }

    static let claimLine = "USE\n"
    /// The PC gives the person a minute to answer.
    static let approvalSeconds = 75

    /// Opened by the person, an iPhone asks to take over. Reconnecting on its
    /// own, it leaves the other iPhone alone.
    static func claims(userOpened: Bool) -> Bool { userOpened }

    /// After any reply but a request for approval, the iPhone stops
    /// reconnecting on its own until the person opens Porthole or connects.
    var waitsForPerson: Bool { self != .waitingForApproval }

    func status(pcName: String) -> String {
        switch self {
        case .otherIPhone, .busy: return "\(pcName) is using another iPhone."
        case .waitingForApproval: return "Waiting for approval on \(pcName)…"
        case .switched: return "\(pcName) switched to another iPhone."
        }
    }
}
