import SwiftUI

/// The stacked slides and the sun are also used for the two application icons.
struct MemolightMark: View {
    let size: CGFloat
    var cornerFraction = 0.235

    var body: some View {
        Canvas { context, bounds in
            let scale = bounds.width / 100
            context.scaleBy(x: scale, y: scale)
            let tile = Path(roundedRect: CGRect(x: 0, y: 0, width: 100, height: 100),
                            cornerRadius: 100 * cornerFraction, style: .continuous)
            context.fill(tile, with: .linearGradient(
                Gradient(colors: [Color(red: 0.57, green: 0.51, blue: 0.97),
                                  Color(red: 0.32, green: 0.24, blue: 0.69),
                                  Color(red: 0.16, green: 0.13, blue: 0.38)]),
                startPoint: .zero, endPoint: CGPoint(x: 82, y: 100)
            ))
            var back = context
            back.translateBy(x: 47, y: 45)
            back.rotate(by: .degrees(-15))
            let slide = Path(roundedRect: CGRect(x: -26, y: -23, width: 52, height: 46),
                             cornerRadius: 6)
            back.fill(slide, with: .color(Color(red: 0.77, green: 0.70, blue: 1)))
            var front = context
            front.translateBy(x: 54, y: 55)
            front.rotate(by: .degrees(5))
            front.fill(slide, with: .color(.white))
            let image = Path(roundedRect: CGRect(x: -21, y: -18, width: 42, height: 33), cornerRadius: 3)
            front.clip(to: image)
            front.fill(image, with: .linearGradient(
                Gradient(colors: [Color(red: 0.97, green: 0.62, blue: 0.66),
                                  Color(red: 0.56, green: 0.46, blue: 0.87)]),
                startPoint: CGPoint(x: 0, y: -18), endPoint: CGPoint(x: 0, y: 15)
            ))
            front.fill(Path(ellipseIn: CGRect(x: 3, y: -13, width: 10, height: 10)),
                       with: .color(Color(red: 1, green: 0.91, blue: 0.71)))
            var ridge = Path()
            ridge.move(to: CGPoint(x: -21, y: 8))
            ridge.addLines([CGPoint(x: -9, y: -2), CGPoint(x: 1, y: 6), CGPoint(x: 12, y: 1),
                            CGPoint(x: 21, y: 7), CGPoint(x: 21, y: 16), CGPoint(x: -21, y: 16)])
            ridge.closeSubpath()
            front.fill(ridge, with: .color(Color(red: 0.26, green: 0.22, blue: 0.53)))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
