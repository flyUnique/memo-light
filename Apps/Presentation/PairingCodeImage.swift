#if os(macOS)
import CoreImage.CIFilterBuiltins
import SwiftUI

struct PairingCodeImage: View {
    struct Rendered: Sendable {
        let payload: String
        let image: CGImage?
    }

    let rendered: Rendered?
    let isWaitingForImage: Bool
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let codeSide = 160
        return ZStack {
            if let rendered {
                if let image = rendered.image {
                    // Keep each QR module aligned to physical pixels, including denser relay invitations.
                    let modules = CGFloat(image.width)
                    let pixelsPerModule = max(1, floor(CGFloat(codeSide) * displayScale / modules))
                    let side = modules * pixelsPerModule / displayScale
                    Image(decorative: image, scale: 1, orientation: .up)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: side, height: side)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("光影拾记配对二维码")
                } else {
                    Text("二维码无法显示，请复制配对码。")
                        .font(.callout)
                        .foregroundStyle(.black)
                }
            } else if isWaitingForImage {
                ProgressView().controlSize(.small).accessibilityLabel("正在生成二维码")
            }
        }
        .frame(width: CGFloat(codeSide), height: CGFloat(codeSide))
        .padding(16)
        .background(.white, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.black.opacity(0.07)) }
    }

    private nonisolated static let context = CIContext()

    #if compiler(>=6.2)
    @concurrent
    #endif
    nonisolated static func render(_ code: String) async -> Rendered {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(code.utf8)
        let image = filter.outputImage.flatMap { context.createCGImage($0, from: $0.extent) }
        return Rendered(payload: code, image: image)
    }
}
#endif
