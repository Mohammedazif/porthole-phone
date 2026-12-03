import SwiftUI
import UIKit
import UserNotifications

enum PhoneAppearance: String, CaseIterable {
    case system, light, dark

    static let preferenceKey = "porthole.appearance"

    var label: String { rawValue.capitalized }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

@main
struct PortholePullApp: App {
    @UIApplicationDelegateAdaptor(RemoteFileAlertRegistration.self) private var remoteFileAlerts
    @AppStorage(PhoneAppearance.preferenceKey) private var appearance: PhoneAppearance = .system

    init() {
        configureBackIndicator()
        // Install before the first view appears so a cold-launch notification
        // tap can queue its file reference for ContentView to open.
        UNUserNotificationCenter.current().delegate = NoticeDelegate.shared
        RemoteFileAlerts.configure()
    }

    private func configureBackIndicator() {
        let size = UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
        guard let chevron = UIImage(systemName: "chevron.backward", withConfiguration: size) else { return }
        let accent = PortholeColors.accentUIColor
        let palette = UIImage.SymbolConfiguration(paletteColors: [accent])
        let olive = chevron.applyingSymbolConfiguration(palette) ?? chevron.withTintColor(accent)

        // Change only the indicator so UIKit still owns the glass button and back navigation.
        let bar = UINavigationBar.appearance()
        bar.backIndicatorImage = olive.withRenderingMode(.alwaysOriginal)
        bar.backIndicatorTransitionMaskImage = chevron
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(appearance.colorScheme)
                .scrollIndicators(.hidden)
        }
    }
}
