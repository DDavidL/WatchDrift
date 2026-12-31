import SwiftUI
import SwiftData
import Charts

/// 单条走时测算记录详情页：综合误差指标、Swift Charts 走时误差趋势曲线、历次拍摄照片时间轴与读数微调修正
struct SessionDetailView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(NTPClockService.self) private var ntpClock

    @Bindable var session: TrackingSession

    enum ChartMetricMode: String, CaseIterable {
        case cumulativeSeconds = "累计误差 (秒)"
        case segmentRate = "分段日差 (秒/天)"
    }

    @Query(sort: \WatchArchive.createdAt, order: .reverse) private var archives: [WatchArchive]

    @State private var chartMode: ChartMetricMode = .cumulativeSeconds
    @State private var activeCaptureIntent: CaptureIntent?
    @State private var editingTitleSheet = false
    @State private var inspectingSnapshot: WatchSnapshot?
    @State private var editingTimeSnapshot: WatchSnapshot?
    @State private var isReanalyzingWatch = false
    @State private var reanalyzeFeedback: String?

    var body: some View {
        let report = session.driftReport
        let sortedSnaps = session.sortedSnapshots
        let gapDays = session.daysSinceLatestSnapshot(at: ntpClock.now()) ?? 0
        let isLongGap = gapDays > DriftCalculator.configuredLongGapThresholdDays

        ScrollView {
            VStack(spacing: 18) {
                // 1. 顶部表盘特写与核心日差看板
                heroSummaryCard(report: report)

                // 2. 超 10 天间隔提示条（若当前距上次拍摄已超阈值，直接提供一键新建记录捷径）
                if isLongGap {
                    longGapAdviceBanner(gapDays: gapDays)
                }

                // 3. 多次测量走时误差趋势曲线（Swift Charts）
                if let report, report.points.count >= 2 {
                    trendChartCard(report: report)
                }

                // 4. 历次表盘拍摄记录明细列表
                snapshotsTimelineSection(sortedSnapshots: sortedSnaps, report: report)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 100)
        }
        .background(HorologyTheme.background)
        .navigationTitle(session.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    editingTitleSheet = true
                } label: {
                    Label("编辑信息", systemImage: "square.and.pencil")
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            bottomCaptureBar(hasDrift: report != nil)
        }
        .fullScreenCover(item: $activeCaptureIntent) { intent in
            CameraCaptureFlowView(intent: intent)
        }
        .sheet(isPresented: $editingTitleSheet) {
            EditSessionMetadataSheet(session: session)
                .presentationDetents([.medium])
        }
        .sheet(item: $inspectingSnapshot) { snap in
            SnapshotFullPhotoInspectorSheet(snapshot: snap)
        }
        .sheet(item: $editingTimeSnapshot) { snap in
            RetroactiveDialEditSheet(snapshot: snap)
                .presentationDetents([.height(420)])
        }
    }

    // MARK: - 顶部看板卡片

    private func heroSummaryCard(report: SessionDriftReport?) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                DialCloseupView(filename: session.displayCloseupFilename, size: 92)
                    .onTapGesture {
                        inspectingSnapshot = session.latestSnapshot ?? session.baselineSnapshot
                    }

                VStack(alignment: .leading, spacing: 6) {
                    Text(session.title)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)

                    if !session.subtitle.isEmpty {
                        Text(session.subtitle)
                            .font(.caption)
                            .foregroundStyle(HorologyTheme.champagneGold)
                    }

                    Text("起始于 \(HorologyTheme.shortDateFormatter.string(from: session.startDate))")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if let archive = session.watchArchive {
                        Label("已归入表盒：\(archive.name)", systemImage: "archivebox")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }

                    Button {
                        Task {
                            await reanalyzeExistingWatchTitle()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            if isReanalyzingWatch {
                                ProgressView()
                                    .controlSize(.mini)
                                Text("AI 识别表款中...")
                            } else {
                                Image(systemName: "sparkles")
                                Text("AI 重新识别表款")
                            }
                        }
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(HorologyTheme.elevatedBackground, in: Capsule())
                        .foregroundStyle(HorologyTheme.champagneGold)
                    }
                    .disabled(isReanalyzingWatch)
                }

                Spacer(minLength: 0)
            }

            if let reanalyzeFeedback {
                Text(reanalyzeFeedback)
                    .font(.caption2)
                    .foregroundStyle(HorologyTheme.champagneGold)
            }

            if let report {
                Divider().overlay(HorologyTheme.hairlineBorder)

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                    metricTile(
                        title: "平均日差",
                        value: HorologyTheme.formatDailyRate(report.overallDailyRate),
                        highlightColor: report.grade.tintColor
                    )
                    metricTile(
                        title: "累计总误差",
                        value: HorologyTheme.formatDriftSeconds(report.totalDriftSeconds),
                        highlightColor: .white
                    )
                    metricTile(
                        title: "测算总历时",
                        value: HorologyTheme.formatDuration(seconds: report.totalElapsedSeconds),
                        highlightColor: .white
                    )
                    if let reg = report.regressionDailyRate {
                        metricTile(
                            title: "多点回归拟合日差",
                            value: HorologyTheme.formatDailyRate(reg),
                            highlightColor: HorologyTheme.champagneGold
                        )
                    } else if let latestSeg = report.latestSegmentDailyRate {
                        metricTile(
                            title: "最近区间日差",
                            value: HorologyTheme.formatDailyRate(latestSeg),
                            highlightColor: HorologyTheme.champagneGold
                        )
                    }
                }

                // 天文台达标评估说明
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "checkmark.shield.fill")
                        .foregroundStyle(report.grade.tintColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(report.grade.badgeTitle)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(report.grade.tintColor)
                        Text(report.grade.detailAdvice)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(report.grade.tintColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "hourglass.bottomhalf.filled")
                        .foregroundStyle(HorologyTheme.champagneGold)
                    Text("已记录第 1 张起始表盘照片。点击底部「拍摄表盘计算误差」拍摄第 2 张照片即可算出日差。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .background(HorologyTheme.elevatedBackground, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(HorologyTheme.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(HorologyTheme.subtleGoldBorder, lineWidth: 1)
                )
        )
    }

    private func metricTile(title: String, value: String, highlightColor: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.headline, design: .monospaced).weight(.bold))
                .monospacedDigit()
                .foregroundStyle(highlightColor)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(11)
        .background(HorologyTheme.elevatedBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func longGapAdviceBanner(gapDays: Double) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(HorologyTheme.amberWarning)
                Text(String(format: "距上次拍摄已过去 %.1f 天（超过 %.0f 天）", gapDays, DriftCalculator.configuredLongGapThresholdDays))
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(HorologyTheme.amberWarning)
            }

            Text("长时间未采样期间，机械表可能出现停走重调或动力不足导致的走时异常。建议为这枚腕表创建一条新测算记录。")
                .font(.caption)
                .foregroundStyle(.secondary)

            Button {
                activeCaptureIntent = .newSession(preselectedArchive: session.watchArchive)
            } label: {
                Label("为此腕表创建新记录测算误差", systemImage: "plus.circle.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(HorologyTheme.amberWarning, in: Capsule())
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(HorologyTheme.amberWarning.opacity(0.11))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(HorologyTheme.amberWarning.opacity(0.4), lineWidth: 1)
                )
        )
    }

    // MARK: - Swift Charts 走时误差趋势图

    private func trendChartCard(report: SessionDriftReport) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("走时误差变化曲线", systemImage: "chart.xyaxis.line")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                Spacer()
            }

            Picker("图表指标", selection: $chartMode) {
                ForEach(ChartMetricMode.allCases, id: \.self) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            Chart {
                if chartMode == .cumulativeSeconds {
                    RuleMark(y: .value("零误差基准", 0))
                        .foregroundStyle(.white.opacity(0.28))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))

                    ForEach(report.points) { pt in
                        AreaMark(
                            x: .value("测算天数", pt.elapsedDaysFromStart),
                            y: .value("累计误差(秒)", pt.cumulativeDriftSeconds)
                        )
                        .foregroundStyle(
                            LinearGradient(
                                colors: [
                                    HorologyTheme.champagneGold.opacity(0.28),
                                    HorologyTheme.champagneGold.opacity(0.02)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )

                        LineMark(
                            x: .value("测算天数", pt.elapsedDaysFromStart),
                            y: .value("累计误差(秒)", pt.cumulativeDriftSeconds)
                        )
                        .interpolationMethod(.catmullRom)
                        .foregroundStyle(HorologyTheme.champagneGold)
                        .lineStyle(StrokeStyle(lineWidth: 2.5))

                        PointMark(
                            x: .value("测算天数", pt.elapsedDaysFromStart),
                            y: .value("累计误差(秒)", pt.cumulativeDriftSeconds)
                        )
                        .foregroundStyle(.white)
                        .symbolSize(52)
                    }
                } else {
                    // COSC 天文台 -4 ~ +6 s/d 绿色参考带
                    RectangleMark(
                        yStart: .value("COSC 下限", -4.0),
                        yEnd: .value("COSC 上限", 6.0)
                    )
                    .foregroundStyle(HorologyTheme.lumeGreen.opacity(0.11))

                    RuleMark(y: .value("零日差", 0))
                        .foregroundStyle(.white.opacity(0.28))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))

                    ForEach(report.points.filter { $0.segmentDailyRate != nil }) { pt in
                        let segRate = pt.segmentDailyRate ?? 0
                        LineMark(
                            x: .value("测算天数", pt.elapsedDaysFromStart),
                            y: .value("区间日差(s/d)", segRate)
                        )
                        .foregroundStyle(HorologyTheme.lumeGreen)
                        .lineStyle(StrokeStyle(lineWidth: 2.2))

                        PointMark(
                            x: .value("测算天数", pt.elapsedDaysFromStart),
                            y: .value("区间日差(s/d)", segRate)
                        )
                        .foregroundStyle(HorologyTheme.lumeGreen)
                        .symbolSize(58)
                    }
                }
            }
            .frame(height: 205)
            .chartXAxisLabel("距起点天数 (天)")
            .chartYAxisLabel(chartMode == .cumulativeSeconds ? "秒 (s)" : "秒/天 (s/d)")

            if chartMode == .segmentRate {
                Text("浅绿背景带为瑞士官方天文台 COSC 认证区间（-4.0 ~ +6.0 秒/天）")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(HorologyTheme.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(HorologyTheme.hairlineBorder, lineWidth: 1)
                )
        )
    }

    // MARK: - 历次拍摄时间轴

    private func snapshotsTimelineSection(sortedSnapshots: [WatchSnapshot], report: SessionDriftReport?) -> some View {
        let pointMap = Dictionary(uniqueKeysWithValues: (report?.points ?? []).map { ($0.snapshotID, $0) })

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("历次表盘拍摄记录（\(sortedSnapshots.count)）")
                    .font(.subheadline.weight(.bold))
                Spacer()
                Text("点击照片可放大核对")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            ForEach(Array(sortedSnapshots.enumerated()), id: \.element.id) { idx, snap in
                let pt = pointMap[snap.id]
                snapshotRowCard(index: idx, snapshot: snap, point: pt, canDelete: sortedSnapshots.count > 1)
            }
        }
    }

    private func snapshotRowCard(
        index: Int,
        snapshot: WatchSnapshot,
        point: SnapshotDriftPoint?,
        canDelete: Bool
    ) -> some View {
        HStack(spacing: 13) {
            Button {
                inspectingSnapshot = snapshot
            } label: {
                DialCloseupView(filename: snapshot.closeupPhotoFilename, size: 64)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(index == 0 ? "#1 起始基准" : "#\(index + 1) 测差采样")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(index == 0 ? HorologyTheme.champagneGold : HorologyTheme.lumeGreen)

                    Spacer()

                    if let pt = point, index > 0 {
                        Text(HorologyTheme.formatDriftSeconds(pt.cumulativeDriftSeconds))
                            .font(.system(.subheadline, design: .monospaced).weight(.bold))
                            .foregroundStyle(.white)
                    }
                }

                Text("表显：\(snapshot.dialTime.formatted(alwaysShowTenths: true))")
                    .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                    .foregroundStyle(.white)

                Text("快门：\(HorologyTheme.dateTimeFormatter.string(from: snapshot.capturedAtAtomic))")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)

                if let pt = point, let segRate = pt.segmentDailyRate {
                    Text("区间历时 \(HorologyTheme.formatDuration(seconds: pt.segmentElapsedSeconds)) · 区间日差 \(HorologyTheme.formatDailyRate(segRate))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(HorologyTheme.champagneGold)
                }

                if !snapshot.userNote.isEmpty {
                    Text("备注：\(snapshot.userNote)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            Menu {
                Button {
                    inspectingSnapshot = snapshot
                } label: {
                    Label("高倍查看原图", systemImage: "magnifyingglass")
                }

                Button {
                    editingTimeSnapshot = snapshot
                } label: {
                    Label("修正表显读数", systemImage: "dial.high")
                }

                if canDelete {
                    Divider()
                    Button(role: .destructive) {
                        deleteSnapshot(snapshot)
                    } label: {
                        Label("删除此次采样", systemImage: "trash")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
            }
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

    private func bottomCaptureBar(hasDrift: Bool) -> some View {
        VStack(spacing: 0) {
            Divider().overlay(HorologyTheme.hairlineBorder)
            Button {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                activeCaptureIntent = .appendToSession(session)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "camera.aperture")
                    Text(hasDrift ? "再次拍摄表盘 · 更新走时误差" : "拍摄表盘计算误差")
                        .font(.headline.weight(.bold))
                }
                .foregroundStyle(.black)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .background(HorologyTheme.champagneGold, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
        }
    }

    private func deleteSnapshot(_ snapshot: WatchSnapshot) {
        PhotoStorageService.shared.deleteSnapshotFiles(snapshot)
        session.snapshots.removeAll { $0.id == snapshot.id }
        modelContext.delete(snapshot)
        session.updatedAt = session.latestSnapshot?.capturedAtAtomic ?? Date()
        try? modelContext.save()
    }

    private func reanalyzeExistingWatchTitle() async {
        guard let targetSnap = session.latestSnapshot ?? session.baselineSnapshot,
              let fullImg = PhotoStorageService.shared.loadImage(filename: targetSnap.fullPhotoFilename)
                ?? PhotoStorageService.shared.loadImage(filename: targetSnap.closeupPhotoFilename) else {
            reanalyzeFeedback = "未找到该记录对应的表盘原图"
            return
        }

        isReanalyzingWatch = true
        reanalyzeFeedback = nil

        let analysis = await GeminiWatchVisionService.analyzeWatchPhoto(
            uprightImage: fullImg,
            referenceCaptureDate: targetSnap.capturedAtAtomic
        )
        isReanalyzingWatch = false

        guard analysis.isFromGeminiAI else {
            // 云端调用失败降级到本地 OCR 时，原样展示报错原因，绝不伪装成 AI 识别成功
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            reanalyzeFeedback = analysis.statusMessage
            return
        }

        if let newCrop = analysis.suggestedCropRect {
            targetSnap.cropRect = newCrop
            PhotoStorageService.shared.regenerateCloseup(
                fullFilename: targetSnap.fullPhotoFilename,
                closeupFilename: targetSnap.closeupPhotoFilename,
                newCropRect: newCrop
            )
        }

        if let aiTitle = analysis.watchTitle, !aiTitle.isEmpty {
            session.title = aiTitle
            if let ref = analysis.modelReference, !ref.isEmpty {
                session.subtitle = ref
            } else if let brand = analysis.brand, !brand.isEmpty {
                session.subtitle = brand
            }

            let oldArchive = session.watchArchive
            if let matched = archives.first(where: { $0.id != oldArchive?.id && $0.name.caseInsensitiveCompare(aiTitle) == .orderedSame }) {
                session.watchArchive = matched
                matched.coverCloseupFilename = targetSnap.closeupPhotoFilename
                if let old = oldArchive, old.sessions.filter({ $0.id != session.id }).isEmpty {
                    modelContext.delete(old)
                }
            } else if let old = oldArchive, old.sessions.filter({ $0.id != session.id }).isEmpty {
                // 原表盒仅包含当前这一条记录时，直接原地修正表盒名称，避免残留旧表盒项
                old.name = aiTitle
                if let brand = analysis.brand, !brand.isEmpty {
                    old.brand = brand
                }
                old.modelReference = session.subtitle
                old.coverCloseupFilename = targetSnap.closeupPhotoFilename
            } else {
                let created = WatchArchive(
                    name: aiTitle,
                    brand: analysis.brand ?? "",
                    modelReference: session.subtitle,
                    coverCloseupFilename: targetSnap.closeupPhotoFilename
                )
                modelContext.insert(created)
                session.watchArchive = created
            }

            session.updatedAt = Date()
            try? modelContext.save()
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            reanalyzeFeedback = analysis.statusMessage
        } else {
            reanalyzeFeedback = analysis.statusMessage
        }
    }
}

// MARK: - 历史照片全屏高倍检视 Sheet

struct SnapshotFullPhotoInspectorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let snapshot: WatchSnapshot

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let img = PhotoStorageService.shared.loadImage(filename: snapshot.fullPhotoFilename)
                    ?? PhotoStorageService.shared.loadImage(filename: snapshot.closeupPhotoFilename) {
                    ZoomableWatchPhotoView(image: img, showCrosshair: false)
                } else {
                    ContentUnavailableView("未找到原始照片", systemImage: "photo")
                }
            }
            .navigationTitle("表显 \(snapshot.dialTime.formatted(alwaysShowTenths: true))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

// MARK: - 事后微调修正某次历史拍摄的表显读数 Sheet

struct RetroactiveDialEditSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Bindable var snapshot: WatchSnapshot

    @State private var draftTime: DialTime = DialTime(hour: 12, minute: 0, second: 0)
    @State private var draftNote: String = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let img = PhotoStorageService.shared.loadImage(filename: snapshot.closeupPhotoFilename) {
                    DialCloseupView(filename: nil, directImage: img, size: 96)
                }

                Text("快门时刻：\(HorologyTheme.dateTimeFormatter.string(from: snapshot.capturedAtAtomic))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                Text(draftTime.formatted(alwaysShowTenths: true))
                    .font(.system(size: 34, weight: .bold, design: .monospaced))
                    .monospacedDigit()

                HStack(spacing: 8) {
                    ForEach([("-5s", -5.0), ("-1s", -1.0), ("-0.5s", -0.5), ("+0.5s", 0.5), ("+1s", 1.0), ("+5s", 5.0)], id: \.0) { item in
                        Button(item.0) {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            draftTime = draftTime.adding(seconds: item.1)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                HStack(spacing: 12) {
                    Button("-1 分") { draftTime = draftTime.adding(seconds: -60) }
                    Button("+1 分") { draftTime = draftTime.adding(seconds: 60) }
                    Button("-1 时") { draftTime = draftTime.adding(seconds: -3600) }
                    Button("+1 时") { draftTime = draftTime.adding(seconds: 3600) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                TextField("备注（选填）", text: $draftNote)
                    .textFieldStyle(.roundedBorder)
                    .padding(.horizontal, 20)

                Spacer()
            }
            .padding(.top, 16)
            .navigationTitle("修正表显时间")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存重算") {
                        snapshot.dialTime = draftTime
                        snapshot.userNote = draftNote
                        try? modelContext.save()
                        dismiss()
                    }
                    .fontWeight(.bold)
                }
            }
            .onAppear {
                draftTime = snapshot.dialTime
                draftNote = snapshot.userNote
            }
        }
    }
}

// MARK: - 编辑记录标题与所属表盒归档 Sheet

struct EditSessionMetadataSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \WatchArchive.createdAt, order: .reverse) private var archives: [WatchArchive]

    @Bindable var session: TrackingSession

    @State private var draftTitle: String = ""
    @State private var draftSubtitle: String = ""
    @State private var draftNotes: String = ""
    @State private var selectedArchiveID: UUID? = nil

    var body: some View {
        NavigationStack {
            Form {
                Section("记录标题与型号") {
                    TextField("标题（如：劳力士 探险家型 II）", text: $draftTitle)
                    TextField("型号补充（如：Ref. 226570 白盘）", text: $draftSubtitle)
                }

                Section("所属表盒归档（同一块表多轮对比）") {
                    Picker("关联腕表", selection: $selectedArchiveID) {
                        Text("按标题自动匹配或创建归档").tag(Optional<UUID>.none)
                        ForEach(archives) { arch in
                            Text(arch.name).tag(Optional(arch.id))
                        }
                    }
                }

                Section("测算备注") {
                    TextField("如：保养后首测、日常通勤佩戴", text: $draftNotes, axis: .vertical)
                        .lineLimit(2...4)
                }
            }
            .navigationTitle("编辑测算信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let cleanTitle = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleanTitle.isEmpty {
                            session.title = cleanTitle
                        }
                        session.subtitle = draftSubtitle.trimmingCharacters(in: .whitespacesAndNewlines)
                        session.notes = draftNotes.trimmingCharacters(in: .whitespacesAndNewlines)

                        if let chosenID = selectedArchiveID,
                           let chosen = archives.first(where: { $0.id == chosenID }) {
                            session.watchArchive = chosen
                        } else if !cleanTitle.isEmpty {
                            if let existing = archives.first(where: { $0.name.caseInsensitiveCompare(cleanTitle) == .orderedSame }) {
                                session.watchArchive = existing
                            } else {
                                let created = WatchArchive(
                                    name: cleanTitle,
                                    modelReference: session.subtitle,
                                    coverCloseupFilename: session.displayCloseupFilename
                                )
                                modelContext.insert(created)
                                session.watchArchive = created
                            }
                        }
                        try? modelContext.save()
                        dismiss()
                    }
                    .fontWeight(.bold)
                }
            }
            .onAppear {
                draftTitle = session.title
                draftSubtitle = session.subtitle
                draftNotes = session.notes
                selectedArchiveID = session.watchArchive?.id
            }
        }
    }
}
