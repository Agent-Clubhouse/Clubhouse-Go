import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Prepares a picked image for the desktop in one ImageIO pass: the EXIF orientation is applied to the pixels,
/// the long edge is capped, and the result is re-encoded from bare pixels, so no EXIF, GPS or other metadata
/// leaves the phone. Photos become JPEG; PNG screenshots and images with transparency stay PNG.
enum CompanionImageProcessor {
    static let maximumPixelLength = 2048
    static let jpegQuality = 0.8
    /// Larger picks are refused before decoding, as are images whose pixel count could exhaust memory.
    static let maximumInputBytes = 64 * 1024 * 1024
    static let maximumInputPixels = 100_000_000

    enum Failure: Error, LocalizedError, Equatable {
        case unreadable, tooLarge, unsupported
        var errorDescription: String? {
            switch self {
            case .unreadable: "That image couldn't be read."
            case .tooLarge: "That image is too large to send, even after shrinking it."
            case .unsupported: "The computer can't take images in this format."
            }
        }
    }

    static func process(_ data: Data, limits: CompanionAttachmentLimits, maximumPixelLength: Int = maximumPixelLength) throws -> CompanionImageAttachment {
        guard !data.isEmpty, data.count <= maximumInputBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= maximumInputPixels / height else { throw Failure.unreadable }
        let type = (CGImageSourceGetType(source) as String?).flatMap(UTType.init)
        let isHEIC = type.map { $0.conforms(to: .heic) || $0.conforms(to: .heif) } ?? false
        let isPNG = type?.conforms(to: .png) ?? false
        let hasAlpha = properties[kCGImagePropertyHasAlpha] as? Bool ?? false
        // Animated GIFs stay animated when the desktop accepts GIFs (#1031). Frames are re-encoded from bare
        // pixels with only delay and loop count, so no metadata leaves the phone. Too large → the still path below.
        if type?.conforms(to: .gif) == true, CGImageSourceGetCount(source) > 1, limits.imageTypes.contains("image/gif"),
           let animated = animatedGIF(source, width: width, height: height, maximumPixelLength: maximumPixelLength, maxBytes: limits.maxImageBytes) {
            return animated
        }
        // Screenshots are PNG and stay sharp as PNG. HEIC always becomes JPEG, which every desktop can read.
        var mimeType = !isHEIC && (isPNG || hasAlpha) ? "image/png" : "image/jpeg"
        if !limits.imageTypes.contains(mimeType) { mimeType = mimeType == "image/png" ? "image/jpeg" : "image/png" }
        guard limits.imageTypes.contains(mimeType) else { throw Failure.unsupported }

        var length = min(maximumPixelLength, max(width, height))
        var quality = jpegQuality
        for _ in 0..<12 {
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: length
            ] as CFDictionary) else { throw Failure.unreadable }
            let encoded = try encode(image, mimeType: mimeType, quality: quality)
            if encoded.count <= limits.maxImageBytes {
                return CompanionImageAttachment(bytes: CompanionImageBytes(encoded), mimeType: mimeType, width: image.width, height: image.height)
            }
            // Over the desktop's limit: lower JPEG quality a little first, then shrink.
            if mimeType == "image/jpeg", quality > 0.55 { quality -= 0.1; continue }
            if mimeType == "image/png", limits.imageTypes.contains("image/jpeg"), length <= 1024 { mimeType = "image/jpeg"; continue }
            length = Int(Double(length) * 0.75)
            guard length >= 64 else { break }
        }
        throw Failure.tooLarge
    }

    /// Processes several images off the main thread. `problem` describes any that couldn't be added, counting
    /// `alreadyFailed` items whose bytes never loaded.
    static func processAll(_ sources: [Data], limits: CompanionAttachmentLimits, alreadyFailed: Int = 0) async -> (images: [CompanionImageAttachment], problem: String?) {
        // Decoding and re-encoding full-size photos stays off the main thread.
        let results = await Task.detached(priority: .userInitiated) {
            sources.map { data in Result<CompanionImageAttachment, Error>(catching: { try process(data, limits: limits) }) }
        }.value
        let failures = results.compactMap { result -> Error? in if case .failure(let error) = result { error } else { nil } }
        var problem: String?
        if let failure = failures.first ?? (alreadyFailed > 0 ? Failure.unreadable : nil) {
            let count = failures.count + alreadyFailed
            problem = count == 1 ? failure.localizedDescription : "\(count) images couldn't be added. \(failure.localizedDescription)"
        }
        return (results.compactMap { try? $0.get() }, problem)
    }

    static let maximumAnimatedFrames = 240

    /// One frame decoded at a time; shrinks the long edge until the GIF fits `maxBytes`, or gives up.
    private static func animatedGIF(_ source: CGImageSource, width: Int, height: Int, maximumPixelLength: Int, maxBytes: Int) -> CompanionImageAttachment? {
        let count = CGImageSourceGetCount(source)
        guard count <= maximumAnimatedFrames else { return nil }
        var length = min(maximumPixelLength, max(width, height))
        while length >= 64 {
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(output, UTType.gif.identifier as CFString, count, nil) else { return nil }
            CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
            var size: (Int, Int)?
            for index in 0..<count {
                guard let frame = CGImageSourceCreateThumbnailAtIndex(source, index, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: length
                ] as CFDictionary) else { return nil }
                size = size ?? (frame.width, frame.height)
                let delay = CompanionAnimatedImage.delay(source, at: index)
                CGImageDestinationAddImage(destination, frame, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary)
            }
            guard CGImageDestinationFinalize(destination), let size else { return nil }
            if output.length <= maxBytes {
                return CompanionImageAttachment(bytes: CompanionImageBytes(output as Data), mimeType: "image/gif", width: size.0, height: size.1)
            }
            length = Int(Double(length) * 0.75)
        }
        return nil
    }

    private static func encode(_ image: CGImage, mimeType: String, quality: Double) throws -> Data {
        let output = NSMutableData()
        let type = mimeType == "image/png" ? UTType.png : UTType.jpeg
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else { throw Failure.unsupported }
        // Only the pixels and the compression setting: no properties are copied from the source.
        let options: [CFString: Any] = mimeType == "image/png" ? [:] : [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure.unreadable }
        return output as Data
    }
}
