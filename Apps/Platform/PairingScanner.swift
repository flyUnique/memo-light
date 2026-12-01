#if os(iOS)
import AVFoundation
import SwiftUI
import UIKit

struct PairingScanner: UIViewControllerRepresentable {
    let onValue: (String) -> Void
    let onError: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        let controller = ScannerController()
        controller.onValue = onValue
        controller.onError = onError
        return controller
    }

    func updateUIViewController(_ controller: ScannerController, context: Context) {}
}

final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onValue: ((String) -> Void)?
    var onError: ((String) -> Void)?
    private let camera = CameraSession()
    private var preview: AVCaptureVideoPreviewLayer?
    private var reported = false
    private var configuring = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if preview != nil {
            if !reported { camera.start() }
            return
        }
        guard !configuring else { return }
        configuring = true
        Task {
            defer { configuring = false }
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard viewIfLoaded?.window != nil else { return }
            guard granted else { onError?("请在设置中允许使用相机，或粘贴配对码。"); return }
            configure()
        }
    }

    private func configure() {
        let output = AVCaptureMetadataOutput()
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              camera.capture.canAddInput(input), camera.capture.canAddOutput(output) else {
            onError?("相机不可用，请粘贴配对码。")
            return
        }
        camera.capture.addInput(input)
        camera.capture.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        guard output.availableMetadataObjectTypes.contains(.qr) else {
            onError?("相机无法识别二维码，请粘贴配对码。")
            return
        }
        output.metadataObjectTypes = [.qr]
        let layer = AVCaptureVideoPreviewLayer(session: camera.capture)
        layer.videoGravity = .resizeAspectFill
        view.layer.addSublayer(layer)
        preview = layer
        view.setNeedsLayout()
        camera.start()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        camera.stop()
    }

    nonisolated func metadataOutput(
        _ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard let value = (metadataObjects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
        Task { @MainActor in
            guard !reported, viewIfLoaded?.window != nil else { return }
            reported = true
            camera.stop()
            onValue?(value)
        }
    }
}

// The controller configures inputs, outputs and preview on the main actor before
// enqueuing start. Only the serial lifecycle queue calls startRunning or stopRunning.
private final class CameraSession: @unchecked Sendable {
    let capture = AVCaptureSession()
    private let queue = DispatchQueue(label: "Memolight.QR")

    func start() { queue.async { self.capture.startRunning() } }
    func stop() { queue.async { self.capture.stopRunning() } }
}
#endif
