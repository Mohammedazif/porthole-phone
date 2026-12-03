import SwiftUI
import UIKit

private enum GlassColors {
    /// Edge of a frosted button: bright on light pages, faint on dark ones.
    static let rim = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.16)
                                                                     : UIColor(white: 1, alpha: 0.7) })
    static let shadow = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0, alpha: 0.4)
                                                                        : UIColor(white: 0, alpha: 0.08) })
}

// Liquid Glass on iOS 26, built with Xcode 26 or later. Older systems and older Xcode
// builds get the frosted look Porthole had before, so the app still runs from iOS 17.

/// A capsule button with an olive fill for the main action on a screen.
struct GlassCapsuleButton: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let title: String
    var systemImage: String? = nil
    var prominent = false
    var tint: Color? = nil
    var expands = true
    var compact = false
    let action: () -> Void

    var body: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            if prominent {
                Button(action: action) { label.foregroundStyle(prominentInk) }
                    .buttonStyle(.glassProminent)
                    .tint(tint ?? PortholeColors.primary)
                    .controlSize(.large)
            } else {
                Button(action: action) { label }
                    .buttonStyle(.glass)
                    .tint(tint)
                    .controlSize(.large)
            }
        } else {
            frosted
        }
        #else
        frosted
        #endif
    }

    private var prominentInk: Color { tint == nil ? PortholeColors.onPrimary : .white }

    private var label: some View {
        HStack(spacing: 8) {
            if let systemImage {
                Image(systemName: systemImage)
                    .foregroundStyle(prominent ? prominentInk : tint ?? PortholeColors.accent)
            }
            Text(title)
        }
        .font(compact ? .subheadline.weight(.semibold) : .headline)
        .multilineTextAlignment(.center)
        .lineLimit(compact && !dynamicTypeSize.isAccessibilitySize ? 2 : nil)
        .frame(maxWidth: expands ? .infinity : nil)
        .padding(.vertical, 4)
    }

    private var frosted: some View {
        Button(action: action) {
            label
                .padding(.vertical, 8)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .foregroundStyle(prominent ? prominentInk : tint ?? Color.primary)
                .background {
                    if prominent {
                        Capsule().fill(tint ?? PortholeColors.primary)
                    } else {
                        Capsule().fill(.ultraThinMaterial)
                    }
                }
                .overlay { Capsule().strokeBorder(prominent ? Color.white.opacity(0.25) : GlassColors.rim, lineWidth: 1) }
                .shadow(color: GlassColors.shadow, radius: 10, y: 4)
        }
        .buttonStyle(.plain)
    }
}

/// A round glass button holding one symbol, such as Back or Switch PC.
struct GlassIconButton: View {
    let systemImage: String
    let label: String
    let action: () -> Void

    var body: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            Button(action: action) { symbol }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .tint(PortholeColors.accent)
                .accessibilityLabel(label)
        } else {
            frosted
        }
        #else
        frosted
        #endif
    }

    private var symbol: some View {
        Image(systemName: systemImage)
            .font(.body.weight(.semibold))
            .symbolRenderingMode(.palette)
            .foregroundStyle(PortholeColors.accent, PortholeColors.accent)
            .frame(width: 22, height: 22)
    }

    private var frosted: some View {
        Button(action: action) {
            symbol
                .frame(width: 44, height: 44)
                .background(.ultraThinMaterial, in: Circle())
                .overlay { Circle().strokeBorder(GlassColors.rim, lineWidth: 1) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

struct PortholeIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        Label {
            configuration.title
        } icon: {
            configuration.icon
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(PortholeColors.accent)
        }
        .labelStyle(.titleAndIcon)
    }
}

struct OliveSegmentedPicker<Value: Hashable>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var indicator
    let label: String
    @Binding var selection: Value
    let options: [Value]
    let title: (Value) -> String

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            Picker(label, selection: $selection) {
                ForEach(options, id: \.self) { option in
                    Text(title(option)).tag(option)
                }
            }
            .pickerStyle(.menu)
        } else {
            track
                .accessibilityElement(children: .contain)
                .accessibilityLabel(label)
        }
    }

    private var segments: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                let selected = selection == option
                Button {
                    selection = option
                } label: {
                    Text(title(option))
                        .font(.subheadline.weight(selected ? .semibold : .regular))
                        .foregroundStyle(selected ? PortholeColors.accent : Color.primary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .padding(.horizontal, 4)
                        .background {
                            if selected { selectionIndicator }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(4)
        .animation(reduceMotion ? nil : .smooth(duration: 0.28), value: selection)
    }

    @ViewBuilder
    private var track: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 0) {
                segments
            }
            .background(.thinMaterial, in: Capsule())
            .overlay {
                Capsule().strokeBorder(Color.primary.opacity(0.12))
                    .allowsHitTesting(false)
            }
        } else {
            segments.background(.regularMaterial, in: Capsule())
        }
        #else
        segments.background(.regularMaterial, in: Capsule())
        #endif
    }

    @ViewBuilder
    private var selectionIndicator: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            Capsule()
                .fill(.clear)
                .glassEffect(.regular.tint(PortholeColors.primary.opacity(0.36)).interactive(), in: Capsule())
                .glassEffectID("selection", in: indicator)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } else {
            frostedSelection
        }
        #else
        frostedSelection
        #endif
    }

    private var frostedSelection: some View {
        Capsule()
            .fill(PortholeColors.accent.opacity(0.18))
            .overlay { Capsule().strokeBorder(PortholeColors.accent.opacity(0.28)) }
            .matchedGeometryEffect(id: "selection", in: indicator)
    }
}

/// A floating glass surface, such as the banner for a file that arrived.
struct GlassPanel<S: Shape>: ViewModifier {
    let shape: S
    var interactive = false

    @ViewBuilder
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(interactive), in: shape)
        } else {
            content.background(.regularMaterial, in: shape)
        }
        #else
        content.background(.regularMaterial, in: shape)
        #endif
    }
}

/// The Share screen lens: dark glass on iOS 26.
struct LensGlass: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            // Not .interactive(): an interactive glass layer takes the tap the button needs.
            content.glassEffect(.regular.tint(.black.opacity(0.6)), in: Circle())
        } else {
            content
        }
        #else
        content
        #endif
    }
}

extension View {
    func glassPanel<S: Shape>(_ shape: S, interactive: Bool = false) -> some View {
        modifier(GlassPanel(shape: shape, interactive: interactive))
    }
}
