import CryptoKit
import Foundation

/// Tells a PC that a new pairing comes from an iPhone it already saved, so the
/// PC replaces that entry instead of listing the iPhone twice. Each PC gets its
/// own tag, derived from a secret that never leaves this iPhone, so two PCs
/// can't match their tags to one iPhone.
enum DeviceTag {
    private static let account = "device-tag-secret"

    /// "PHONE <tag>\n" for this PC, or "" without a Keychain secret.
    static func line(for peer: TrustedPeer) -> String {
        guard let secret = PairingCredential.getOrCreate(account),
              let tag = tag(secret: secret, fingerprint: peer.fingerprint) else { return "" }
        return "PHONE \(tag)\n"
    }

    /// 32 lowercase hex digits: HMAC-SHA256 of the PC's certificate fingerprint.
    static func tag(secret: String, fingerprint: String) -> String? {
        guard !secret.isEmpty, !fingerprint.isEmpty else { return nil }
        let code = HMAC<SHA256>.authenticationCode(for: Data("Porthole device tag v1 \(fingerprint)".utf8),
                                                   using: SymmetricKey(data: Data(secret.utf8)))
        return code.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
