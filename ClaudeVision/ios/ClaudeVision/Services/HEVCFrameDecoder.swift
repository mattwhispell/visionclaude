import CoreImage
import CoreMedia
import UIKit
import VideoToolbox

/// Decodes the glasses' compressed (hvc1) video frames into images.
///
/// Uses software decoding: iOS tears down hardware decoders when the app is backgrounded
/// (phone locked), and keeping the stream alive while locked is the reason we use hvc1.
final class HEVCFrameDecoder: @unchecked Sendable {
    private let lock = NSLock()
    private let ciContext = CIContext()
    private var session: VTDecompressionSession?
    private var format: CMFormatDescription?
    /// HEVC frames depend on earlier ones, so after (re)creating the session skip to a keyframe.
    private var waitingForKeyframe = true

    func decode(_ sample: CMSampleBuffer) -> UIImage? {
        lock.lock()
        defer { lock.unlock() }

        guard let sampleFormat = CMSampleBufferGetFormatDescription(sample) else { return nil }
        if session == nil || !(format.map { CMFormatDescriptionEqual($0, otherFormatDescription: sampleFormat) } ?? false) {
            reset()
            createSession(for: sampleFormat)
        }
        guard let session else { return nil }

        if waitingForKeyframe {
            guard Self.isKeyframe(sample) else { return nil }
            waitingForKeyframe = false
        }

        // flags: [] decodes synchronously, so the handler runs before DecodeFrame returns.
        nonisolated(unsafe) var pixelBuffer: CVPixelBuffer?
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            status, _, imageBuffer, _, _ in
            if status == noErr { pixelBuffer = imageBuffer }
        }
        guard status == noErr, let pixelBuffer else {
            print("[RayBan] Frame decode failed (\(status)), waiting for next keyframe")
            reset()
            return nil
        }

        let rect = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        guard let cgImage = ciContext.createCGImage(CIImage(cvPixelBuffer: pixelBuffer), from: rect) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    private func createSession(for sampleFormat: CMFormatDescription) {
        let decoderSpec = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: false] as CFDictionary
        let outputAttrs = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary
        var newSession: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: sampleFormat,
            decoderSpecification: decoderSpec,
            imageBufferAttributes: outputAttrs,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        if status != noErr { print("[RayBan] Couldn't create video decoder (\(status))") }
        session = newSession
        format = sampleFormat
        waitingForKeyframe = true
    }

    private func reset() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
        waitingForKeyframe = true
    }

    private static func isKeyframe(_ sample: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else { return true }
        return !(first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
    }

    deinit { reset() }
}
