import SwiftUI

struct MemolightHero<Actions: View>: View {
    let title: String
    let detail: String
    var fillsAvailableHeight = false
    #if os(iOS)
    var prefersHorizontalArt = false
    #endif
    @ViewBuilder let actions: () -> Actions

    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var pairingDetailHeight: CGFloat = 44
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var heightClass
    #endif

    private var short: Bool {
        #if os(iOS)
        heightClass == .compact && !typeSize.isAccessibilitySize
        #else
        false
        #endif
    }

    private var compact: Bool {
        #if os(iOS)
        !short && !prefersHorizontalArt
        #else
        typeSize.isAccessibilitySize
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if compact && !typeSize.isAccessibilitySize {
                Color.clear.frame(height: 96).accessibilityHidden(true)
            }
            Text(title)
                .font(compact ? .title.bold() : .system(size: 32, weight: .bold))
                .foregroundStyle(.white)
                .accessibilityAddTraits(.isHeader)
            Text(detail)
                .font(.body)
                .foregroundStyle(Color.white.opacity(0.9))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: compact ? .infinity : 360,
                       minHeight: fillsAvailableHeight ? pairingDetailHeight : nil, alignment: .topLeading)
                .padding(.top, 9)
            actions()
                .buttonStyle(HeroActionStyle())
                .padding(.top, short ? 14 : 22)
        }
        .padding(short ? 18 : (compact ? 24 : 32))
        .frame(maxWidth: .infinity, minHeight: short ? 170 : (compact ? 282 : 254),
               maxHeight: fillsAvailableHeight ? .infinity : nil, alignment: .leading)
        .background {
            GeometryReader { proxy in
                let width = proxy.size.width
                let height = proxy.size.height
                let artWidth = compact ? width : min(width * 0.70, height * 2.45)
                ZStack(alignment: compact ? .topTrailing : .trailing) {
                    LinearGradient(colors: [Color(red: 0.067, green: 0.049, blue: 0.16),
                                            Color(red: 0.15, green: 0.07, blue: 0.25)],
                                   startPoint: .leading, endPoint: .trailing)
                    Image(decorative: "MemolightLandscape")
                        .resizable()
                        .scaledToFill()
                        .opacity(typeSize.isAccessibilitySize ? 0.25 : 1)
                        .frame(width: artWidth, height: compact ? min(height, width * 0.55) : height,
                               alignment: .center)
                        .clipped()
                        .mask {
                            LinearGradient(stops: [
                                .init(color: compact ? .white : .clear, location: 0),
                                .init(color: .white, location: compact ? 0.63 : 0.30),
                                .init(color: compact ? .clear : .white, location: 1)
                            ], startPoint: compact ? .top : .leading, endPoint: compact ? .bottom : .trailing)
                        }
                    if !compact {
                        LinearGradient(stops: [
                            .init(color: .black.opacity(0.19), location: 0),
                            .init(color: .black.opacity(0.10), location: 0.43),
                            .init(color: .clear, location: 0.62)
                        ], startPoint: .leading, endPoint: .trailing)
                    }
                }
            }
            .accessibilityHidden(true)
        }
        .clipShape(RoundedRectangle(cornerRadius: 20))
    }
}

extension View {
    func heroSecondaryAction() -> some View {
        buttonStyle(HeroActionStyle(secondary: true))
    }
}

private struct HeroActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    var secondary = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .labelStyle(.titleAndIcon)
            .foregroundStyle(secondary ? .white : Color(red: 0.16, green: 0.13, blue: 0.28))
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .background(.white.opacity(secondary ? 0.15 : 1), in: RoundedRectangle(cornerRadius: 11))
            .opacity(configuration.isPressed ? 0.84 : 1)
            .opacity(enabled ? 1 : 0.60)
    }
}
