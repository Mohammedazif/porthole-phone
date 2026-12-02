import SwiftUI

/// The sharing control uses the approved thin-rim UI variant of the brand mark.
/// Keep the rim, cursor clearance and reflections together in the vector asset.
struct PortholeLens<Content: View>: View {
    let diameter: CGFloat
    private let content: Content

    init(diameter: CGFloat, @ViewBuilder content: () -> Content) {
        self.diameter = diameter
        self.content = content()
    }

    var body: some View {
        ZStack {
            Image("PortholeShareMark")
                .resizable()
                .renderingMode(.original)
                .scaledToFit()
                .accessibilityHidden(true)

            content
                .frame(width: diameter * 0.66, height: diameter * 0.56)
                .offset(y: -diameter * 0.025)
        }
        .frame(width: diameter, height: diameter)
    }
}
