import UIKit

/// 管理表盘原图与特写裁剪图的沙盒文件存储、方向矫正及内存缓存
final class PhotoStorageService {
    static let shared = PhotoStorageService()

    private let cache = NSCache<NSString, UIImage>()
    private let folderName = "WatchPhotos"

    private init() {
        cache.countLimit = 120
    }

    private var directoryURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent(folderName, isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    /// 将相机输出的带 EXIF 旋转方向的 UIImage 统一渲染为正向（.up），防止裁剪坐标旋转错位
    static func normalizeOrientation(_ image: UIImage, maxPixelDimension: CGFloat = 2200) -> UIImage {
        let originalSize = image.size
        guard originalSize.width > 0, originalSize.height > 0 else { return image }

        let maxSide = max(originalSize.width, originalSize.height)
        let scaleFactor = maxSide > maxPixelDimension ? (maxPixelDimension / maxSide) : 1.0
        let targetSize = CGSize(
            width: round(originalSize.width * scaleFactor),
            height: round(originalSize.height * scaleFactor)
        )

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1.0
        format.opaque = true

        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    /// 根据归一化裁剪框生成高清正方形表盘特写图
    static func cropDialCloseup(
        from uprightImage: UIImage,
        cropRect: NormalizedCropRect,
        outputDimension: CGFloat = 760
    ) -> UIImage {
        let clamped = cropRect.clamped()
        let imgW = uprightImage.size.width
        let imgH = uprightImage.size.height
        guard imgW > 1, imgH > 1 else { return uprightImage }

        let pixelRect = CGRect(
            x: clamped.x * imgW,
            y: clamped.y * imgH,
            width: clamped.width * imgW,
            height: clamped.height * imgH
        ).integral

        let targetSize = CGSize(width: outputDimension, height: outputDimension)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1.0
        format.opaque = true

        // 取裁剪框中心按 Aspect Fill 铺满正方形，保证表盘圆润不变形
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { _ in
            UIColor.black.setFill()
            UIBezierPath(rect: CGRect(origin: .zero, size: targetSize)).fill()

            if let cgImg = uprightImage.cgImage?.cropping(to: pixelRect) {
                let cropped = UIImage(cgImage: cgImg)
                let srcSize = cropped.size
                let fillScale = max(targetSize.width / max(srcSize.width, 1), targetSize.height / max(srcSize.height, 1))
                let drawW = srcSize.width * fillScale
                let drawH = srcSize.height * fillScale
                let drawRect = CGRect(
                    x: (targetSize.width - drawW) / 2.0,
                    y: (targetSize.height - drawH) / 2.0,
                    width: drawW,
                    height: drawH
                )
                cropped.draw(in: drawRect)
            } else {
                uprightImage.draw(in: CGRect(origin: .zero, size: targetSize))
            }
        }
    }

    /// 保存原图与表盘特写图，返回两个文件名
    func savePhotoPair(
        uprightFullImage: UIImage,
        cropRect: NormalizedCropRect
    ) throws -> (fullFilename: String, closeupFilename: String) {
        let baseID = UUID().uuidString
        let fullName = "\(baseID)_full.jpg"
        let closeupName = "\(baseID)_closeup.jpg"

        let closeupImage = Self.cropDialCloseup(from: uprightFullImage, cropRect: cropRect)

        guard let fullData = uprightFullImage.jpegData(compressionQuality: 0.88),
              let closeupData = closeupImage.jpegData(compressionQuality: 0.90) else {
            throw NSError(domain: "PhotoStorageService", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法编码表盘照片"])
        }

        let fullURL = directoryURL.appendingPathComponent(fullName)
        let closeupURL = directoryURL.appendingPathComponent(closeupName)

        try fullData.write(to: fullURL, options: .atomic)
        try closeupData.write(to: closeupURL, options: .atomic)

        cache.setObject(uprightFullImage, forKey: fullName as NSString)
        cache.setObject(closeupImage, forKey: closeupName as NSString)

        return (fullName, closeupName)
    }

    /// 重新裁剪并覆盖某次拍摄的表盘特写图
    @discardableResult
    func regenerateCloseup(
        fullFilename: String,
        closeupFilename: String,
        newCropRect: NormalizedCropRect
    ) -> UIImage? {
        guard let fullImg = loadImage(filename: fullFilename) else { return nil }
        let newCloseup = Self.cropDialCloseup(from: fullImg, cropRect: newCropRect)
        if let data = newCloseup.jpegData(compressionQuality: 0.90) {
            let url = directoryURL.appendingPathComponent(closeupFilename)
            try? data.write(to: url, options: .atomic)
            cache.setObject(newCloseup, forKey: closeupFilename as NSString)
        }
        return newCloseup
    }

    func loadImage(filename: String?) -> UIImage? {
        guard let filename, !filename.isEmpty else { return nil }
        if let cached = cache.object(forKey: filename as NSString) {
            return cached
        }
        let url = directoryURL.appendingPathComponent(filename)
        guard let data = try? Data(contentsOf: url),
              let img = UIImage(data: data) else {
            return nil
        }
        cache.setObject(img, forKey: filename as NSString)
        return img
    }

    func deleteSnapshotFiles(_ snapshot: WatchSnapshot) {
        deleteFile(named: snapshot.fullPhotoFilename)
        deleteFile(named: snapshot.closeupPhotoFilename)
    }

    func deleteSessionFiles(_ session: TrackingSession) {
        for snap in session.snapshots {
            deleteSnapshotFiles(snap)
        }
    }

    private func deleteFile(named filename: String) {
        guard !filename.isEmpty else { return }
        cache.removeObject(forKey: filename as NSString)
        let url = directoryURL.appendingPathComponent(filename)
        try? FileManager.default.removeItem(at: url)
    }
}
