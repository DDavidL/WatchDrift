@preconcurrency import AVFoundation
import UIKit
import Observation

/// 相机抓拍输出数据包：包含光学曝光瞬间的原子钟精确时间与正向矫正高清图
struct CapturedWatchPhoto: Identifiable, Sendable {
    let id = UUID()
    let uprightImage: UIImage
    let capturedAtAtomic: Date
    let clockOffsetSeconds: Double
    let isNTPSynced: Bool
    /// 模拟器虚拟表盘预设读数（真机拍摄为 nil）
    let simulatedDialTime: DialTime?
}

/// 机械表微距取景相机控制器（AVFoundation）
/// 特性：在 `willCapturePhotoFor` 光学快门开启瞬间锁定 NTP 原子钟时间，支持 1x/2x 远摄微距切换、点击对焦测光与模拟器虚拟表盘模式
@Observable
@MainActor
final class WatchCameraManager {
    enum CameraStatus: Equatable {
        case unconfigured
        case running
        case simulatorMode
        case permissionDenied
        case unavailable(String)
    }

    private(set) var status: CameraStatus = .unconfigured
    private(set) var isCapturing = false
    private(set) var zoomFactor: CGFloat = 1.0
    private(set) var isTorchOn = false

    let captureSession = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.watchdrift.camera.session")
    private let photoOutput = AVCapturePhotoOutput()
    private var videoDevice: AVCaptureDevice?
    private var activePhotoDelegate: PhotoCaptureDelegateProxy?

    func start() async {
        #if targetEnvironment(simulator)
        status = .simulatorMode
        return
        #else
        let auth = AVCaptureDevice.authorizationStatus(for: .video)
        switch auth {
        case .authorized:
            await configureAndStartSession()
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            if granted {
                await configureAndStartSession()
            } else {
                status = .permissionDenied
            }
        default:
            status = .permissionDenied
        }
        #endif
    }

    func stop() {
        let session = captureSession
        if isTorchOn {
            toggleTorch(forceOff: true)
        }
        sessionQueue.async {
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    private func configureAndStartSession() async {
        if status == .running {
            let session = captureSession
            sessionQueue.async {
                if !session.isRunning {
                    session.startRunning()
                }
            }
            return
        }

        // 优先选用支持自动微距/多摄融合的后置广角或三摄系统
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [
                .builtInTripleCamera,
                .builtInDualWideCamera,
                .builtInDualCamera,
                .builtInWideAngleCamera
            ],
            mediaType: .video,
            position: .back
        )

        guard let device = discovery.devices.first ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            status = .simulatorMode
            return
        }

        self.videoDevice = device
        let session = self.captureSession
        let output = self.photoOutput

        let configured: Bool = await withCheckedContinuation { continuation in
            sessionQueue.async {
                session.beginConfiguration()
                session.sessionPreset = .photo

                session.inputs.forEach { session.removeInput($0) }
                session.outputs.forEach { session.removeOutput($0) }

                do {
                    let input = try AVCaptureDeviceInput(device: device)
                    if session.canAddInput(input) {
                        session.addInput(input)
                    } else {
                        session.commitConfiguration()
                        continuation.resume(returning: false)
                        return
                    }
                } catch {
                    session.commitConfiguration()
                    continuation.resume(returning: false)
                    return
                }

                if session.canAddOutput(output) {
                    session.addOutput(output)
                } else {
                    session.commitConfiguration()
                    continuation.resume(returning: false)
                    return
                }

                session.commitConfiguration()
                session.startRunning()
                continuation.resume(returning: true)
            }
        }

        status = configured ? .running : .unavailable("相机初始化失败")
    }

    /// 切换 1x / 2x 焦段（2x 拍摄机械表盘可避免手机阴影遮挡蓝宝石表镜）
    func setZoom(_ factor: CGFloat) {
        guard let device = videoDevice else {
            zoomFactor = factor
            return
        }
        let clamped = min(max(factor, 1.0), min(device.activeFormat.videoMaxZoomFactor, 4.0))
        do {
            try device.lockForConfiguration()
            device.videoZoomFactor = clamped
            device.unlockForConfiguration()
            zoomFactor = clamped
        } catch {
            // 忽略硬件锁定瞬时异常
        }
    }

    /// 点击表盘区域对焦与防反光测光（归一化设备坐标 0~1）
    func focusAndExpose(at devicePoint: CGPoint) {
        guard let device = videoDevice else { return }
        do {
            try device.lockForConfiguration()
            if device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.autoFocus) {
                device.focusPointOfInterest = devicePoint
                device.focusMode = .autoFocus
            }
            if device.isExposurePointOfInterestSupported && device.isExposureModeSupported(.autoExpose) {
                device.exposurePointOfInterest = devicePoint
                device.exposureMode = .autoExpose
            }
            device.unlockForConfiguration()
        } catch {
            // 忽略不支持独立测光点的镜头错误
        }
    }

    func toggleTorch(forceOff: Bool = false) {
        guard let device = videoDevice, device.hasTorch else { return }
        do {
            try device.lockForConfiguration()
            if forceOff || device.torchMode == .on {
                device.torchMode = .off
                isTorchOn = false
            } else {
                try device.setTorchModeOn(level: 0.4)
                isTorchOn = true
            }
            device.unlockForConfiguration()
        } catch {
            // 忽略手电筒异常
        }
    }

    /// 触发拍照并锁定快门原子钟时间
    func captureWatchPhoto(simulatedDriftOffset: Double = 2.5) async -> CapturedWatchPhoto? {
        guard !isCapturing else { return nil }
        isCapturing = true
        defer { isCapturing = false }

        let ntp = NTPClockService.shared
        let initialSnapshot = (date: ntp.now(), offset: ntp.clockOffsetSeconds, synced: ntp.isSynced)

        if status == .simulatorMode {
            let dial = DialTime(from: initialSnapshot.date).adding(seconds: simulatedDriftOffset)
            let img = Self.renderSyntheticExplorerDial(dialTime: dial)
            return CapturedWatchPhoto(
                uprightImage: img,
                capturedAtAtomic: initialSnapshot.date,
                clockOffsetSeconds: initialSnapshot.offset,
                isNTPSynced: initialSnapshot.synced,
                simulatedDialTime: dial
            )
        }

        return await withCheckedContinuation { continuation in
            let proxy = PhotoCaptureDelegateProxy(fallbackTimestamp: initialSnapshot) { [weak self] result in
                Task { @MainActor in
                    self?.activePhotoDelegate = nil
                    continuation.resume(returning: result)
                }
            }
            self.activePhotoDelegate = proxy
            let settings = AVCapturePhotoSettings()
            self.photoOutput.capturePhoto(with: settings, delegate: proxy)
        }
    }
}

// MARK: - 独立 NSObject 快门代理（避免 @Observable 与 NSObject 混用并在光学快门开启瞬间锁定 NTP 时间）

private final class PhotoCaptureDelegateProxy: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    private var exposureTimestamp: (date: Date, offset: Double, synced: Bool)
    private let onFinished: @Sendable (CapturedWatchPhoto?) -> Void
    private var didFinish = false

    init(
        fallbackTimestamp: (date: Date, offset: Double, synced: Bool),
        onFinished: @escaping @Sendable (CapturedWatchPhoto?) -> Void
    ) {
        self.exposureTimestamp = fallbackTimestamp
        self.onFinished = onFinished
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings
    ) {
        Task { @MainActor in
            let ntp = NTPClockService.shared
            self.exposureTimestamp = (
                date: ntp.now(),
                offset: ntp.clockOffsetSeconds,
                synced: ntp.isSynced
            )
        }
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        guard !didFinish else { return }
        didFinish = true

        guard error == nil,
              let data = photo.fileDataRepresentation(),
              let rawImage = UIImage(data: data) else {
            onFinished(nil)
            return
        }

        let ts = self.exposureTimestamp
        let upright = PhotoStorageService.normalizeOrientation(rawImage, maxPixelDimension: 2200)
        let captured = CapturedWatchPhoto(
            uprightImage: upright,
            capturedAtAtomic: ts.date,
            clockOffsetSeconds: ts.offset,
            isNTPSynced: ts.synced,
            simulatedDialTime: nil
        )
        onFinished(captured)
    }
}

// MARK: - Xcode 模拟器高仿真机械表盘渲染器（支持无真机完整联调测试）

extension WatchCameraManager {
    static func renderSyntheticExplorerDial(dialTime: DialTime) -> UIImage {
        let size = CGSize(width: 1080, height: 1440)
        let renderer = UIGraphicsImageRenderer(size: size)

        return renderer.image { ctx in
            let cg = ctx.cgContext

            // 深色木纹/皮革表托背景
            let bgColors = [
                UIColor(red: 0.08, green: 0.09, blue: 0.12, alpha: 1).cgColor,
                UIColor(red: 0.04, green: 0.05, blue: 0.07, alpha: 1).cgColor
            ] as CFArray
            if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: bgColors, locations: [0, 1]) {
                cg.drawRadialGradient(
                    grad,
                    startCenter: CGPoint(x: size.width / 2, y: size.height * 0.48),
                    startRadius: 40,
                    endCenter: CGPoint(x: size.width / 2, y: size.height * 0.48),
                    endRadius: 820,
                    options: []
                )
            }

            let center = CGPoint(x: size.width / 2, y: size.height * 0.48)
            let bezelRadius: CGFloat = 370
            let dialRadius: CGFloat = 305

            // 不锈钢拉丝固定 24h 表圈
            cg.saveGState()
            UIColor(red: 0.72, green: 0.74, blue: 0.78, alpha: 1).setFill()
            cg.fillEllipse(in: CGRect(x: center.x - bezelRadius, y: center.y - bezelRadius, width: bezelRadius * 2, height: bezelRadius * 2))
            UIColor(red: 0.48, green: 0.50, blue: 0.55, alpha: 1).setStroke()
            cg.setLineWidth(6)
            cg.strokeEllipse(in: CGRect(x: center.x - bezelRadius, y: center.y - bezelRadius, width: bezelRadius * 2, height: bezelRadius * 2))
            cg.restoreGState()

            // 极地白表盘（Explorer II Polar White 风格）
            UIColor(red: 0.96, green: 0.96, blue: 0.95, alpha: 1).setFill()
            cg.fillEllipse(in: CGRect(x: center.x - dialRadius, y: center.y - dialRadius, width: dialRadius * 2, height: dialRadius * 2))
            UIColor(red: 0.12, green: 0.12, blue: 0.14, alpha: 1).setStroke()
            cg.setLineWidth(4)
            cg.strokeEllipse(in: CGRect(x: center.x - dialRadius, y: center.y - dialRadius, width: dialRadius * 2, height: dialRadius * 2))

            // 60 格分钟/秒钟刻度与 12 小时夜光时标
            for tick in 0..<60 {
                let angle = CGFloat(tick) * (.pi / 30.0) - (.pi / 2.0)
                let isMajor = tick % 5 == 0
                let outer = dialRadius - 12
                let inner = isMajor ? (dialRadius - 34) : (dialRadius - 24)
                cg.setLineWidth(isMajor ? 4.0 : 2.0)
                UIColor.black.setStroke()
                cg.move(to: CGPoint(x: center.x + cos(angle) * inner, y: center.y + sin(angle) * inner))
                cg.addLine(to: CGPoint(x: center.x + cos(angle) * outer, y: center.y + sin(angle) * outer))
                cg.strokePath()

                if isMajor && tick != 15 {
                    let markerCenter = CGPoint(
                        x: center.x + cos(angle) * (dialRadius - 58),
                        y: center.y + sin(angle) * (dialRadius - 58)
                    )
                    UIColor(red: 0.88, green: 0.95, blue: 0.92, alpha: 1).setFill()
                    UIColor.black.setStroke()
                    cg.setLineWidth(3.5)
                    let r: CGFloat = tick == 0 ? 18 : 14
                    let rect = CGRect(x: markerCenter.x - r, y: markerCenter.y - r, width: r * 2, height: r * 2)
                    cg.fillEllipse(in: rect)
                    cg.strokeEllipse(in: rect)
                }
            }

            // 表盘铭文（支持本地 Apple Vision OCR 自动识别为 劳力士 探险家型 II）
            let pStyle = NSMutableParagraphStyle()
            pStyle.alignment = .center

            let brandAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 30, weight: .bold),
                .foregroundColor: UIColor.black,
                .paragraphStyle: pStyle
            ]
            let subAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 20, weight: .semibold),
                .foregroundColor: UIColor(red: 0.90, green: 0.36, blue: 0.08, alpha: 1),
                .paragraphStyle: pStyle
            ]
            ("ROLEX" as NSString).draw(in: CGRect(x: center.x - 140, y: center.y - 165, width: 280, height: 38), withAttributes: brandAttrs)
            ("EXPLORER II" as NSString).draw(in: CGRect(x: center.x - 160, y: center.y - 126, width: 320, height: 30), withAttributes: subAttrs)

            // 橙色 24 小时 GMT 副针
            let gmtAngle = CGFloat(Double(dialTime.hour12 + 12) / 24.0) * 2.0 * .pi - (.pi / 2.0)
            cg.setStrokeColor(UIColor(red: 0.93, green: 0.38, blue: 0.08, alpha: 1).cgColor)
            cg.setLineWidth(7)
            cg.move(to: center)
            cg.addLine(to: CGPoint(x: center.x + cos(gmtAngle) * 225, y: center.y + sin(gmtAngle) * 225))
            cg.strokePath()

            // 时针、分针、秒针精确角度
            let secFraction = dialTime.second / 60.0
            let minFraction = (Double(dialTime.minute) + secFraction) / 60.0
            let hourFraction = (Double(dialTime.hour12) + minFraction) / 12.0

            let hourAngle = CGFloat(hourFraction * 2.0 * .pi - (.pi / 2.0))
            let minAngle = CGFloat(minFraction * 2.0 * .pi - (.pi / 2.0))
            let secAngle = CGFloat(secFraction * 2.0 * .pi - (.pi / 2.0))

            // 时针
            cg.setLineCap(.round)
            cg.setStrokeColor(UIColor.black.cgColor)
            cg.setLineWidth(16)
            cg.move(to: CGPoint(x: center.x - cos(hourAngle) * 24, y: center.y - sin(hourAngle) * 24))
            cg.addLine(to: CGPoint(x: center.x + cos(hourAngle) * 165, y: center.y + sin(hourAngle) * 165))
            cg.strokePath()

            // 分针
            cg.setLineWidth(12)
            cg.move(to: CGPoint(x: center.x - cos(minAngle) * 28, y: center.y - sin(minAngle) * 28))
            cg.addLine(to: CGPoint(x: center.x + cos(minAngle) * 248, y: center.y + sin(minAngle) * 248))
            cg.strokePath()

            // 秒针（细长尖端直达外圈秒刻度，方便测试放大微调）
            cg.setStrokeColor(UIColor(red: 0.10, green: 0.10, blue: 0.12, alpha: 1).cgColor)
            cg.setLineWidth(4)
            cg.move(to: CGPoint(x: center.x - cos(secAngle) * 58, y: center.y - sin(secAngle) * 58))
            cg.addLine(to: CGPoint(x: center.x + cos(secAngle) * 276, y: center.y + sin(secAngle) * 276))
            cg.strokePath()

            // 中轴帽
            UIColor.darkGray.setFill()
            cg.fillEllipse(in: CGRect(x: center.x - 12, y: center.y - 12, width: 24, height: 24))
        }
    }
}
