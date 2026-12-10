import Foundation

/// One confirmation for the exact companion request and its candidate originals.
struct OriginalPhotoOffer: Equatable {
    static let validitySeconds = 120

    let id = UUID()
    let peer: TrustedPeer
    let assetIDs: [String]
    let screenSessionID: UUID?
    let expiresAt: ContinuousClock.Instant

    init(peer: TrustedPeer, assetIDs: [String], screenSessionID: UUID?, now: ContinuousClock.Instant = .now) {
        self.peer = peer
        self.assetIDs = assetIDs
        self.screenSessionID = screenSessionID
        self.expiresAt = now.advanced(by: .seconds(Self.validitySeconds))
    }

    func permits(_ assetID: String, offerID: UUID, transportID: UUID?, screenID: UUID?,
                 now: ContinuousClock.Instant = .now) -> Bool {
        guard now < expiresAt, id == offerID, peer.id == transportID, assetIDs.contains(assetID) else { return false }
        return screenSessionID.map { $0 == screenID } ?? true
    }
}
