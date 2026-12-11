import UIKit

/// How sharp a frame is: the variance of a Laplacian over a small grayscale copy. Shaky glasses
/// frames score low; a snapshot picks the sharpest of the frames it sees in a short window.
enum Sharpness {
    /// Above this a frame is sharp enough to send without looking at more.
    static let sharpEnough: Double = 120
    /// How long a snapshot keeps looking for a sharper frame after the first usable one.
    static let pickWindow: TimeInterval = 0.7
    /// Longest side of the grayscale copy that's measured.
    static let sampleSize = 320

    /// The score of an image, or nil if it can't be read.
    static func score(_ image: UIImage) -> Double? {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width, height = cgImage.height
        guard width > 2, height > 2 else { return nil }
        let scale = min(1, Double(sampleSize) / Double(max(width, height)))
        let w = max(3, Int(Double(width) * scale)), h = max(3, Int(Double(height) * scale))
        var pixels = [UInt8](repeating: 0, count: w * h)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        return laplacianVariance(pixels, width: w, height: h)
    }

    /// Variance of the 4-neighbour Laplacian over the inside of a grayscale image (row-major).
    static func laplacianVariance(_ pixels: [UInt8], width: Int, height: Int) -> Double {
        guard width > 2, height > 2, pixels.count >= width * height else { return 0 }
        var sum = 0.0, sumSquares = 0.0
        var count = 0
        for y in 1..<(height - 1) {
            let row = y * width
            for x in 1..<(width - 1) {
                let i = row + x
                let center = Int(pixels[i]) * 4
                let around = Int(pixels[i - 1]) + Int(pixels[i + 1]) + Int(pixels[i - width]) + Int(pixels[i + width])
                let value = Double(around - center)
                sum += value
                sumSquares += value * value
                count += 1
            }
        }
        guard count > 0 else { return 0 }
        let mean = sum / Double(count)
        return sumSquares / Double(count) - mean * mean
    }
}
