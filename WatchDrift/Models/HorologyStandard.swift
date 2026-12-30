import Foundation
import SwiftUI

/// 机械表日差精度参考标准
enum HorologyAccuracyGrade: String, Codable, Sendable {
    /// 顶级超卓天文台水准：-2.0 ~ +2.0 s/d（如 Rolex Superlative / Grand Seiko 高标）
    case superlative
    /// 瑞士官方天文台 COSC 标准：-4.0 ~ +6.0 s/d（或 METAS 0 ~ +5 s/d）
    case cosc
    /// 常规优良机械表范围：-15.0 ~ +15.0 s/d
    case standard
    /// 误差偏大：超出 ±15 s/d，建议消磁、补链或送修调校
    case needsAttention

    static func evaluate(dailyRate: Double) -> HorologyAccuracyGrade {
        if dailyRate >= -2.0 && dailyRate <= 2.0 {
            return .superlative
        } else if dailyRate >= -4.0 && dailyRate <= 6.0 {
            return .cosc
        } else if abs(dailyRate) <= 15.0 {
            return .standard
        } else {
            return .needsAttention
        }
    }

    var badgeTitle: String {
        switch self {
        case .superlative:
            return "超卓级 ±2s/d"
        case .cosc:
            return "COSC 天文台达标"
        case .standard:
            return "日常正常范围"
        case .needsAttention:
            return "误差偏大·建议排查"
        }
    }

    var detailAdvice: String {
        switch self {
        case .superlative:
            return "走时极为精准，处于顶级超卓天文台（±2 秒/天）水准。"
        case .cosc:
            return "符合瑞士官方天文台认证（COSC -4 ~ +6 秒/天）标准。"
        case .standard:
            return "符合多数量产机械机芯的日常走时公差（±15 秒/天以内）。"
        case .needsAttention:
            return "日差超出 ±15 秒/天。若突然走快可能受磁，若持续偏慢建议观察上链动力或保养调校。"
        }
    }

    var tintColor: Color {
        switch self {
        case .superlative:
            return Color(red: 0.22, green: 0.84, blue: 0.58)
        case .cosc:
            return Color(red: 0.83, green: 0.69, blue: 0.35)
        case .standard:
            return Color(red: 0.42, green: 0.68, blue: 0.96)
        case .needsAttention:
            return Color(red: 0.96, green: 0.45, blue: 0.38)
        }
    }
}

/// 单次拍摄采样点对应的走时误差解算节点
struct SnapshotDriftPoint: Identifiable, Equatable, Sendable {
    let id: UUID
    let index: Int
    let snapshotID: UUID
    let capturedAt: Date
    let dialTime: DialTime
    /// 距离起始基准照片经过的天数
    let elapsedDaysFromStart: Double
    /// 距离上一张照片经过的秒数
    let segmentElapsedSeconds: Double
    /// 相比起始基准照片的累计走时误差（秒，正为快，负为慢）
    let cumulativeDriftSeconds: Double
    /// 相比上一张照片这一区间的走时误差（秒）
    let segmentDriftSeconds: Double
    /// 这一区间的折算日差（秒/天）；起点第 0 张为 nil
    let segmentDailyRate: Double?
    /// 截至当前采样点的整体平均日差（秒/天）；起点第 0 张为 nil
    let cumulativeDailyRate: Double?
}

/// 整条测算记录的综合走时报告
struct SessionDriftReport: Equatable, Sendable {
    /// 按拍摄时间升序排列的所有解算节点
    let points: [SnapshotDriftPoint]
    /// 总测算跨度（秒）
    let totalElapsedSeconds: Double
    /// 总累计走时误差（秒，正=快，负=慢）
    let totalDriftSeconds: Double
    /// 首尾整体平均日差（秒/天）
    let overallDailyRate: Double
    /// 多点（≥3 次拍摄）最小二乘线性回归拟合日差（秒/天）
    let regressionDailyRate: Double?
    /// 最近一次拍摄相对上一次拍摄的区间日差（秒/天）
    let latestSegmentDailyRate: Double?
    /// 精度评级
    let grade: HorologyAccuracyGrade
    /// 测算总跨度是否过短（< 30 分钟），提示读秒误差可能被放大
    let isShortIntervalWarning: Bool

    var totalElapsedDays: Double {
        totalElapsedSeconds / 86400.0
    }
}
