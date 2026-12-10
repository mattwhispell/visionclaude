import UIKit

/// Image downscaling with Core Graphics only, so it's safe off the main thread (camera callbacks).
enum ImageScaling {
    /// JPEG of `image` with its longest side at most `maxDimension` pixels (never upscaled).
    static func jpeg(_ image: UIImage, maxDimension: CGFloat, quality: CGFloat) -> Data? {
        guard let cgImage = image.cgImage else { return image.jpegData(compressionQuality: quality) }
        let width = CGFloat(cgImage.width), height = CGFloat(cgImage.height)
        let longest = max(width, height)
        guard longest > 0 else { return nil }
        if longest <= maxDimension { return image.jpegData(compressionQuality: quality) }

        let scale = maxDimension / longest
        let targetWidth = Int((width * scale).rounded()), targetHeight = Int((height * scale).rounded())
        guard let context = CGContext(
            data: nil, width: targetWidth, height: targetHeight, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return image.jpegData(compressionQuality: quality) }
        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        guard let scaled = context.makeImage() else { return image.jpegData(compressionQuality: quality) }
        return UIImage(cgImage: scaled, scale: 1, orientation: image.imageOrientation).jpegData(compressionQuality: quality)
    }

    /// Re-encodes JPEG data smaller (e.g. a transcript thumbnail).
    static func jpeg(_ data: Data, maxDimension: CGFloat, quality: CGFloat) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        return jpeg(image, maxDimension: maxDimension, quality: quality)
    }
}
