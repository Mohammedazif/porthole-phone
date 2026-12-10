import Foundation
import OSLog

/// Local diagnostics can contain filenames and provider errors.
enum DiagnosticLog {
    private static let logger = Logger(subsystem: "local.porthole.pull", category: "Transfer")

    static func note(_ text: String) {
        let line = String(text.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ").prefix(300))
        logger.debug("\(line, privacy: .private)")
    }
}
