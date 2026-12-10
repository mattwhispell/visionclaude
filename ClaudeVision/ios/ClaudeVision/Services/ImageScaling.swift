import UIKit

enum ImageScaling {
    /// JPEG of `image` with its longest side at most `maxDimension` points (never upscaled).
    static func jpeg(_ image: UIImage, maxDimension: CGFloat, quality: CGFloat) -> Data? {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > 0 else { return nil }
        if longest <= maxDimension { return image.jpegData(compressionQuality: quality) }
        let scale = maxDimension / longest
        let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return resized.jpegData(compressionQuality: quality)
    }

    /// Re-encodes JPEG data smaller (e.g. a transcript thumbnail).
    static func jpeg(_ data: Data, maxDimension: CGFloat, quality: CGFloat) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        return jpeg(image, maxDimension: maxDimension, quality: quality)
    }
}
