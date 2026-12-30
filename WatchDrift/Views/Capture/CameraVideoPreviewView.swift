import SwiftUI
import AVFoundation

/// 将 AVCaptureSession 渲染到 SwiftUI 视图层，支持点击表盘位置对焦与防反光测光
struct CameraVideoPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    var onTapFocusPoint: ((CGPoint) -> Void)?

    func makeUIView(context: Context) -> PreviewContainerUIView {
        let view = PreviewContainerUIView()
        view.backgroundColor = .black
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.onTapDevicePoint = onTapFocusPoint
        return view
    }

    func updateUIView(_ uiView: PreviewContainerUIView, context: Context) {
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
        uiView.onTapDevicePoint = onTapFocusPoint
    }

    final class PreviewContainerUIView: UIView {
        override class var layerClass: AnyClass {
            AVCaptureVideoPreviewLayer.self
        }

        var previewLayer: AVCaptureVideoPreviewLayer {
            layer as! AVCaptureVideoPreviewLayer
        }

        var onTapDevicePoint: ((CGPoint) -> Void)?
        private let focusRing = UIView(frame: CGRect(x: 0, y: 0, width: 68, height: 68))

        override init(frame: CGRect) {
            super.init(frame: frame)
            setupFocusGesture()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            setupFocusGesture()
        }

        private func setupFocusGesture() {
            focusRing.layer.borderColor = UIColor(red: 0.85, green: 0.70, blue: 0.36, alpha: 0.95).cgColor
            focusRing.layer.borderWidth = 1.8
            focusRing.layer.cornerRadius = 34
            focusRing.alpha = 0
            focusRing.isUserInteractionEnabled = false
            addSubview(focusRing)

            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            addGestureRecognizer(tap)
        }

        @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
            let pointInView = gesture.location(in: self)
            let devicePoint = previewLayer.captureDevicePointConverted(fromLayerPoint: pointInView)
            onTapDevicePoint?(devicePoint)

            focusRing.center = pointInView
            focusRing.transform = CGAffineTransform(scaleX: 1.35, y: 1.35)
            focusRing.alpha = 1.0
            UIView.animate(withDuration: 0.25, animations: {
                self.focusRing.transform = .identity
            }) { _ in
                UIView.animate(withDuration: 0.35, delay: 0.45) {
                    self.focusRing.alpha = 0
                }
            }
        }
    }
}
