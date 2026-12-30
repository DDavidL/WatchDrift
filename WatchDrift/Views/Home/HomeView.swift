import SwiftUI
import SwiftData

/// App 首页：无记录时展示醒目的「添加新测算记录」按钮；有记录时展示最近记录卡片（表盘特写、标题、起始日期、误差值或「拍摄表盘计算误差」入口）及腕表归档筛选
struct HomeView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(NTPClockService.self) private var ntpClock

    @Query(sort: \TrackingSession.updatedAt, order: .reverse)
    private var allSessions: [TrackingSession]

    @Query(sort: \WatchArchive.createdAt, order: .reverse)
    private var archives: [WatchArchive]

    @State private var activeCaptureIntent: CaptureIntent?
    @State private var selectedArchiveFilterID: UUID? = nil
    @State private var navigationSession: TrackingSession?
    @State private var showWatchBoxSheet = false
    @State private var showSettingsSheet = false
    @State private var sessionPendingDeletion: TrackingSession?

    private var filteredSessions: [TrackingSession] {
        guard let filterID = selectedArchiveFilterID else {
            return allSessions
        }
        return allSessions.filter { $0.watchArchive?.id == filterID }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                HorologyTheme.background.ignoresSafeArea()

                if allSessions.isEmpty {
                    emptyStateView
                } else {
                    populatedRecordsListView
                }
            }
            .navigationTitle("机械表测差")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showWatchBoxSheet = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "archivebox.fill")
                            if !archives.isEmpty {
                                Text("表盒(\(archives.count))")
                                    .font(.caption.weight(.semibold))
                            }
                        }
                        .foregroundStyle(HorologyTheme.champagneGold)
                    }
                }

                ToolbarItem(placement: .principal) {
                    AtomicClockBadge(compact: true)
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettingsSheet = true
                    } label: {
                        Image(systemName: "gearshape.fill")
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
            }
            .navigationDestination(item: $navigationSession) { session in
                SessionDetailView(session: session)
            }
            .fullScreenCover(item: $activeCaptureIntent) { intent in
                CameraCaptureFlowView(intent: intent)
            }
            .sheet(isPresented: $showWatchBoxSheet) {
                WatchArchiveListView { selectedArchive in
                    showWatchBoxSheet = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        activeCaptureIntent = .newSession(preselectedArchive: selectedArchive)
                    }
                }
            }
            .sheet(isPresented: $showSettingsSheet) {
                SettingsView()
            }
            .alert(
                "删除这条测算记录？",
                isPresented: Binding(
                    get: { sessionPendingDeletion != nil },
                    set: { if !$0 { sessionPendingDeletion = nil } }
                ),
                presenting: sessionPendingDeletion
            ) { target in
                Button("删除记录与照片", role: .destructive) {
                    deleteSession(target)
                }
                Button("取消", role: .cancel) {}
            } message: { target in
                Text("将永久删除「\(target.title)」中的 \(target.snapshots.count) 张表盘照片与走时数据。")
            }
        }
    }

    // MARK: - 空状态：醒目的添加新记录入口

    private var emptyStateView: some View {
        VStack(spacing: 26) {
            Spacer()

            // 机械摆轮与表盘视觉徽章
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                HorologyTheme.champagneGold.opacity(0.22),
                                Color.clear
                            ],
                            center: .center,
                            startRadius: 12,
                            endRadius: 110
                        )
                    )
                    .frame(width: 210, height: 210)

                Circle()
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                HorologyTheme.champagneGold.opacity(0.8),
                                HorologyTheme.champagneGold.opacity(0.18)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 2
                    )
                    .frame(width: 142, height: 142)

                Image(systemName: "clock.badge.checkmark")
                    .font(.system(size: 58, weight: .thin))
                    .foregroundStyle(HorologyTheme.champagneGold)
            }

            VStack(spacing: 10) {
                Text("记录机械表走时日差")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.white)

                Text("拍一张表盘照片锁定原子钟起点并识别表款，\n间隔数小时或隔日再拍一张即可精准解算平均日差。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(4)
                    .padding(.horizontal, 28)
            }

            // 三步流程简引
            HStack(spacing: 14) {
                stepMiniPill(num: "1", text: "拍表盘定起点")
                stepMiniPill(num: "2", text: "AI识表款/微调秒")
                stepMiniPill(num: "3", text: "再拍解算日差")
            }

            // 醒目的添加新记录主按钮
            Button {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                activeCaptureIntent = .newSession()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "camera.aperture")
                        .font(.title3.weight(.bold))
                    Text("添加新测算记录")
                        .font(.title3.weight(.bold))
                }
                .foregroundStyle(.black)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
                .background(
                    LinearGradient(
                        colors: [
                            Color(red: 0.92, green: 0.78, blue: 0.45),
                            HorologyTheme.champagneGold
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                )
                .shadow(color: HorologyTheme.champagneGold.opacity(0.35), radius: 16, x: 0, y: 8)
            }
            .padding(.horizontal, 28)
            .padding(.top, 8)

            Spacer()
        }
    }

    private func stepMiniPill(num: String, text: String) -> some View {
        HStack(spacing: 5) {
            Text(num)
                .font(.caption2.weight(.bold))
                .foregroundStyle(.black)
                .frame(width: 16, height: 16)
                .background(HorologyTheme.champagneGold, in: Circle())
            Text(text)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(HorologyTheme.cardBackground, in: Capsule())
    }

    // MARK: - 有记录状态：腕表归档筛选 + 最近记录卡片流

    private var populatedRecordsListView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // 腕表表盒筛选芯片栏（超过 1 枚腕表或有归档时展示）
                if !archives.isEmpty {
                    archiveFilterBar
                }

                HStack {
                    Text(selectedArchiveFilterID == nil ? "最近测算记录" : "该腕表测算记录")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("共 \(filteredSessions.count) 条")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 4)

                LazyVStack(spacing: 14) {
                    ForEach(Array(filteredSessions.enumerated()), id: \.element.id) { index, session in
                        SessionHomeCardView(
                            session: session,
                            isMostRecent: index == 0 && selectedArchiveFilterID == nil,
                            onTapCard: {
                                navigationSession = session
                            },
                            onTapShootToMeasure: {
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                activeCaptureIntent = .appendToSession(session)
                            },
                            onRequestDelete: {
                                sessionPendingDeletion = session
                            }
                        )
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 96)
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Spacer()
                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    let preselected = archives.first { $0.id == selectedArchiveFilterID }
                    activeCaptureIntent = .newSession(preselectedArchive: preselected)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "plus.viewfinder")
                            .font(.headline.weight(.bold))
                        Text("添加新记录")
                            .font(.subheadline.weight(.bold))
                    }
                    .foregroundStyle(.black)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                    .background(HorologyTheme.champagneGold, in: Capsule())
                    .shadow(color: .black.opacity(0.45), radius: 12, x: 0, y: 6)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 10)
        }
    }

    private var archiveFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 9) {
                filterChip(title: "全部最近", subtitle: nil, isSelected: selectedArchiveFilterID == nil) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        selectedArchiveFilterID = nil
                    }
                }

                ForEach(archives) { archive in
                    let rateText = archive.historicalAverageDailyRate.map { HorologyTheme.formatDailyRate($0, unit: "s/d") }
                    filterChip(
                        title: archive.name,
                        subtitle: rateText,
                        isSelected: selectedArchiveFilterID == archive.id
                    ) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            selectedArchiveFilterID = (selectedArchiveFilterID == archive.id) ? nil : archive.id
                        }
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func filterChip(title: String, subtitle: String?, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.caption.weight(.semibold))
                if let subtitle {
                    Text(subtitle)
                        .font(.caption2.monospacedDigit())
                        .opacity(0.85)
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .background(
                Capsule()
                    .fill(isSelected ? HorologyTheme.champagneGold : HorologyTheme.cardBackground)
                    .overlay(
                        Capsule()
                            .strokeBorder(isSelected ? Color.clear : HorologyTheme.hairlineBorder, lineWidth: 1)
                    )
            )
            .foregroundStyle(isSelected ? .black : .white)
        }
    }

    private func deleteSession(_ session: TrackingSession) {
        PhotoStorageService.shared.deleteSessionFiles(session)
        modelContext.delete(session)
        try? modelContext.save()
    }
}

// MARK: - 首页单条测算记录卡片（表盘特写镜头 + 标题 + 起始日期 + 误差值/拍摄表盘计算误差按钮）

struct SessionHomeCardView: View {
    @Environment(NTPClockService.self) private var ntpClock

    let session: TrackingSession
    let isMostRecent: Bool
    let onTapCard: () -> Void
    let onTapShootToMeasure: () -> Void
    let onRequestDelete: () -> Void

    var body: some View {
        let report = session.driftReport
        let gapDays = session.daysSinceLatestSnapshot(at: ntpClock.now()) ?? 0
        let isOverLongGap = gapDays > DriftCalculator.configuredLongGapThresholdDays

        VStack(alignment: .leading, spacing: 14) {
            // 上半部：表盘特写镜头 + 标题 + 起始日期
            HStack(alignment: .center, spacing: 15) {
                DialCloseupView(
                    filename: session.displayCloseupFilename,
                    size: isMostRecent ? 96 : 82,
                    isCircular: true
                )

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        if isMostRecent {
                            Text("最近记录")
                                .font(.system(size: 10, weight: .bold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(HorologyTheme.champagneGold.opacity(0.2), in: Capsule())
                                .foregroundStyle(HorologyTheme.champagneGold)
                        }

                        Text("\(session.snapshots.count) 次拍摄")
                            .font(.caption2)
                            .foregroundStyle(.secondary)

                        Spacer()

                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }

                    // 标题（如：劳力士 探险家型 II）
                    Text(session.title)
                        .font(isMostRecent ? .title3.weight(.bold) : .headline.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    // 起始日期
                    Label(
                        "起始：\(HorologyTheme.shortDateFormatter.string(from: session.startDate))",
                        systemImage: "calendar.badge.clock"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    if let baseline = session.baselineSnapshot {
                        Text("起点表显 \(baseline.dialTime.formatted())")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            Divider().overlay(HorologyTheme.hairlineBorder)

            // 下半部：误差值展示区（尚无误差值时显示「拍摄表盘计算误差」醒目提示按钮）
            if let report {
                measuredDriftSection(report: report, isOverLongGap: isOverLongGap, gapDays: gapDays)
            } else {
                pendingFirstMeasurementCTA(isOverLongGap: isOverLongGap, gapDays: gapDays)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(HorologyTheme.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(
                            isMostRecent ? HorologyTheme.subtleGoldBorder : HorologyTheme.hairlineBorder,
                            lineWidth: isMostRecent ? 1.3 : 1.0
                        )
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .onTapGesture {
            onTapCard()
        }
        .contextMenu {
            Button {
                onTapCard()
            } label: {
                Label("查看趋势曲线与详情", systemImage: "chart.xyaxis.line")
            }

            Button {
                onTapShootToMeasure()
            } label: {
                Label("继续拍摄表盘测差", systemImage: "camera.aperture")
            }

            Divider()

            Button(role: .destructive) {
                onRequestDelete()
            } label: {
                Label("删除该记录", systemImage: "trash")
            }
        }
    }

    /// 已有 ≥2 张照片时：展示平均日差（秒/天）、天文台评级、累计误差以及继续拍摄按钮
    private func measuredDriftSection(report: SessionDriftReport, isOverLongGap: Bool, gapDays: Double) -> some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(HorologyTheme.formatDailyRate(report.overallDailyRate))
                        .font(.system(size: 24, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(report.grade.tintColor)

                    Text(report.grade.badgeTitle)
                        .font(.system(size: 10, weight: .bold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(report.grade.tintColor.opacity(0.16), in: Capsule())
                        .foregroundStyle(report.grade.tintColor)
                }

                HStack(spacing: 8) {
                    Text("累计误差 \(HorologyTheme.formatDriftSeconds(report.totalDriftSeconds))")
                    Text("·")
                    Text("历时 \(HorologyTheme.formatDuration(seconds: report.totalElapsedSeconds))")
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

                if isOverLongGap {
                    Text(String(format: "距上次拍摄已 %.0f 天，再拍建议新建记录", gapDays))
                        .font(.caption2)
                        .foregroundStyle(HorologyTheme.amberWarning)
                }
            }

            Spacer()

            Button {
                onTapShootToMeasure()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "camera.viewfinder")
                    Text("再拍测差")
                }
                .font(.caption.weight(.bold))
                .padding(.horizontal, 13)
                .padding(.vertical, 9)
                .background(HorologyTheme.elevatedBackground, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(HorologyTheme.subtleGoldBorder, lineWidth: 1)
                )
                .foregroundStyle(HorologyTheme.champagneGold)
            }
            .buttonStyle(.plain)
        }
    }

    /// 仅有 1 张起始照片、尚未计算误差时：在误差值位置显示醒目的「拍摄表盘计算误差」操作入口
    private func pendingFirstMeasurementCTA(isOverLongGap: Bool, gapDays: Double) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                onTapShootToMeasure()
            } label: {
                HStack {
                    HStack(spacing: 8) {
                        Image(systemName: "camera.aperture")
                            .font(.subheadline.weight(.bold))
                        Text("拍摄表盘计算误差")
                            .font(.subheadline.weight(.bold))
                    }

                    Spacer()

                    Text("第 2 次采样")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.black.opacity(0.22), in: Capsule())
                }
                .foregroundStyle(.black)
                .padding(.horizontal, 15)
                .padding(.vertical, 12)
                .background(
                    LinearGradient(
                        colors: [
                            Color(red: 0.91, green: 0.77, blue: 0.43),
                            HorologyTheme.champagneGold
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    in: RoundedRectangle(cornerRadius: 13, style: .continuous)
                )
            }
            .buttonStyle(.plain)

            if isOverLongGap {
                Text(String(format: "提示：距起始照片已超过 %.0f 天，拍摄后系统将支持一键开启新记录", gapDays))
                    .font(.caption2)
                    .foregroundStyle(HorologyTheme.amberWarning)
            } else {
                Text("已锁定起始基准 · 建议间隔 6~24 小时后再次拍摄表盘以获得精准日差")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
