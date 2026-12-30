import Foundation
import CoreGraphics

/// 表示机械表表盘指针所指示的 12 小时制时间（支持 0.5 秒微调精度）
struct DialTime: Equatable, Hashable, Codable, Sendable {
    static let secondsPer12Hours: Double = 12.0 * 3600.0 // 43,200s

    /// 0...11（显示时 0 对应 12 点）
    var hour12: Int
    /// 0...59
    var minute: Int
    /// 0.0..<60.0（步进 0.5 秒）
    var second: Double

    init(hour: Int, minute: Int, second: Double) {
        let normalizedHour = ((hour % 12) + 12) % 12
        let clampedMinute = min(max(minute, 0), 59)
        let roundedSecond = (min(max(second, 0.0), 59.5) * 2.0).rounded() / 2.0
        self.hour12 = normalizedHour
        self.minute = clampedMinute
        self.second = roundedSecond >= 60.0 ? 59.5 : roundedSecond
    }

    /// 从某个标准时间初始化（默认取当前时区的 12 小时制时分秒，四舍五入到 0.5 秒）
    init(from date: Date, calendar: Calendar = .current) {
        let comps = calendar.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        let h = (comps.hour ?? 0) % 12
        let m = comps.minute ?? 0
        let sec = Double(comps.second ?? 0) + Double(comps.nanosecond ?? 0) / 1_000_000_000.0
        let roundedHalf = (sec * 2.0).rounded() / 2.0
        if roundedHalf >= 60.0 {
            self = DialTime(hour: h, minute: m, second: 0).adding(seconds: 60.0)
        } else {
            self.init(hour: h, minute: m, second: roundedHalf)
        }
    }

    /// 从 12 小时总秒数（0 ..< 43200）构造
    init(totalSecondsOn12HourDial rawSeconds: Double) {
        var mod = rawSeconds.truncatingRemainder(dividingBy: Self.secondsPer12Hours)
        if mod < 0 { mod += Self.secondsPer12Hours }
        // 四舍五入到 0.5 秒，避免浮点边界 59.9999
        var rounded = (mod * 2.0).rounded() / 2.0
        if rounded >= Self.secondsPer12Hours {
            rounded -= Self.secondsPer12Hours
        }
        let wholeMinutes = Int(rounded) / 60
        let h = (wholeMinutes / 60) % 12
        let m = wholeMinutes % 60
        let s = rounded - Double(wholeMinutes * 60)
        self.hour12 = h
        self.minute = m
        self.second = (s * 2.0).rounded() / 2.0
    }

    /// 用于 UI 展示的 1...12 小时值（0 点显示为 12）
    var displayHour: Int {
        hour12 == 0 ? 12 : hour12
    }

    /// 表盘在 12 小时周期内的秒数 [0, 43200)
    var secondsOn12HourDial: Double {
        Double(hour12 * 3600 + minute * 60) + second
    }

    /// 步进加减秒数（支持 ±0.5s, ±1s, ±60s 等，自动在 12 小时表盘内循环）
    func adding(seconds delta: Double) -> DialTime {
        DialTime(totalSecondsOn12HourDial: secondsOn12HourDial + delta)
    }

    /// 格式化输出，如 "10:08:36" 或 "10:08:36.5"
    func formatted(alwaysShowTenths: Bool = false) -> String {
        let wholeSec = Int(second.rounded(.down))
        let frac = second - Double(wholeSec)
        if alwaysShowTenths || abs(frac - 0.5) < 0.1 {
            let tenth = Int((frac * 10.0).rounded())
            return String(format: "%02d:%02d:%02d.%d", displayHour, minute, wholeSec, tenth)
        } else {
            return String(format: "%02d:%02d:%02d", displayHour, minute, wholeSec)
        }
    }
}

/// 归一化表盘特写裁剪框（坐标范围 0.0 ~ 1.0，基于正向矫正后的图像宽高）
struct NormalizedCropRect: Equatable, Codable, Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    /// 默认居中正方形裁剪框（适配相机圆形取景框）
    static let centeredDefault = NormalizedCropRect(
        x: 0.14,
        y: 0.22,
        width: 0.72,
        height: 0.56
    )

    func clamped() -> NormalizedCropRect {
        let w = min(max(width, 0.18), 1.0)
        let h = min(max(height, 0.18), 1.0)
        let cx = min(max(x, 0.0), 1.0 - w)
        let cy = min(max(y, 0.0), 1.0 - h)
        return NormalizedCropRect(x: cx, y: cy, width: w, height: h)
    }

    /// 由归一化圆心与半径生成带表圈留白的特写裁剪区域
    static func fromCenter(cx: Double, cy: Double, radius: Double, imageAspectRatio: Double) -> NormalizedCropRect {
        // 留出 18% 表圈与表耳边缘，让表盘特写更具高级腕表质感
        let paddedRadius = min(max(radius * 1.18, 0.16), 0.49)
        let widthNorm = min(paddedRadius * 2.0, 1.0)
        // 保持在像素空间接近正方形（imageAspectRatio = width / height）
        let heightNorm = min(widthNorm * max(imageAspectRatio, 0.4), 1.0)
        let originX = cx - widthNorm / 2.0
        let originY = cy - heightNorm / 2.0
        return NormalizedCropRect(x: originX, y: originY, width: widthNorm, height: heightNorm).clamped()
    }
}
