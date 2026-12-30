import Foundation

/// 机械表走时误差核心解算引擎
/// 支持 12 小时制指针表盘跨午夜/正午相位解缠、分段误差累加、首尾日差与多点最小二乘线性回归日差
enum DriftCalculator {
    /// 默认建议新建记录的超长采样间隔阈值（10 天）
    static let defaultLongGapThresholdDays: Double = 10.0

    /// 采样间隔过短提示阈值（30 分钟 = 1800 秒）
    static let shortIntervalWarningSeconds: Double = 1800.0

    /// 用户可配置的长间隔提醒天数（默认 10 天）
    static var configuredLongGapThresholdDays: Double {
        let saved = UserDefaults.standard.double(forKey: "watchdrift.longGapThresholdDays")
        return saved >= 1.0 ? saved : defaultLongGapThresholdDays
    }

    /// 将表盘秒数差折叠到 12 小时圆周最短有符号区间 [-21600, +21600)
    /// 正值表示机械表走快（Fast），负值表示机械表走慢（Slow）
    static func wrapSigned12Hours(_ rawDiffSeconds: Double) -> Double {
        let period = DialTime.secondsPer12Hours // 43,200s
        let half = period / 2.0                 // 21,600s
        var mod = (rawDiffSeconds + half).truncatingRemainder(dividingBy: period)
        if mod < 0 { mod += period }
        return mod - half
    }

    /// 判断新照片距离上一张照片是否超过建议新建记录的间隔（如 >10 天）
    static func exceedsRecommendedGap(
        newCaptureDate: Date,
        previousCaptureDate: Date,
        thresholdDays: Double = configuredLongGapThresholdDays
    ) -> (exceeded: Bool, elapsedDays: Double) {
        let days = newCaptureDate.timeIntervalSince(previousCaptureDate) / 86400.0
        return (days > thresholdDays, days)
    }

    /// 对一条记录中的所有拍摄节点解算走时误差报告（至少需要 2 张照片）
    static func evaluate(snapshots: [WatchSnapshot]) -> SessionDriftReport? {
        let sorted = snapshots.sorted { $0.capturedAtAtomic < $1.capturedAtAtomic }
        guard sorted.count >= 2 else { return nil }

        let baseline = sorted[0]
        let totalElapsed = sorted.last!.capturedAtAtomic.timeIntervalSince(baseline.capturedAtAtomic)
        guard totalElapsed >= 1.0 else { return nil }

        var points: [SnapshotDriftPoint] = []
        points.reserveCapacity(sorted.count)

        points.append(
            SnapshotDriftPoint(
                id: baseline.id,
                index: 0,
                snapshotID: baseline.id,
                capturedAt: baseline.capturedAtAtomic,
                dialTime: baseline.dialTime,
                elapsedDaysFromStart: 0.0,
                segmentElapsedSeconds: 0.0,
                cumulativeDriftSeconds: 0.0,
                segmentDriftSeconds: 0.0,
                segmentDailyRate: nil,
                cumulativeDailyRate: nil
            )
        )

        var cumulativeDrift: Double = 0.0

        for idx in 1..<sorted.count {
            let prev = sorted[idx - 1]
            let curr = sorted[idx]

            let segElapsed = max(curr.capturedAtAtomic.timeIntervalSince(prev.capturedAtAtomic), 0.1)
            let expectedDial = (prev.dialTime.secondsOn12HourDial + segElapsed)
                .truncatingRemainder(dividingBy: DialTime.secondsPer12Hours)
            let segDrift = wrapSigned12Hours(curr.dialTime.secondsOn12HourDial - expectedDial)

            cumulativeDrift += segDrift

            let elapsedFromStart = curr.capturedAtAtomic.timeIntervalSince(baseline.capturedAtAtomic)
            let elapsedDays = elapsedFromStart / 86400.0
            let segDays = segElapsed / 86400.0

            let segRate = segDays > 0 ? (segDrift / segDays) : nil
            let cumRate = elapsedDays > 0 ? (cumulativeDrift / elapsedDays) : nil

            points.append(
                SnapshotDriftPoint(
                    id: curr.id,
                    index: idx,
                    snapshotID: curr.id,
                    capturedAt: curr.capturedAtAtomic,
                    dialTime: curr.dialTime,
                    elapsedDaysFromStart: elapsedDays,
                    segmentElapsedSeconds: segElapsed,
                    cumulativeDriftSeconds: cumulativeDrift,
                    segmentDriftSeconds: segDrift,
                    segmentDailyRate: segRate,
                    cumulativeDailyRate: cumRate
                )
            )
        }

        let totalDays = totalElapsed / 86400.0
        let overallRate = cumulativeDrift / totalDays
        let regressionRate = linearRegressionSlope(points: points)
        let latestSegRate = points.last?.segmentDailyRate

        return SessionDriftReport(
            points: points,
            totalElapsedSeconds: totalElapsed,
            totalDriftSeconds: cumulativeDrift,
            overallDailyRate: overallRate,
            regressionDailyRate: regressionRate,
            latestSegmentDailyRate: latestSegRate,
            grade: HorologyAccuracyGrade.evaluate(dailyRate: overallRate),
            isShortIntervalWarning: totalElapsed < shortIntervalWarningSeconds
        )
    }

    /// 在拍照确认界面实时预览本次追加后将得到的误差结果（不修改持久化数据）
    struct LivePreviewResult: Equatable, Sendable {
        let segmentElapsedSeconds: Double
        let totalElapsedSeconds: Double
        let segmentDriftSeconds: Double
        let cumulativeDriftSeconds: Double
        let segmentDailyRate: Double
        let overallDailyRate: Double
        let grade: HorologyAccuracyGrade
        let isLongGap: Bool
        let gapDays: Double
        let isShortInterval: Bool
    }

    static func previewAppending(
        to existingSnapshots: [WatchSnapshot],
        newCaptureDate: Date,
        newDialTime: DialTime
    ) -> LivePreviewResult? {
        let sorted = existingSnapshots.sorted { $0.capturedAtAtomic < $1.capturedAtAtomic }
        guard let baseline = sorted.first, let latest = sorted.last else { return nil }

        let segElapsed = newCaptureDate.timeIntervalSince(latest.capturedAtAtomic)
        let totalElapsed = newCaptureDate.timeIntervalSince(baseline.capturedAtAtomic)
        guard segElapsed >= 1.0, totalElapsed >= 1.0 else { return nil }

        // 先获取已有累计误差
        let priorReport = evaluate(snapshots: sorted)
        let priorCumulative = priorReport?.totalDriftSeconds ?? 0.0

        let expectedDial = (latest.dialTime.secondsOn12HourDial + segElapsed)
            .truncatingRemainder(dividingBy: DialTime.secondsPer12Hours)
        let segDrift = wrapSigned12Hours(newDialTime.secondsOn12HourDial - expectedDial)
        let newCumulative = priorCumulative + segDrift

        let segRate = segDrift / (segElapsed / 86400.0)
        let overallRate = newCumulative / (totalElapsed / 86400.0)
        let gapCheck = exceedsRecommendedGap(newCaptureDate: newCaptureDate, previousCaptureDate: latest.capturedAtAtomic)

        return LivePreviewResult(
            segmentElapsedSeconds: segElapsed,
            totalElapsedSeconds: totalElapsed,
            segmentDriftSeconds: segDrift,
            cumulativeDriftSeconds: newCumulative,
            segmentDailyRate: segRate,
            overallDailyRate: overallRate,
            grade: HorologyAccuracyGrade.evaluate(dailyRate: overallRate),
            isLongGap: gapCheck.exceeded,
            gapDays: gapCheck.elapsedDays,
            isShortInterval: totalElapsed < shortIntervalWarningSeconds
        )
    }

    /// 最小二乘线性回归拟合日差（仅当采样点 ≥ 3 时返回）
    private static func linearRegressionSlope(points: [SnapshotDriftPoint]) -> Double? {
        guard points.count >= 3 else { return nil }
        let n = Double(points.count)
        let meanX = points.reduce(0.0) { $0 + $1.elapsedDaysFromStart } / n
        let meanY = points.reduce(0.0) { $0 + $1.cumulativeDriftSeconds } / n

        var numerator = 0.0
        var denominator = 0.0
        for p in points {
            let dx = p.elapsedDaysFromStart - meanX
            let dy = p.cumulativeDriftSeconds - meanY
            numerator += dx * dy
            denominator += dx * dx
        }
        guard denominator > 1e-9 else { return nil }
        return numerator / denominator
    }
}
