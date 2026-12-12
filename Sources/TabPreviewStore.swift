import ImageIO
import UIKit

/// 标签缩略图落盘。
///
/// Edge 那种「杀进程重开，标签页里还显示上次那一页」靠的就是这个：
/// 缩略图存一份到磁盘，重开后先从磁盘取出来填上，点进去仍然按原地址重新加载。
enum TabPreviewStore {
    private static var folderURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TabPreviews", isDirectory: true)
    }

    /// 标签卡上只显示 112pt 高的小图，整屏快照（3 倍图约 12MB/张）留在内存里太浪费。
    /// 存盘和放进内存的都是长边 600 像素以内的缩小版。
    private static let maxPixelSize: CGFloat = 600

    /// 缩小后存盘，并把缩小版交回去，调用方拿它放进内存。
    @discardableResult
    static func save(_ image: UIImage, for id: UUID) -> UIImage {
        let small = downscaled(image)
        let folder = folderURL
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let data = small.jpegData(compressionQuality: 0.72) else { return small }
        try? data.write(to: fileURL(for: id), options: .atomic)
        return small
    }

    static func load(for id: UUID) -> UIImage? {
        // 以前存的是整屏原图，读的时候也按缩小尺寸解码，不把大图整张解进内存。
        let url = fileURL(for: id)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    /// 长边超过 maxPixelSize 的图按比例缩小（scale 1）。已经够小就原样返回。
    static func downscaled(_ image: UIImage) -> UIImage {
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        let longest = max(pixelWidth, pixelHeight)
        guard longest > maxPixelSize, pixelWidth > 0, pixelHeight > 0 else { return image }
        let ratio = maxPixelSize / longest
        let target = CGSize(width: (pixelWidth * ratio).rounded(), height: (pixelHeight * ratio).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    static func loadAll(for ids: [UUID]) -> [UUID: UIImage] {
        var result: [UUID: UIImage] = [:]
        for id in ids {
            if let image = load(for: id) {
                result[id] = image
            }
        }
        return result
    }

    /// 删掉已经不存在的标签的缩略图，别让缓存无限涨。
    static func prune(keeping ids: Set<UUID>) {
        let folder = folderURL
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
            return
        }
        let keep = Set(ids.map { $0.uuidString + ".jpg" })
        for file in files where !keep.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func fileURL(for id: UUID) -> URL {
        folderURL.appendingPathComponent(id.uuidString + ".jpg")
    }
}
