import ActivityKit
import AppIntents
import Foundation

/// A file going to or coming from the PC, shown as a Live Activity on the
/// Lock Screen, in Notification Center and in the Dynamic Island.
struct TransferActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// 0…1 of the whole send or receive.
        var fraction: Double
        /// The file going now, for example "IMG_0042.MOV" or "IMG_0042.MOV and 2 more".
        var name: String
        /// How far it is, for example "1.2 GB of 3 GB", or "Saving".
        var amount: String
    }

    /// A generic label for Lock Screen progress.
    var title: String
    var incoming: Bool
    var presentationID: String? = nil
}

extension Notification.Name {
    /// The Live Activity's Stop button identifies a single presentation.
    static let portholeStopTransfer = Notification.Name("porthole.stopTransfer")
}

/// The Stop button on the Live Activity. iOS runs it in Porthole itself,
/// which stops the send or receive as Cancel does (it asks nothing more:
/// the button is the person's own tap on that transfer).
struct StopTransferIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Stop"
    static var description = IntentDescription("Stops this file transfer.")

    @Parameter(title: "Receiving")
    var incoming: Bool
    @Parameter(title: "Transfer")
    var presentationID: String

    init() {}

    init(incoming: Bool, presentationID: String) {
        self.incoming = incoming
        self.presentationID = presentationID
    }

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            NotificationCenter.default.post(name: .portholeStopTransfer, object: nil,
                                            userInfo: ["incoming": incoming, "presentationID": presentationID])
        }
        return .result()
    }
}
