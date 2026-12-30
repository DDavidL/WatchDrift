import SwiftUI
import SwiftData
import Charts

/// 腕表表盒归档总览：按枚归档所有机械表，汇总同一块表的多轮走时测算平均日差
struct WatchArchiveListView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    @Query(sort: \WatchArchive.createdAt, order: .reverse)
    private var archives: [WatchArchive]

    var onStartNewSessionForArchive: (WatchArchive) -> Void

    var body: some View {
        NavigationStack {
            ZStack {
                HorologyTheme.background.ignoresSafeArea()

                if archives.isEmpty {
                    ContentUnavailableView(
                        "表盒暂无归档腕表",
                        systemImage: "archivebox",
                        description: Text("当你拍摄第一条测算记录并保存腕表标题后，系统会自动将其归入表盒，方便跨周期对比同一枚腕表的走时状态。")
                    )
                } else {
                    ScrollView {
                        LazyVStack(spacing: 14) {
                            ForEach(archives) { archive in
                                NavigationLink {
                                    WatchArchiveDetailView(
                                        archive: archive,
                                        onStartNewSession: {
                                            onStartNewSessionForArchive(archive)
                                        }
                                    )
                                } label: {
                                    archiveRowCard(archive)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(16)
                    }
                }
            }
            .navigationTitle("腕表表盒归档")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func archiveRowCard(_ archive: WatchArchive) -> some View {
        let avgRate = archive.historicalAverageDailyRate
        let grade = avgRate.map(HorologyAccuracyGrade.evaluate(dailyRate:))

        return HStack(spacing: 14) {
            DialCloseupView(filename: archive.latestCloseupFilename, size: 74)

            VStack(alignment: .leading, spacing: 5) {
                Text(archive.name)
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.white)

                if !archive.modelReference.isEmpty {
                    Text(archive.modelReference)
                        .font(.caption)
                        .foregroundStyle(HorologyTheme.champagneGold)
                }

                Text("共 \(archive.sessions.count) 轮测算记录（有效完成 \(archive.completedReports.count) 轮）")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                if let avgRate, let grade {
                    HStack(spacing: 6) {
                        Text("历史均值 \(HorologyTheme.formatDailyRate(avgRate))")
                            .font(.system(.caption, design: .monospaced).weight(.bold))
                            .foregroundStyle(grade.tintColor)

                        Text(grade.badgeTitle)
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(grade.tintColor.opacity(0.16), in: Capsule())
                            .foregroundStyle(grade.tintColor)
                    }
                } else {
                    Text("等待完成首次隔日测差")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer()

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(HorologyTheme.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(HorologyTheme.hairlineBorder, lineWidth: 1)
                )
        )
    }
}

// MARK: - 单枚腕表多轮测算汇总对比页

struct WatchArchiveDetailView: View {
    @Environment(\.modelContext) private var modelContext
    @Bindable var archive: WatchArchive
    var onStartNewSession: () -> Void

    private struct RoundRateItem: Identifiable {
        let id: UUID
        let label: String
        let startDate: Date
        let dailyRate: Double
        let grade: HorologyAccuracyGrade
    }

    private var roundItems: [RoundRateItem] {
        let chronological = archive.sessions.sorted { $0.startDate < $1.startDate }
        var items: [RoundRateItem] = []
        for (idx, sess) in chronological.enumerated() {
            if let rep = sess.driftReport {
                items.append(
                    RoundRateItem(
                        id: sess.id,
                        label: "第\(idx + 1)轮",
                        startDate: sess.startDate,
                        dailyRate: rep.overallDailyRate,
                        grade: rep.grade
                    )
                )
            }
        }
        return items
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                // 腕表档案头部
                HStack(spacing: 16) {
                    DialCloseupView(filename: archive.latestCloseupFilename, size: 86)

                    VStack(alignment: .leading, spacing: 6) {
                        TextField("腕表名称", text: $archive.name)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)

                        TextField("型号参考（如 Ref. 226570）", text: $archive.modelReference)
                            .font(.caption)
                            .foregroundStyle(HorologyTheme.champagneGold)

                        TextField("机芯/保养备注（如 Cal. 3285）", text: $archive.caliberNote)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(16)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(HorologyTheme.cardBackground)
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(HorologyTheme.subtleGoldBorder, lineWidth: 1)
                        )
                )

                // 多轮平均日差对比图
                if !roundItems.isEmpty {
                    multiRoundComparisonCard
                }

                // 该腕表关联的所有历史测算记录
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("历次测算记录（\(archive.sortedSessions.count)）")
                            .font(.subheadline.weight(.bold))
                        Spacer()
                        Button {
                            onStartNewSession()
                        } label: {
                            Label("开启新一轮测算", systemImage: "plus.circle.fill")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(HorologyTheme.champagneGold)
                        }
                    }

                    ForEach(archive.sortedSessions) { sess in
                        NavigationLink {
                            SessionDetailView(session: sess)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(HorologyTheme.shortDateFormatter.string(from: sess.startDate))
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white)
                                    Text("\(sess.snapshots.count) 次拍摄 · \(sess.notes.isEmpty ? "常规佩戴测算" : sess.notes)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if let rep = sess.driftReport {
                                    Text(HorologyTheme.formatDailyRate(rep.overallDailyRate))
                                        .font(.system(.subheadline, design: .monospaced).weight(.bold))
                                        .foregroundStyle(rep.grade.tintColor)
                                } else {
                                    Text("待拍第 2 张")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(HorologyTheme.champagneGold)
                                }
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(14)
                            .background(HorologyTheme.cardBackground, in: RoundedRectangle(cornerRadius: 14))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(16)
        }
        .background(HorologyTheme.background)
        .navigationTitle(archive.name)
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            try? modelContext.save()
        }
    }

    private var multiRoundComparisonCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("多轮测算日差稳定性对比", systemImage: "chart.bar.xaxis")
                    .font(.subheadline.weight(.bold))
                Spacer()
                if let avg = archive.historicalAverageDailyRate {
                    Text("总均值 \(HorologyTheme.formatDailyRate(avg))")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(HorologyTheme.champagneGold)
                }
            }

            Chart {
                RectangleMark(
                    yStart: .value("COSC 下限", -4.0),
                    yEnd: .value("COSC 上限", 6.0)
                )
                .foregroundStyle(HorologyTheme.lumeGreen.opacity(0.10))

                RuleMark(y: .value("零日差", 0))
                    .foregroundStyle(.white.opacity(0.28))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))

                ForEach(roundItems) { item in
                    BarMark(
                        x: .value("轮次", item.label),
                        y: .value("日差(s/d)", item.dailyRate)
                    )
                    .foregroundStyle(item.grade.tintColor)
                    .cornerRadius(5)
                }
            }
            .frame(height: 175)
            .chartYAxisLabel("秒/天 (s/d)")
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(HorologyTheme.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(HorologyTheme.hairlineBorder, lineWidth: 1)
                )
        )
    }
}
