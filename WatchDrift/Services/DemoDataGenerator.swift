import Foundation
import SwiftData
import UIKit

/// 生成示例腕表走时测算数据（包含真实渲染的表盘照片），方便首次编译后快速预览多日趋势图与首页卡片效果
enum DemoDataGenerator {
    @MainActor
    static func insertSampleRecords(into context: ModelContext, referenceNow: Date) throws {
        // 示例 1：劳力士 探险家型 II（已完成 3 天 4 次拍摄，平均日差 +1.8 s/d）
        let rolexArchive = WatchArchive(
            name: "劳力士 探险家型 II",
            brand: "劳力士 Rolex",
            modelReference: "Explorer II · Ref. 226570 极地白盘",
            caliberNote: "Cal. 3285 自动上链机芯",
            createdAt: referenceNow.addingTimeInterval(-3.2 * 86400)
        )
        context.insert(rolexArchive)

        let rolexSession = TrackingSession(
            title: "劳力士 探险家型 II",
            subtitle: "Explorer II · Ref. 226570",
            createdAt: referenceNow.addingTimeInterval(-3.0 * 86400),
            updatedAt: referenceNow.addingTimeInterval(-0.2 * 86400),
            notes: "日常通勤佩戴测算",
            watchArchive: rolexArchive
        )
        context.insert(rolexSession)

        let startAtomic = referenceNow.addingTimeInterval(-3.0 * 86400)
        let baseDial = DialTime(from: startAtomic).adding(seconds: 2.0)

        let sampleOffsetsDaysAndDrift: [(days: Double, cumulativeDrift: Double, note: String)] = [
            (0.0, 0.0, "满链设定起点"),
            (1.0, 1.9, "佩戴一天"),
            (2.0, 3.5, "夜间表盘朝上平放"),
            (2.8, 5.0, "第三天复测")
        ]

        let crop = NormalizedCropRect(x: 0.16, y: 0.22, width: 0.68, height: 0.52)

        for item in sampleOffsetsDaysAndDrift {
            let snapDate = startAtomic.addingTimeInterval(item.days * 86400.0)
            let snapDial = baseDial.adding(seconds: item.days * 86400.0 + item.cumulativeDrift)
            let img = WatchCameraManager.renderSyntheticExplorerDial(dialTime: snapDial)
            let files = try PhotoStorageService.shared.savePhotoPair(uprightFullImage: img, cropRect: crop)

            let snap = WatchSnapshot(
                capturedAtAtomic: snapDate,
                deviceClockOffsetSeconds: 0.012,
                isNTPSynced: true,
                dialTime: snapDial,
                fullPhotoFilename: files.fullFilename,
                closeupPhotoFilename: files.closeupFilename,
                cropRect: crop,
                aiNote: "示例数据",
                userNote: item.note
            )
            snap.session = rolexSession
            rolexSession.snapshots.append(snap)
            rolexArchive.coverCloseupFilename = files.closeupFilename
            context.insert(snap)
        }

        // 示例 2：一条仅拍了起始照片、尚未拍摄第 2 张照片计算误差的记录（展示首页「拍摄表盘计算误差」交互态）
        let pendingStart = referenceNow.addingTimeInterval(-0.4 * 86400)
        let pendingDial = DialTime(from: pendingStart)
        let pendingImg = WatchCameraManager.renderSyntheticExplorerDial(dialTime: pendingDial)
        let pendingFiles = try PhotoStorageService.shared.savePhotoPair(uprightFullImage: pendingImg, cropRect: crop)

        let pendingSession = TrackingSession(
            title: "劳力士 探险家型 II",
            subtitle: "消磁保养后新一轮基准测试",
            createdAt: pendingStart,
            updatedAt: pendingStart,
            notes: "等待拍摄第 2 张表盘解算误差",
            watchArchive: rolexArchive
        )
        context.insert(pendingSession)

        let pendingSnap = WatchSnapshot(
            capturedAtAtomic: pendingStart,
            deviceClockOffsetSeconds: 0.008,
            isNTPSynced: true,
            dialTime: pendingDial,
            fullPhotoFilename: pendingFiles.fullFilename,
            closeupPhotoFilename: pendingFiles.closeupFilename,
            cropRect: crop,
            aiNote: "示例起始照片",
            userNote: "起始基准"
        )
        pendingSnap.session = pendingSession
        pendingSession.snapshots.append(pendingSnap)
        context.insert(pendingSnap)

        try context.save()
    }
}
