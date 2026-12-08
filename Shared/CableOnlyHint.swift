import Foundation

/// The app notes when a PC is reachable only through the USB cable. Share
/// can't use the cable (only the app holds it), so for that PC it hands its
/// files to the app instead of failing.
enum CableOnlyHint {
    private static var url: URL? {
        PortholeAppGroup.containerURL?.appendingPathComponent("usb-only", isDirectory: false)
    }

    /// The PC (normalized fingerprint) reachable only over USB now, or none.
    static func set(_ fingerprint: String?) {
        guard let url else { return }
        if let fingerprint {
            let note = "\(fingerprint) \(Int(Date().timeIntervalSince1970))"
            try? Data(note.utf8).write(to: url, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Noted for this PC in the last 15 minutes (the app is suspended while
    /// the person shares from another app, so it can't keep it fresher).
    static func isSet(for peer: TrustedPeer) -> Bool {
        guard let url, let note = try? String(contentsOf: url, encoding: .utf8),
              let fingerprint = TrustedPeer.normalizeFingerprint(peer.fingerprint) else { return false }
        let parts = note.split(separator: " ")
        guard parts.count == 2, String(parts[0]) == fingerprint, let time = TimeInterval(parts[1]) else { return false }
        let age = Date().timeIntervalSince1970 - time
        return age >= 0 && age < 15 * 60
    }
}
