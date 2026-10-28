import SwiftUI
import AppKit
import AVFoundation
import SimpleRecCore

/// Frames the full camera stream so the visible crop matches the MP4, including off-center crops.
enum PreviewFraming {
    static func transform(source: CGSize, options: RecordingOptions, viewport: CGSize) -> CGAffineTransform {
        let geometry = CropGeometry(source: source, options: options)
        let crop = geometry.crop
        let scale = min(viewport.width / crop.width, viewport.height / crop.height)
        var transform = geometry.sourceTransform
            .concatenating(CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: (viewport.width - crop.width * scale) / 2,
                                            y: (viewport.height - crop.height * scale) / 2))
        if options.mirrorOutput {
            transform = transform.concatenating(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: viewport.width, ty: 0))
        }
        return transform
    }
}

struct NativeCameraPreview: NSViewRepresentable {
    let session: AVCaptureSession
    let sourceSize: CGSize
    let options: RecordingOptions

    func makeNSView(context: Context) -> CameraPreviewSurface { CameraPreviewSurface() }
    func updateNSView(_ view: CameraPreviewSurface, context: Context) {
        view.configure(session: session, source: sourceSize, options: options)
    }
    static func dismantleNSView(_ view: CameraPreviewSurface, coordinator: ()) { view.detach() }
}

final class CameraPreviewSurface: NSView {
    private let cameraLayer = AVCaptureVideoPreviewLayer()
    private var source = CGSize(width: 1920, height: 1080)
    private var options = RecordingOptions()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.black.cgColor
        cameraLayer.videoGravity = .resizeAspect
        cameraLayer.anchorPoint = .zero
        cameraLayer.position = .zero
        layer?.addSublayer(cameraLayer)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    // Let SwiftUI handle the enclosing tile's move and resize gestures.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(session: AVCaptureSession, source: CGSize, options: RecordingOptions) {
        if cameraLayer.session !== session { cameraLayer.session = session }
        if source.width > 0, source.height > 0 { self.source = source }
        self.options = options
        updateFrame()
    }
    override func layout() { super.layout(); updateFrame() }
    private func updateFrame() {
        if let connection = cameraLayer.connection {
            if connection.isVideoRotationAngleSupported(0), connection.videoRotationAngle != 0 { connection.videoRotationAngle = 0 }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                if connection.isVideoMirrored { connection.isVideoMirrored = false }
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cameraLayer.bounds = CGRect(origin: .zero, size: source)
        cameraLayer.position = .zero
        cameraLayer.setAffineTransform(PreviewFraming.transform(source: source, options: options, viewport: bounds.size))
        CATransaction.commit()
    }
    func detach() { cameraLayer.session = nil }
}
