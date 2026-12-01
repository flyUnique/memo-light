#if os(macOS)
import CoreImage.CIFilterBuiltins
import SwiftUI

struct PairingCodeImage: View {
    let payload: String?
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let codeSide = 160
        return ZStack {
            if let payload {
                if let image = pairingImage(payload) {
                    // Keep each QR module aligned to physical pixels, including denser relay invitations.
                    let modules = CGFloat(image.width)
                    let pixelsPerModule = max(1, floor(CGFloat(codeSide) * displayScale / modules))
                    let side = modules * pixelsPerModule / displayScale
                    Image(decorative: image, scale: 1, orientation: .up)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: side, height: side)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Memolight 配对二维码")
                } else {
                    Text("二维码无法显示，请复制配对码。")
                        .font(.callout)
                        .foregroundStyle(.black)
                }
            }
        }
        .frame(width: CGFloat(codeSide), height: CGFloat(codeSide))
        .padding(16)
        .background(.white, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.black.opacity(0.07)) }
    }

    private func pairingImage(_ code: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(code.utf8)
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}
#endif
