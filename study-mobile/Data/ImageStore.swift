import UIKit
import ImageIO

/// Stores images under `<Documents>/public/<category folder>/`, and keeps the same
/// DB path format as the old server: `/public/patients/20261201T152249_1641d81aa74c7ad2.jpg`.
enum ImageStore {
    static let publicDirName = "public"

    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static func prepareFolders() {
        for cat in PhotoCategory.allCases {
            try? FileManager.default.createDirectory(
                at: documents.appendingPathComponent(publicDirName).appendingPathComponent(cat.folder),
                withIntermediateDirectories: true)
        }
    }

    static func fileURL(forDBPath path: String) -> URL {
        let rel = path.hasPrefix("/") ? String(path.dropFirst()) : path
        return documents.appendingPathComponent(rel)
    }

    /// Saves a JPEG and returns the DB path.
    static func save(_ image: UIImage, category: PhotoCategory) throws -> String {
        let dir = documents.appendingPathComponent(publicDirName).appendingPathComponent(category.folder)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(identifier: "UTC")
        df.dateFormat = "yyyyMMdd'T'HHmmss"
        var bytes = [UInt8](repeating: 0, count: 8)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let name = "\(df.string(from: Date()))_\(hex).jpg"

        guard let data = downscaled(image, maxEdge: 3000).jpegData(compressionQuality: 0.85) else {
            throw StudyDB.DBError(message: "Không thể mã hóa ảnh")
        }
        try data.write(to: dir.appendingPathComponent(name), options: .atomic)
        return "/\(publicDirName)/\(category.folder)/\(name)"
    }

    static func delete(dbPath: String) {
        try? FileManager.default.removeItem(at: fileURL(forDBPath: dbPath))
    }

    private static func downscaled(_ image: UIImage, maxEdge: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxEdge else { return image }
        let scale = maxEdge / longest
        let newSize = CGSize(width: size.width * scale, height: size.height * scale)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: newSize, format: fmt).image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }

    // MARK: - Loading

    private static let cache = NSCache<NSString, UIImage>()

    static func thumbnail(dbPath: String, maxPixel: CGFloat) async -> UIImage? {
        let key = "\(dbPath)#\(Int(maxPixel))" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let url = fileURL(forDBPath: dbPath)
        let img: UIImage? = await Task.detached(priority: .userInitiated) {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
            return UIImage(cgImage: cg)
        }.value
        if let img { cache.setObject(img, forKey: key) }
        return img
    }

    static func fullImage(dbPath: String) async -> UIImage? {
        let url = fileURL(forDBPath: dbPath)
        return await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return UIImage(data: data)
        }.value
    }
}
