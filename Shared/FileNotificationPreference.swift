import Foundation

/// The Share extension uses the main app's file notification choice.
enum FileNotificationPreference {
    static func allowsShareNotification(in container: URL? = PortholeAppGroup.containerURL) -> Bool {
        guard let container, let data = try? Data(contentsOf: url(in: container)) else { return false }
        return (try? JSONDecoder().decode(Bool.self, from: data)) == true
    }

    static func save(_ enabled: Bool, in container: URL) throws {
        let data = try JSONEncoder().encode(enabled)
        #if os(iOS)
        try data.write(to: url(in: container), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url(in: container), options: .atomic)
        #endif
    }

    private static func url(in container: URL) -> URL {
        container.appendingPathComponent("file-notifications.json")
    }
}
