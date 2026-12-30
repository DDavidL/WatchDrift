import Foundation
import SwiftData

/// 腕表归档（表盒）：将同一枚机械表的多轮测算记录汇总归档对比
@Model
final class WatchArchive {
    @Attribute(.unique) var id: UUID
    var name: String
    var brand: String
    var modelReference: String
    var caliberNote: String
    var createdAt: Date
    var coverCloseupFilename: String?

    @Relationship(deleteRule: .nullify, inverse: \TrackingSession.watchArchive)
    var sessions: [TrackingSession]

    init(
        id: UUID = UUID(),
        name: String,
        brand: String = "",
        modelReference: String = "",
        caliberNote: String = "",
        createdAt: Date = Date(),
        coverCloseupFilename: String? = nil
    ) {
        self.id = id
        self.name = name
        self.brand = brand
        self.modelReference = modelReference
        self.caliberNote = caliberNote
        self.createdAt = createdAt
        self.coverCloseupFilename = coverCloseupFilename
        self.sessions = []
    }

    /// 按最近活跃时间倒序排列该表的所有测算记录
    var sortedSessions: [TrackingSession] {
        sessions.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// 已有有效误差结果（≥2 张照片）的测算轮次
    var completedReports: [SessionDriftReport] {
        sortedSessions.compactMap(\.driftReport)
    }

    /// 历史多轮测算的平均日差（按有效轮次均值，秒/天）
    var historicalAverageDailyRate: Double? {
        let reports = completedReports
        guard !reports.isEmpty else { return nil }
        let sum = reports.reduce(0.0) { $0 + $1.overallDailyRate }
        return sum / Double(reports.count)
    }

    /// 最新一张表盘特写文件名
    var latestCloseupFilename: String? {
        sortedSessions.first?.displayCloseupFilename ?? coverCloseupFilename
    }
}

/// 单条走时误差测算记录（包含 1 张起始表盘照片 + 后续 N 张测差照片）
@Model
final class TrackingSession {
    @Attribute(.unique) var id: UUID
    /// 记录标题（例如 AI 识别的“劳力士 探险家型 II”）
    var title: String
    /// 副标题或型号补充（如“Rolex Explorer II · Ref. 226570”）
    var subtitle: String
    var createdAt: Date
    var updatedAt: Date
    var notes: String

    var watchArchive: WatchArchive?

    @Relationship(deleteRule: .cascade, inverse: \WatchSnapshot.session)
    var snapshots: [WatchSnapshot]

    init(
        id: UUID = UUID(),
        title: String,
        subtitle: String = "",
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        notes: String = "",
        watchArchive: WatchArchive? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.notes = notes
        self.watchArchive = watchArchive
        self.snapshots = []
    }

    /// 按原子钟拍摄时间升序排列的所有采样点
    var sortedSnapshots: [WatchSnapshot] {
        snapshots.sorted { $0.capturedAtAtomic < $1.capturedAtAtomic }
    }

    /// 起始基准照片（第 1 张）
    var baselineSnapshot: WatchSnapshot? {
        sortedSnapshots.first
    }

    /// 最新一次拍摄照片
    var latestSnapshot: WatchSnapshot? {
        sortedSnapshots.last
    }

    /// 起始日期（以第 1 张照片拍摄时刻为准）
    var startDate: Date {
        baselineSnapshot?.capturedAtAtomic ?? createdAt
    }

    /// 首页及卡片展示用的表盘特写（优先展示最新一次拍摄的表盘特写，若无则取起始特写）
    var displayCloseupFilename: String? {
        latestSnapshot?.closeupPhotoFilename ?? baselineSnapshot?.closeupPhotoFilename
    }

    /// 是否已拍摄至少 2 张照片从而可解算误差
    var hasDriftMeasurement: Bool {
        snapshots.count >= 2
    }

    /// 实时计算当前记录的走时误差报告（仅 ≥2 张照片时非空）
    var driftReport: SessionDriftReport? {
        DriftCalculator.evaluate(snapshots: sortedSnapshots)
    }

    /// 计算某个时刻距离本记录上一张照片经过的天数
    func daysSinceLatestSnapshot(at referenceDate: Date) -> Double? {
        guard let latest = latestSnapshot else { return nil }
        return referenceDate.timeIntervalSince(latest.capturedAtAtomic) / 86400.0
    }
}

/// 单次表盘拍摄采样点
@Model
final class WatchSnapshot {
    @Attribute(.unique) var id: UUID
    /// 经网络原子钟（NTP）校准后的快门拍摄时刻
    var capturedAtAtomic: Date
    /// 拍摄时手机本地时钟相对原子钟的偏差（秒）
    var deviceClockOffsetSeconds: Double
    /// 拍摄时是否已完成网络原子钟同步
    var isNTPSynced: Bool

    /// 表盘显示的 12 小时制时、分、秒
    var dialHour: Int
    var dialMinute: Int
    var dialSecond: Double

    /// 沙盒保存的高清原图文件名
    var fullPhotoFilename: String
    /// 沙盒保存的表盘特写裁剪图文件名
    var closeupPhotoFilename: String

    /// 归一化表盘裁剪框坐标（便于后续重新微调特写区域）
    var cropX: Double
    var cropY: Double
    var cropWidth: Double
    var cropHeight: Double

    /// AI 原始识别备注
    var aiNote: String
    /// 用户备注（如“平放表盘朝上”、“满链”）
    var userNote: String

    var session: TrackingSession?

    init(
        id: UUID = UUID(),
        capturedAtAtomic: Date,
        deviceClockOffsetSeconds: Double = 0.0,
        isNTPSynced: Bool = false,
        dialTime: DialTime,
        fullPhotoFilename: String,
        closeupPhotoFilename: String,
        cropRect: NormalizedCropRect = .centeredDefault,
        aiNote: String = "",
        userNote: String = ""
    ) {
        self.id = id
        self.capturedAtAtomic = capturedAtAtomic
        self.deviceClockOffsetSeconds = deviceClockOffsetSeconds
        self.isNTPSynced = isNTPSynced
        self.dialHour = dialTime.hour12
        self.dialMinute = dialTime.minute
        self.dialSecond = dialTime.second
        self.fullPhotoFilename = fullPhotoFilename
        self.closeupPhotoFilename = closeupPhotoFilename
        self.cropX = cropRect.x
        self.cropY = cropRect.y
        self.cropWidth = cropRect.width
        self.cropHeight = cropRect.height
        self.aiNote = aiNote
        self.userNote = userNote
    }

    var dialTime: DialTime {
        get { DialTime(hour: dialHour, minute: dialMinute, second: dialSecond) }
        set {
            dialHour = newValue.hour12
            dialMinute = newValue.minute
            dialSecond = newValue.second
        }
    }

    var cropRect: NormalizedCropRect {
        get { NormalizedCropRect(x: cropX, y: cropY, width: cropWidth, height: cropHeight) }
        set {
            let c = newValue.clamped()
            cropX = c.x
            cropY = c.y
            cropWidth = c.width
            cropHeight = c.height
        }
    }
}
