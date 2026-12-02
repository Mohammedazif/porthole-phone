import SwiftUI
import UIKit

enum PortholeColors {
    static let accentUIColor = adaptive(light: 0x576F34, dark: 0xC0D19B)
    static let badgeUIColor = adaptive(light: 0xE8EEDC, dark: 0x2F3824)
    static let primaryUIColor = rgb(0xB9C78A)
    static let onPrimaryUIColor = rgb(0x171B10)

    static let accent = Color(uiColor: accentUIColor)
    static let badge = Color(uiColor: badgeUIColor)
    static let badgeBorder = Color(uiColor: adaptive(light: 0xCCD8BA, dark: 0x3E4934))
    static let primary = Color(uiColor: primaryUIColor)
    static let onPrimary = Color(uiColor: onPrimaryUIColor)
    static let enabledSwitch = Color(uiColor: adaptive(light: 0x576F34, dark: 0x70844B))
    static let onDark = Color(uiColor: rgb(0xC0D19B))

    private static func adaptive(light: Int, dark: Int) -> UIColor {
        UIColor { traits in rgb(traits.userInterfaceStyle == .dark ? dark : light) }
    }

    private static func rgb(_ hex: Int) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1)
    }
}
