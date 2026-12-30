import SwiftUI

/// 高级制表深色金属美学主题与格式化工具
enum HorologyTheme {
    /// 深邃表盘炭黑背景
    static let background = Color(red: 0.06, green: 0.07, blue: 0.09)
    /// 卡片金属拉丝深灰底色
    static let cardBackground = Color(red: 0.11, green: 0.12, blue: 0.16)
    /// 次级内嵌面板底色
    static let elevatedBackground = Color(red: 0.15, green: 0.17, blue: 0.22)
    /// 香槟金主题强调色（指针 / 刻度 / 主按钮）
    static let champagneGold = Color(red: 0.85, green: 0.70, blue: 0.36)
    /// 柔和暖金边框
    static let subtleGoldBorder = Color(red: 0.85, green: 0.70, blue: 0.36).opacity(0.28)
    /// 精致银白细描边
    static let hairlineBorder = Color.white.opacity(0.09)
    /// 天文台荧光绿（夜光 Super-LumiNova 色调）
    static let lumeGreen = Color(red: 0.24, green: 0.88, blue: 0.64)
    /// 警示橙（如超过 10 天间隔提示）
    static let amberWarning = Color(red: 0.96, green: 0.66, blue: 0.23)

    /// 格式化日差，如 "+1.8 秒/天" 或 "-0.4 秒/天"
    static func formatDailyRate(_ rate: Double, unit: String = "秒/天") -> String {
        if abs(rate) < 0.05 {
            return "0.0 \(unit)"
        }
        return String(format: "%+.1f %@", rate, unit)
    }

    /// 格式化累计误差，如 "+4.5 秒" 或 "-2.0 秒"
    static func formatDriftSeconds(_ seconds: Double) -> String {
        if abs(seconds) < 0.05 {
            return "0.0 秒"
        }
        return String(format: "%+.1f 秒", seconds)
    }

    /// 格式化测算跨度时长，如 "2.6 天" 或 "14.5 小时" 或 "28 分钟"
    static func formatDuration(seconds: Double) -> String {
        let absSec = max(0, seconds)
        if absSec >= 86400.0 {
            return String(format: "%.1f 天", absSec / 86400.0)
        } else if absSec >= 3600.0 {
            return String(format: "%.1f 小时", absSec / 3600.0)
        } else if absSec >= 60.0 {
            return String(format: "%.0f 分钟", absSec / 60.0)
        } else {
            return String(format: "%.0f 秒", absSec)
        }
    }

    static let dateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static let shortDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy年MM月dd日 HH:mm"
        return f
    }()

    static let atomicTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    /// 带十分之一秒的原子钟时刻显示，如 "14:23:08.4"
    static func formatAtomicTimeWithTenths(_ date: Date) -> String {
        let base = atomicTimeFormatter.string(from: date)
        let frac = date.timeIntervalSince1970 - floor(date.timeIntervalSince1970)
        let tenth = min(9, max(0, Int(frac * 10.0)))
        return "\(base).\(tenth)"
    }
}
