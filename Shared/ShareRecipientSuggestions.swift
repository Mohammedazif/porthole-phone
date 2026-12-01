import CryptoKit
import Foundation
import Intents

enum ShareRecipientSuggestions {
    static func identifier(for peer: TrustedPeer) -> String {
        let digest = SHA256.hash(data: Data(peer.credentialProfile.utf8))
        return "porthole.pc." + digest.map { String(format: "%02x", $0) }.joined()
    }

    static func donate(to peer: TrustedPeer) {
        let destinations = SavedPCRegistry(pcs: TrustedPeerStore.shareDestinations())
        guard let pc = destinations.pc(matching: peer) else { return }
        let id = identifier(for: pc.peer)
        let name = INSpeakableString(spokenPhrase: destinations.displayName(of: pc))
        let intent = INSendMessageIntent(recipients: nil, outgoingMessageType: .outgoingMessageText,
                                         content: nil, speakableGroupName: name, conversationIdentifier: id,
                                         serviceName: nil, sender: nil, attachments: nil)
        intent.setImage(INImage.systemImageNamed("desktopcomputer"), forParameterNamed: \.speakableGroupName)
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .outgoing
        interaction.groupIdentifier = id
        interaction.donate { error in
            if error != nil { DiagnosticLog.note("share suggestions: iOS did not record the recipient") }
        }
    }

    static func forget(_ peer: TrustedPeer) {
        INInteraction.delete(with: identifier(for: peer), completion: nil)
    }
}
