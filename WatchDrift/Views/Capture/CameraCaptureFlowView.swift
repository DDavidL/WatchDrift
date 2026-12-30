import SwiftUI
import SwiftData
import UIKit

/// 触发拍照的意图：创建全新记录起点，或在已有记录上追加照片计算误差
enum CaptureIntent: Identifiable {
    case newSession(preselectedArchive: WatchArchive? = nil)
    case appendToSession(TrackingSession)

    var id: String {
        switch self {
        case .newSession(let archive):
            return "new-\(archive?.id.uuidString ?? "blank")"
        case .appendToSession(let session):
            return "append-\(session.id.uuidString)"
        }
    }
}

/// 拍照 + AI 表款/读时识别 + 定格放大微调 + 超 10 天新建建议的一体化全屏工作流
struct CameraCaptureFlowView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(NTPClockService.self) private var ntpClock

    let intent: CaptureIntent
    var onSavedSession: ((TrackingSession) -> Void)? = nil

    @State private var cameraManager = WatchCameraManager()
    @State private var capturedPhoto: CapturedWatchPhoto?

    /// 仅在 Xcode 模拟器下提供的虚拟时间推进与走时偏移测试参数
    @State private var simulatorDayJump: Double = 0.0
    @State private var simulatorSimulatedRatePerDay: Double = 2.2

    var body: some View {
        NavigationStack {
            Group {
                if let captured = capturedPhoto {
                    CaptureReviewView(
                        intent: intent,
                        capturedPhoto: captured,
                        onRetake: {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                capturedPhoto = nil
                            }
                        },
                        onComplete: { savedSession in
                            onSavedSession?(savedSession)
                            dismiss()
                        }
                    )
                } else {
                    cameraViewfinder
                }
            }
            .background(HorologyTheme.background.ignoresSafeArea())
        }
        .task {
            await ntpClock.synchronizeIfNeeded()
            await cameraManager.start()
        }
        .onDisappear {
            cameraManager.stop()
        }
    }

    // MARK: - 第一步：相机取景器

    private var cameraViewfinder: some View {
        ZStack {
            switch cameraManager.status {
            case .running:
                CameraVideoPreviewView(session: cameraManager.captureSession) { focusPoint in
                    cameraManager.focusAndExpose(at: focusPoint)
                }
                .ignoresSafeArea()

            case .simulatorMode:
                simulatorPreviewCanvas
                    .ignoresSafeArea()

            case .permissionDenied:
                permissionDeniedView

            case .unconfigured:
                ProgressView("正在启动高清微距取景...")
                    .tint(HorologyTheme.champagneGold)

            case .unavailable(let reason):
                ContentUnavailableView("无法访问相机", systemImage: "camera.metering.unknown", description: Text(reason))
            }

            // 表盘圆形对准取景框与防反光引导
            if cameraManager.status == .running || cameraManager.status == .simulatorMode {
                dialFramingOverlay
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    private var dialFramingOverlay: some View {
        GeometryReader { geo in
            let ringDiameter = min(geo.size.width * 0.76, 320.0)

            VStack(spacing: 0) {
                // 顶部栏：关闭 + 实时原子钟 + 补光灯
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(.ultraThinMaterial, in: Circle())
                    }

                    Spacer()

                    AtomicClockBadge()

                    Spacer()

                    Button {
                        cameraManager.toggleTorch()
                    } label: {
                        Image(systemName: cameraManager.isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(cameraManager.isTorchOn ? HorologyTheme.champagneGold : .white)
                            .frame(width: 38, height: 38)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .opacity(cameraManager.status == .running ? 1 : 0.35)
                    .disabled(cameraManager.status != .running)
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)

                // 当前模式横幅提示
                intentHeaderPill
                    .padding(.top, 12)

                Spacer()

                // 圆形表盘对准环
                ZStack {
                    Circle()
                        .strokeBorder(
                            HorologyTheme.champagneGold.opacity(0.82),
                            style: StrokeStyle(lineWidth: 2.2, dash: [10, 6])
                        )
                        .frame(width: ringDiameter, height: ringDiameter)

                    // 12 / 3 / 6 / 9 十字准星刻度线
                    ForEach([0.0, 90.0, 180.0, 270.0], id: \.self) { deg in
                        Rectangle()
                            .fill(HorologyTheme.champagneGold)
                            .frame(width: 2, height: 14)
                            .offset(y: -ringDiameter / 2.0 + 7)
                            .rotationEffect(.degrees(deg))
                    }
                }
                .allowsHitTesting(false)

                Text("将机械表盘置于圆环内，略微倾斜避开玻璃反光")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.88))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.48), in: Capsule())
                    .padding(.top, 14)

                Spacer()

                if cameraManager.status == .simulatorMode {
                    simulatorDebugControls
                        .padding(.horizontal, 18)
                        .padding(.bottom, 10)
                }

                // 焦段切换 (1x / 2x 微距推荐)
                if cameraManager.status == .running {
                    HStack(spacing: 14) {
                        zoomPillButton(factor: 1.0, label: "1x")
                        zoomPillButton(factor: 2.0, label: "2x 微距推荐")
                    }
                    .padding(.bottom, 18)
                }

                // 快门按钮
                Button {
                    triggerShutter()
                } label: {
                    ZStack {
                        Circle()
                            .strokeBorder(HorologyTheme.champagneGold, lineWidth: 4)
                            .frame(width: 78, height: 78)

                        Circle()
                            .fill(cameraManager.isCapturing ? HorologyTheme.champagneGold.opacity(0.5) : .white)
                            .frame(width: 64, height: 64)

                        Image(systemName: "camera.aperture")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(.black.opacity(0.75))
                    }
                }
                .disabled(cameraManager.isCapturing)
                .padding(.bottom, 26)
            }
        }
    }

    @ViewBuilder
    private var intentHeaderPill: some View {
        switch intent {
        case .newSession(let archive):
            HStack(spacing: 6) {
                Image(systemName: "flag.checkered")
                Text(archive != nil ? "新建测算起点 · \(archive!.name)" : "拍摄第 1 张表盘 · 记录测算基准起点")
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(HorologyTheme.champagneGold)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(.black.opacity(0.58), in: Capsule())

        case .appendToSession(let session):
            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "gauge.with.dots.needle.67percent")
                    Text("拍摄测差 · \(session.title)（第 \(session.snapshots.count + 1) 次采样）")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(HorologyTheme.lumeGreen)

                if let gapDays = session.daysSinceLatestSnapshot(at: ntpClock.now()),
                   gapDays > DriftCalculator.configuredLongGapThresholdDays {
                    Text(String(format: "距上次拍摄已 %.1f 天，拍完后可一键转为新记录", gapDays))
                        .font(.caption2)
                        .foregroundStyle(HorologyTheme.amberWarning)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func zoomPillButton(factor: CGFloat, label: String) -> some View {
        let isSelected = abs(cameraManager.zoomFactor - factor) < 0.2
        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            cameraManager.setZoom(factor)
        } label: {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isSelected ? .black : .white)
                .padding(.horizontal, 13)
                .padding(.vertical, 6)
                .background(
                    Capsule().fill(isSelected ? HorologyTheme.champagneGold : Color.black.opacity(0.52))
                )
        }
    }

    private var simulatorPreviewCanvas: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let simulatedDate = effectiveSimulatorCaptureDate()
            let dial = simulatedDialReading(at: simulatedDate)
            let img = WatchCameraManager.renderSyntheticExplorerDial(dialTime: dial)
            Image(uiImage: img)
                .resizable()
                .scaledToFill()
                .opacity(0.92)
        }
    }

    /// 模拟器测试辅助面板：方便在无真机的 Mac Xcode Simulator 上一键验证隔日测差与 >10 天提醒
    private var simulatorDebugControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("模拟器虚拟表盘（真机自动启用光学相机）", systemImage: "sparkles")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(HorologyTheme.champagneGold)
                Spacer()
                Text(String(format: "模拟日差 %+.1fs/d", simulatorSimulatedRatePerDay))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if case .appendToSession = intent {
                HStack(spacing: 8) {
                    Text("测试跨度:")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    ForEach([0.0, 1.0, 3.0, 12.0], id: \.self) { days in
                        Button {
                            simulatorDayJump = days
                        } label: {
                            Text(days == 0 ? "当前时刻" : (days > 10 ? "+\(Int(days))天(超10天)" : "+\(Int(days))天"))
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule().fill(simulatorDayJump == days ? HorologyTheme.champagneGold : Color.white.opacity(0.14))
                                )
                                .foregroundStyle(simulatorDayJump == days ? .black : .white)
                        }
                    }
                }
            }
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var permissionDeniedView: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.fill")
                .font(.system(size: 44))
                .foregroundStyle(HorologyTheme.champagneGold)
            Text("需要开启相机权限")
                .font(.title3.weight(.bold))
            Text("请在 iPhone「设置 > 隐私与安全性 > 相机」中允许「时差计」访问相机以拍摄机械表盘。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            HStack(spacing: 14) {
                Button("返回") { dismiss() }
                    .buttonStyle(.bordered)
                Button("前往系统设置") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private func effectiveSimulatorCaptureDate() -> Date {
        if case .appendToSession(let session) = intent,
           simulatorDayJump > 0,
           let latest = session.latestSnapshot {
            return latest.capturedAtAtomic.addingTimeInterval(simulatorDayJump * 86400.0)
        }
        return ntpClock.now()
    }

    private func simulatedDialReading(at targetDate: Date) -> DialTime {
        if case .appendToSession(let session) = intent,
           let baseline = session.baselineSnapshot {
            let elapsed = targetDate.timeIntervalSince(baseline.capturedAtAtomic)
            let drift = (elapsed / 86400.0) * simulatorSimulatedRatePerDay
            return baseline.dialTime.adding(seconds: elapsed + drift)
        }
        return DialTime(from: targetDate).adding(seconds: 3.0)
    }

    private func triggerShutter() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        Task {
            if cameraManager.status == .simulatorMode {
                let simDate = effectiveSimulatorCaptureDate()
                let simDial = simulatedDialReading(at: simDate)
                let img = WatchCameraManager.renderSyntheticExplorerDial(dialTime: simDial)
                let captured = CapturedWatchPhoto(
                    uprightImage: img,
                    capturedAtAtomic: simDate,
                    clockOffsetSeconds: ntpClock.clockOffsetSeconds,
                    isNTPSynced: ntpClock.isSynced,
                    simulatedDialTime: simDial
                )
                withAnimation(.easeInOut(duration: 0.2)) {
                    self.capturedPhoto = captured
                }
            } else if let photo = await cameraManager.captureWatchPhoto() {
                withAnimation(.easeInOut(duration: 0.2)) {
                    self.capturedPhoto = photo
                }
            }
        }
    }
}

// MARK: - 第二步：定格照片放大微调确认与保存页

struct CaptureReviewView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \WatchArchive.createdAt, order: .reverse) private var archives: [WatchArchive]

    let intent: CaptureIntent
    let capturedPhoto: CapturedWatchPhoto
    let onRetake: () -> Void
    let onComplete: (TrackingSession) -> Void

    @State private var watchTitle: String = ""
    @State private var watchSubtitle: String = ""
    @State private var selectedArchive: WatchArchive?
    @State private var dialTime: DialTime
    @State private var cropRect: NormalizedCropRect = .centeredDefault
    @State private var snapshotNote: String = ""

    @State private var isAnalyzingAI = true
    @State private var aiStatusMessage = "正在识别表款型号与表盘指针读数..."
    @State private var userEditedTimeManually = false
    @State private var userEditedTitleManually = false

    @State private var showWheelTimePicker = false
    @State private var showLongGapDialog = false
    @State private var saveErrorMessage: String?

    init(
        intent: CaptureIntent,
        capturedPhoto: CapturedWatchPhoto,
        onRetake: @escaping () -> Void,
        onComplete: @escaping (TrackingSession) -> Void
    ) {
        self.intent = intent
        self.capturedPhoto = capturedPhoto
        self.onRetake = onRetake
        self.onComplete = onComplete

        let initialTime = capturedPhoto.simulatedDialTime ?? DialTime(from: capturedPhoto.capturedAtAtomic)
        _dialTime = State(initialValue: initialTime)

        switch intent {
        case .newSession(let preselected):
            _selectedArchive = State(initialValue: preselected)
            _watchTitle = State(initialValue: preselected?.name ?? "")
            _watchSubtitle = State(initialValue: preselected?.modelReference ?? "")
        case .appendToSession(let session):
            _selectedArchive = State(initialValue: session.watchArchive)
            _watchTitle = State(initialValue: session.title)
            _watchSubtitle = State(initialValue: session.subtitle)
        }
    }

    private var closeupPreviewImage: UIImage {
        PhotoStorageService.cropDialCloseup(
            from: capturedPhoto.uprightImage,
            cropRect: cropRect,
            outputDimension: 360
        )
    }

    private var liveAppendPreview: DriftCalculator.LivePreviewResult? {
        guard case .appendToSession(let session) = intent else { return nil }
        return DriftCalculator.previewAppending(
            to: session.snapshots,
            newCaptureDate: capturedPhoto.capturedAtAtomic,
            newDialTime: dialTime
        )
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                // 1. 高倍可缩放定格照片检视窗
                ZoomableWatchPhotoView(image: capturedPhoto.uprightImage, showCrosshair: false)
                    .frame(height: 295)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(HorologyTheme.hairlineBorder, lineWidth: 1)
                    )

                // 2. AI 识别状态条 + 表盘特写预览缩略图
                aiAndCloseupCard

                // 3. 快门锁定的原子钟时刻对照卡
                atomicTimestampCard

                // 4. 表显时间（时:分:秒）0.5s 精密微调台
                dialTimeFineTuneCard

                // 5. 若为追加拍摄：实时显示即将算出的日差与累计误差（及超 10 天提示）
                if let preview = liveAppendPreview {
                    liveDriftPreviewCard(preview)
                }

                // 6. 表款标题与腕表归档选择（新建记录时可编辑，追加时展示所属记录）
                watchIdentityCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 100)
        }
        .background(HorologyTheme.background)
        .navigationTitle(isAppending ? "核对读数并计算误差" : "核对起始表盘记录")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("重拍") {
                    onRetake()
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            bottomSaveBar
        }
        .sheet(isPresented: $showWheelTimePicker) {
            DialWheelPickerSheet(dialTime: $dialTime) {
                userEditedTimeManually = true
            }
            .presentationDetents([.height(340)])
        }
        .confirmationDialog(
            longGapDialogTitle,
            isPresented: $showLongGapDialog,
            titleVisibility: .visible
        ) {
            Button("以此照片创建新记录测算误差（推荐）") {
                persistAsBrandNewSession(inheritingIdentityFromAppendTarget: true)
            }
            Button("仍继续追加到当前记录") {
                persistAppendingToExistingSession()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("距离上一张表盘照片已超过 \(Int(DriftCalculator.configuredLongGapThresholdDays)) 天。期间机械表若曾停走、上链重调或跨多周期偏差，继续追加会导致日差失真。建议直接将刚才拍摄的这张照片作为新记录起点（无需重拍）。")
        }
        .alert("保存失败", isPresented: Binding(
            get: { saveErrorMessage != nil },
            set: { if !$0 { saveErrorMessage = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(saveErrorMessage ?? "")
        }
        .task {
            await runVisionRecognition()
        }
    }

    private var isAppending: Bool {
        if case .appendToSession = intent { return true }
        return false
    }

    private var longGapDialogTitle: String {
        if let days = liveAppendPreview?.gapDays {
            return String(format: "距上次拍摄已间隔 %.1f 天", days)
        }
        return "距上次拍摄间隔较长"
    }

    // MARK: - 子卡片组件

    private var aiAndCloseupCard: some View {
        HStack(spacing: 14) {
            DialCloseupView(filename: nil, directImage: closeupPreviewImage, size: 70)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    if isAnalyzingAI {
                        ProgressView()
                            .controlSize(.small)
                            .tint(HorologyTheme.champagneGold)
                    } else {
                        Image(systemName: "sparkles")
                            .foregroundStyle(HorologyTheme.champagneGold)
                    }
                    Text(isAnalyzingAI ? "AI 识别中..." : "表盘特写与识别")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(HorologyTheme.champagneGold)
                }

                Text(aiStatusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                // 特写缩放微调快捷按钮
                HStack(spacing: 10) {
                    Button {
                        adjustCropScale(factor: 0.86)
                    } label: {
                        Label("拉近表盘", systemImage: "plus.magnifyingglass")
                            .font(.caption2.weight(.medium))
                    }
                    Button {
                        adjustCropScale(factor: 1.16)
                    } label: {
                        Label("扩大表圈", systemImage: "minus.magnifyingglass")
                            .font(.caption2.weight(.medium))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            Spacer(minLength: 0)
        }
        .padding(13)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(HorologyTheme.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(HorologyTheme.hairlineBorder, lineWidth: 1)
                )
        )
    }

    private var atomicTimestampCard: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Label(
                    capturedPhoto.isNTPSynced ? "快门时刻（网络原子钟已校准）" : "快门时刻（设备本地时钟）",
                    systemImage: capturedPhoto.isNTPSynced ? "antenna.radiowaves.left.and.right" : "clock"
                )
                .font(.caption)
                .foregroundStyle(capturedPhoto.isNTPSynced ? HorologyTheme.lumeGreen : .secondary)

                Text(HorologyTheme.dateTimeFormatter.string(from: capturedPhoto.capturedAtAtomic))
                    .font(.system(.subheadline, design: .monospaced).weight(.medium))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Text(HorologyTheme.formatAtomicTimeWithTenths(capturedPhoto.capturedAtAtomic))
                .font(.system(.title3, design: .monospaced).weight(.bold))
                .monospacedDigit()
                .foregroundStyle(.white)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(HorologyTheme.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(HorologyTheme.hairlineBorder, lineWidth: 1)
                )
        )
    }

    private var dialTimeFineTuneCard: some View {
        VStack(spacing: 12) {
            HStack {
                Label("照片中的表盘指针读数（12小时制）", systemImage: "dial.high.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(HorologyTheme.champagneGold)

                Spacer()

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    userEditedTimeManually = true
                    dialTime = DialTime(from: capturedPhoto.capturedAtAtomic)
                } label: {
                    Text("对齐快门时分秒")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(HorologyTheme.elevatedBackground, in: Capsule())
                }
            }

            // 大号数字读数，点击也可弹出滚轮快选
            Button {
                showWheelTimePicker = true
            } label: {
                HStack(spacing: 8) {
                    Text(dialTime.formatted(alwaysShowTenths: true))
                        .font(.system(size: 36, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.white)

                    Image(systemName: "slider.vertical.3")
                        .font(.subheadline)
                        .foregroundStyle(HorologyTheme.champagneGold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(HorologyTheme.elevatedBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }

            // 秒数精密微调按钮行
            HStack(spacing: 7) {
                fineStepButton(label: "-5s", delta: -5.0)
                fineStepButton(label: "-1s", delta: -1.0)
                fineStepButton(label: "-0.5s", delta: -0.5, prominent: true)
                fineStepButton(label: "+0.5s", delta: 0.5, prominent: true)
                fineStepButton(label: "+1s", delta: 1.0)
                fineStepButton(label: "+5s", delta: 5.0)
            }

            // 分钟与小时快捷调整（应对腕表未对准当前时区或快慢超过数分钟的情况）
            HStack(spacing: 10) {
                fineStepButton(label: "-1 分", delta: -60.0)
                fineStepButton(label: "+1 分", delta: 60.0)
                fineStepButton(label: "-1 时", delta: -3600.0)
                fineStepButton(label: "+1 时", delta: 3600.0)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(HorologyTheme.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(HorologyTheme.subtleGoldBorder, lineWidth: 1)
                )
        )
    }

    private func fineStepButton(label: String, delta: Double, prominent: Bool = false) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            userEditedTimeManually = true
            dialTime = dialTime.adding(seconds: delta)
        } label: {
            Text(label)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(prominent ? HorologyTheme.champagneGold.opacity(0.22) : HorologyTheme.elevatedBackground)
                )
                .foregroundStyle(prominent ? HorologyTheme.champagneGold : .white)
        }
    }

    private func liveDriftPreviewCard(_ preview: DriftCalculator.LivePreviewResult) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("本次走时误差实时解算预览", systemImage: "waveform.path.ecg")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(preview.grade.tintColor)

                Spacer()

                Text(preview.grade.badgeTitle)
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(preview.grade.tintColor.opacity(0.18), in: Capsule())
                    .foregroundStyle(preview.grade.tintColor)
            }

            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("平均日差")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(HorologyTheme.formatDailyRate(preview.overallDailyRate))
                        .font(.system(.title2, design: .monospaced).weight(.bold))
                        .foregroundStyle(preview.grade.tintColor)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 2) {
                    Text("累计总误差（历时 \(HorologyTheme.formatDuration(seconds: preview.totalElapsedSeconds))）")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(HorologyTheme.formatDriftSeconds(preview.cumulativeDriftSeconds))
                        .font(.system(.headline, design: .monospaced).weight(.semibold))
                        .foregroundStyle(.white)
                }
            }

            if preview.isLongGap {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(HorologyTheme.amberWarning)
                    Text(String(format: "距上一张照片已间隔 %.1f 天（超过 %.0f 天）。点击下方保存时，系统将支持一键将此照片转为全新记录的起点。", preview.gapDays, DriftCalculator.configuredLongGapThresholdDays))
                        .font(.caption)
                        .foregroundStyle(HorologyTheme.amberWarning)
                }
                .padding(10)
                .background(HorologyTheme.amberWarning.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            } else if preview.isShortInterval {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                    Text("当前距起点不足 30 分钟，短期折算日差波动较大，建议隔日再拍获取稳定日差。")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(HorologyTheme.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(preview.isLongGap ? HorologyTheme.amberWarning.opacity(0.55) : preview.grade.tintColor.opacity(0.35), lineWidth: 1)
                )
        )
    }

    private var watchIdentityCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(isAppending ? "所属腕表记录" : "腕表信息与归档（自动以识别表款作为标题）", systemImage: "tag.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(HorologyTheme.champagneGold)

            if isAppending {
                HStack {
                    Text(watchTitle)
                        .font(.headline)
                    Spacer()
                    if let archive = selectedArchive {
                        Text("已归档于表盒：\(archive.name)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                TextField("腕表标题（例如：劳力士 探险家型 II）", text: $watchTitle)
                    .textFieldStyle(.plain)
                    .font(.body.weight(.semibold))
                    .padding(11)
                    .background(HorologyTheme.elevatedBackground, in: RoundedRectangle(cornerRadius: 10))
                    .onChange(of: watchTitle) { _, _ in
                        // 用户手动输入时保留编辑权
                    }

                if !archives.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            Text("表盒快选:")
                                .font(.caption2)
                                .foregroundStyle(.secondary)

                            ForEach(archives) { archive in
                                let isChosen = selectedArchive?.id == archive.id
                                Button {
                                    userEditedTitleManually = true
                                    selectedArchive = archive
                                    watchTitle = archive.name
                                    watchSubtitle = archive.modelReference
                                } label: {
                                    Text(archive.name)
                                        .font(.caption.weight(.medium))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(
                                            Capsule().fill(isChosen ? HorologyTheme.champagneGold : HorologyTheme.elevatedBackground)
                                        )
                                        .foregroundStyle(isChosen ? .black : .white)
                                }
                            }
                        }
                    }
                }
            }

            TextField("采样备注（选填，如：满链、表盘朝上平放）", text: $snapshotNote)
                .textFieldStyle(.plain)
                .font(.footnote)
                .padding(10)
                .background(HorologyTheme.elevatedBackground, in: RoundedRectangle(cornerRadius: 10))
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(HorologyTheme.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(HorologyTheme.hairlineBorder, lineWidth: 1)
                )
        )
    }

    private var bottomSaveBar: some View {
        VStack(spacing: 0) {
            Divider().overlay(HorologyTheme.hairlineBorder)
            Button {
                handlePrimarySaveTap()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isAppending ? "checkmark.seal.fill" : "plus.circle.fill")
                    Text(primarySaveButtonTitle)
                        .font(.headline.weight(.bold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .background(HorologyTheme.champagneGold, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .foregroundStyle(.black)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
        }
    }

    private var primarySaveButtonTitle: String {
        if let preview = liveAppendPreview, preview.isLongGap {
            return "间隔超 \(Int(DriftCalculator.configuredLongGapThresholdDays)) 天 · 选择保存方式"
        }
        return isAppending ? "保存本次采样并更新误差" : "保存起始记录"
    }

    // MARK: - 业务逻辑

    private func adjustCropScale(factor: Double) {
        let cx = cropRect.x + cropRect.width / 2.0
        let cy = cropRect.y + cropRect.height / 2.0
        let nw = cropRect.width * factor
        let nh = cropRect.height * factor
        cropRect = NormalizedCropRect(
            x: cx - nw / 2.0,
            y: cy - nh / 2.0,
            width: nw,
            height: nh
        ).clamped()
    }

    private func runVisionRecognition() async {
        isAnalyzingAI = true
        let result = await GeminiWatchVisionService.analyzeWatchPhoto(
            uprightImage: capturedPhoto.uprightImage,
            referenceCaptureDate: capturedPhoto.capturedAtAtomic
        )
        isAnalyzingAI = false
        aiStatusMessage = result.statusMessage

        if let rect = result.suggestedCropRect {
            withAnimation(.easeInOut(duration: 0.25)) {
                cropRect = rect
            }
        }

        if let aiTime = result.recognizedDialTime,
           !userEditedTimeManually,
           capturedPhoto.simulatedDialTime == nil {
            dialTime = aiTime
        }

        if !isAppending,
           !userEditedTitleManually,
           watchTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let aiTitle = result.watchTitle {
            watchTitle = aiTitle
            watchSubtitle = result.modelReference ?? result.brand ?? ""
            // 自动匹配表盒中同名归档
            if let existing = archives.first(where: { $0.name.caseInsensitiveCompare(aiTitle) == .orderedSame }) {
                selectedArchive = existing
            }
        }
    }

    private func handlePrimarySaveTap() {
        if let preview = liveAppendPreview, preview.isLongGap {
            showLongGapDialog = true
            return
        }
        if isAppending {
            persistAppendingToExistingSession()
        } else {
            persistAsBrandNewSession(inheritingIdentityFromAppendTarget: false)
        }
    }

    private func persistAsBrandNewSession(inheritingIdentityFromAppendTarget: Bool) {
        do {
            let files = try PhotoStorageService.shared.savePhotoPair(
                uprightFullImage: capturedPhoto.uprightImage,
                cropRect: cropRect
            )

            let resolvedTitle: String = {
                let trimmed = watchTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
                return "机械表测算 \(HorologyTheme.shortDateFormatter.string(from: capturedPhoto.capturedAtAtomic))"
            }()

            let archive = resolveOrCreateArchive(
                title: resolvedTitle,
                subtitle: watchSubtitle,
                closeupFilename: files.closeupFilename
            )

            let newSession = TrackingSession(
                title: resolvedTitle,
                subtitle: watchSubtitle,
                createdAt: capturedPhoto.capturedAtAtomic,
                updatedAt: capturedPhoto.capturedAtAtomic,
                notes: inheritingIdentityFromAppendTarget ? "因距上轮记录间隔较长，新建本轮测算起点" : "",
                watchArchive: archive
            )
            modelContext.insert(newSession)

            let snapshot = WatchSnapshot(
                capturedAtAtomic: capturedPhoto.capturedAtAtomic,
                deviceClockOffsetSeconds: capturedPhoto.clockOffsetSeconds,
                isNTPSynced: capturedPhoto.isNTPSynced,
                dialTime: dialTime,
                fullPhotoFilename: files.fullFilename,
                closeupPhotoFilename: files.closeupFilename,
                cropRect: cropRect,
                aiNote: aiStatusMessage,
                userNote: snapshotNote.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            snapshot.session = newSession
            newSession.snapshots.append(snapshot)
            modelContext.insert(snapshot)

            try modelContext.save()
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            onComplete(newSession)
        } catch {
            saveErrorMessage = error.localizedDescription
        }
    }

    private func persistAppendingToExistingSession() {
        guard case .appendToSession(let session) = intent else { return }
        do {
            let files = try PhotoStorageService.shared.savePhotoPair(
                uprightFullImage: capturedPhoto.uprightImage,
                cropRect: cropRect
            )

            let snapshot = WatchSnapshot(
                capturedAtAtomic: capturedPhoto.capturedAtAtomic,
                deviceClockOffsetSeconds: capturedPhoto.clockOffsetSeconds,
                isNTPSynced: capturedPhoto.isNTPSynced,
                dialTime: dialTime,
                fullPhotoFilename: files.fullFilename,
                closeupPhotoFilename: files.closeupFilename,
                cropRect: cropRect,
                aiNote: aiStatusMessage,
                userNote: snapshotNote.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            snapshot.session = session
            session.snapshots.append(snapshot)
            session.updatedAt = max(session.updatedAt, capturedPhoto.capturedAtAtomic)
            session.watchArchive?.coverCloseupFilename = files.closeupFilename
            modelContext.insert(snapshot)

            try modelContext.save()
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            onComplete(session)
        } catch {
            saveErrorMessage = error.localizedDescription
        }
    }

    private func resolveOrCreateArchive(
        title: String,
        subtitle: String,
        closeupFilename: String
    ) -> WatchArchive {
        if let chosen = selectedArchive,
           chosen.name.caseInsensitiveCompare(title) == .orderedSame {
            chosen.coverCloseupFilename = closeupFilename
            return chosen
        }
        if let matched = archives.first(where: { $0.name.caseInsensitiveCompare(title) == .orderedSame }) {
            matched.coverCloseupFilename = closeupFilename
            return matched
        }
        let created = WatchArchive(
            name: title,
            brand: "",
            modelReference: subtitle,
            coverCloseupFilename: closeupFilename
        )
        modelContext.insert(created)
        return created
    }
}

// MARK: - 滚轮快捷选择时分秒弹窗

struct DialWheelPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var dialTime: DialTime
    var onEdited: () -> Void

    @State private var selectedHour: Int = 12
    @State private var selectedMinute: Int = 0
    @State private var selectedWholeSecond: Int = 0
    @State private var isHalfSecond: Bool = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                HStack(spacing: 0) {
                    Picker("时", selection: $selectedHour) {
                        ForEach(1...12, id: \.self) { h in
                            Text(String(format: "%02d 时", h)).tag(h)
                        }
                    }
                    .pickerStyle(.wheel)

                    Picker("分", selection: $selectedMinute) {
                        ForEach(0..<60, id: \.self) { m in
                            Text(String(format: "%02d 分", m)).tag(m)
                        }
                    }
                    .pickerStyle(.wheel)

                    Picker("秒", selection: $selectedWholeSecond) {
                        ForEach(0..<60, id: \.self) { s in
                            Text(String(format: "%02d 秒", s)).tag(s)
                        }
                    }
                    .pickerStyle(.wheel)
                }
                .frame(height: 185)

                Toggle("追加 +0.5 秒（秒针位于两格刻度正中间）", isOn: $isHalfSecond)
                    .font(.footnote)
                    .padding(.horizontal, 20)
            }
            .navigationTitle("滚轮快选表显时间")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确定") {
                        let sec = Double(selectedWholeSecond) + (isHalfSecond ? 0.5 : 0.0)
                        dialTime = DialTime(hour: selectedHour, minute: selectedMinute, second: sec)
                        onEdited()
                        dismiss()
                    }
                    .fontWeight(.bold)
                }
            }
            .onAppear {
                selectedHour = dialTime.displayHour
                selectedMinute = dialTime.minute
                selectedWholeSecond = Int(dialTime.second.rounded(.down))
                isHalfSecond = abs(dialTime.second - Double(selectedWholeSecond) - 0.5) < 0.1
            }
        }
    }
}
