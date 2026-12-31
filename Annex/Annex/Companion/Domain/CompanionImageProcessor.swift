import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Prepares picked images for the desktop using its negotiated byte and format limits.
nonisolated enum CompanionImageProcessor {
    static let maximumInputBytes = 25 * 1024 * 1024
    static let maximumInputDimension = 32_768
    // Full-resolution fitting can require a decoded bitmap even for a small compressed source.
    static let maximumInputPixels = 32 * 1024 * 1024

    enum Failure: Error, LocalizedError, Equatable {
        case unreadable, sourceTooLarge, tooLarge, unsupported
        var errorDescription: String? {
            switch self {
            case .unreadable: "That image couldn't be read."
            case .sourceTooLarge: "Choose an image that's 25 MiB or smaller."
            case .tooLarge: "That image is too large to send, even after shrinking it."
            case .unsupported: "The computer can't take images in this format."
            }
        }
    }

    private enum Container: String {
        case png = "image/png"
        case jpeg = "image/jpeg"
        case gif = "image/gif"
        case webp = "image/webp"
        case heif = "image/heif"

        func matches(_ type: String) -> Bool {
            switch self {
            case .png: type == UTType.png.identifier
            case .jpeg: type == UTType.jpeg.identifier
            case .gif: type == UTType.gif.identifier
            case .webp: type == UTType.webP.identifier
            case .heif: [UTType.heic.identifier, UTType.heif.identifier, "public.heics", "public.heifs"].contains(type)
            }
        }

        // ImageIO may decode a partial raster and report success even if the container ends early.
        func hasCompleteFraming(_ data: Data) -> Bool {
            switch self {
            case .png: data.suffix(12).elementsEqual([0, 0, 0, 0, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82])
            case .jpeg: data.suffix(2).elementsEqual([0xFF, 0xD9])
            case .gif: data.last == 0x3B
            case .webp:
                data.withUnsafeBytes { bytes in
                    let riffSize = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
                    return Int(riffSize) == bytes.count - 8
                }
            case .heif: true
            }
        }

        private static let heifBrands = Set(["heic", "heix", "hevc", "hevx", "heim", "heis", "hevm", "hevs", "mif1", "msf1"]
            .map { $0.utf8.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } })

        static func sniff(_ data: Data) -> Self? {
            if data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return .png }
            if data.starts(with: [0xFF, 0xD8, 0xFF]) { return .jpeg }
            if data.starts(with: "GIF87a".utf8) || data.starts(with: "GIF89a".utf8) { return .gif }
            if data.starts(with: "RIFF".utf8), data.dropFirst(8).starts(with: "WEBP".utf8) { return .webp }
            guard data.count >= 16, data.dropFirst(4).starts(with: "ftyp".utf8) else { return nil }
            return data.withUnsafeBytes { bytes in
                let size = UInt32(bigEndian: bytes.loadUnaligned(as: UInt32.self))
                var headerSize = 8
                var boxSize = UInt64(size)
                if size == 1 {
                    guard bytes.count >= 24 else { return nil }
                    headerSize = 16
                    boxSize = UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
                }
                guard boxSize >= headerSize + 8, boxSize <= bytes.count, boxSize.isMultiple(of: 4) else { return nil }

                func isHEIFBrand(at offset: Int) -> Bool {
                    heifBrands.contains(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
                }

                // The major brand precedes the minor version and the list of compatible brands.
                if isHEIFBrand(at: headerSize) { return .heif }
                return stride(from: headerSize + 8, to: Int(boxSize), by: 4).contains(where: isHEIFBrand) ? .heif : nil
            }
        }
    }

    /// Decodes one frame scaled to `maxPixelSize`, optionally applying EXIF orientation and eager caching.
    nonisolated static func thumbnail(_ source: CGImageSource, at index: Int = 0, maxPixelSize: Int,
                                      transform: Bool = true, cacheImmediately: Bool = true) -> CGImage? {
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        if transform { options[kCGImageSourceCreateThumbnailWithTransform] = true }
        if cacheImmediately { options[kCGImageSourceShouldCacheImmediately] = true }
        return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
    }

    static func process(_ data: Data, limits: CompanionAttachmentLimits) throws -> CompanionImageAttachment {
        guard data.count <= maximumInputBytes else { throw Failure.sourceTooLarge }
        guard let container = Container.sniff(data), container.hasCompleteFraming(data),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let detectedType = CGImageSourceGetType(source) as String?, container.matches(detectedType),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) > 0,
              let properties = checkedProperties(source, at: 0) else { throw Failure.unreadable }

        let mayPassThrough = container != .heif && data.count <= limits.maxImageBytes
            && limits.imageTypes.contains(container.rawValue)
        var clean = !requiresCleanup(properties)
        if mayPassThrough {
            // A retained animation keeps every frame, so check later frames' headers too.
            let frameCount = CGImageSourceGetCount(source)
            for index in 1..<frameCount {
                guard let frame = checkedProperties(source, at: index) else { throw Failure.unreadable }
                if requiresCleanup(frame) { clean = false }
            }
        }

        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        let longEdge = max(width, height)
        if mayPassThrough, clean {
            try autoreleasepool {
                // ImageIO can read dimensions from incomplete pixel data. Verify the first frame decodes.
                guard thumbnail(source, maxPixelSize: min(64, longEdge)) != nil,
                      CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw Failure.unreadable }
            }
            return CompanionImageAttachment(bytes: CompanionImageBytes(data), mimeType: container.rawValue, width: width, height: height)
        }

        let allowsPNG = limits.imageTypes.contains(Container.png.rawValue)
        let allowsJPEG = limits.imageTypes.contains(Container.jpeg.rawValue)
        guard allowsPNG || allowsJPEG else { throw Failure.unsupported }

        let fullQuality = [0.92, 0.86, 0.80]
        let resizeQuality = [0.85, 0.78, 0.70]
        let full: (format: Container, attachment: CompanionImageAttachment?) = try autoreleasepool {
            guard let image = thumbnail(source, maxPixelSize: longEdge),
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw Failure.unreadable }
            let transparent = allowsPNG && hasTransparency(image)
            let preferPNG = allowsPNG && (transparent || !allowsJPEG || (container == .png && data.count <= limits.maxImageBytes))
            let format: Container = preferPNG ? .png : .jpeg
            if let fit = try fit(image, as: format, qualities: fullQuality, byteLimit: limits.maxImageBytes) {
                return (format, fit)
            }
            if preferPNG, !transparent, allowsJPEG {
                return (.jpeg, try fit(image, as: .jpeg, qualities: fullQuality, byteLimit: limits.maxImageBytes))
            }
            return (format, nil)
        }
        if let result = full.attachment { return result }

        if let result = try largestFit(source, fullLength: longEdge, as: full.format,
                                       qualities: resizeQuality, byteLimit: limits.maxImageBytes) {
            return result
        }
        if full.format == .png, allowsJPEG,
           let result = try largestFit(source, fullLength: longEdge, as: .jpeg,
                                       qualities: resizeQuality, byteLimit: limits.maxImageBytes) {
            return result
        }
        throw Failure.tooLarge
    }

    private static func checkedProperties(_ source: CGImageSource, at index: Int) -> [CFString: Any]? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              CGImageSourceGetStatusAtIndex(source, index) == .statusComplete,
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, max(width, height) <= maximumInputDimension,
              width <= maximumInputPixels / height else { return nil }
        return properties
    }

    private static let technicalEXIF = Set([
        kCGImagePropertyExifColorSpace, kCGImagePropertyExifPixelXDimension, kCGImagePropertyExifPixelYDimension,
        kCGImagePropertyExifVersion, kCGImagePropertyExifFlashPixVersion, kCGImagePropertyExifComponentsConfiguration
    ].map { $0 as String })
    private static let technicalTIFF = Set([
        kCGImagePropertyTIFFOrientation, kCGImagePropertyTIFFXResolution, kCGImagePropertyTIFFYResolution,
        kCGImagePropertyTIFFResolutionUnit
    ].map { $0 as String })

    private static func requiresCleanup(_ properties: [CFString: Any]) -> Bool {
        if let orientation = properties[kCGImagePropertyOrientation], orientation as? Int != 1 { return true }
        if properties[kCGImagePropertyGPSDictionary] != nil || properties[kCGImagePropertyExifAuxDictionary] != nil
            || properties[kCGImagePropertyIPTCDictionary] != nil || properties[kCGImageProperty8BIMDictionary] != nil
            || properties.keys.contains(where: { ($0 as String).hasPrefix("{Maker") }) { return true }
        // ImageIO emits technical EXIF fields for clean PNG and JPEG, and TIFF for an explicit upright orientation.
        if let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
           !technicalEXIF.isSuperset(of: exif.keys.map { $0 as String }) { return true }
        if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            if let orientation = tiff[kCGImagePropertyTIFFOrientation], orientation as? Int != 1 { return true }
            if !technicalTIFF.isSuperset(of: tiff.keys.map { $0 as String }) { return true }
        }
        return false
    }

    private static func hasTransparency(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: break
        }

        // Check every pixel so a tiny transparent detail can't disappear in a downsampled alpha test.
        // Use an 8-bit alpha-only raster, and conservatively keep alpha if it can't be checked exactly.
        guard image.bitsPerComponent <= 8,
              let mask = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                   bytesPerRow: 0, space: nil, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.alphaOnly.rawValue)),
              let data = mask.data else { return true }
        mask.setBlendMode(.copy)
        mask.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        for row in 0..<image.height {
            let pixels = UnsafeRawBufferPointer(start: data + row * mask.bytesPerRow, count: image.width)
            if pixels.contains(where: { $0 != 255 }) { return true }
        }
        return false
    }

    private static func largestFit(_ source: CGImageSource, fullLength: Int, as format: Container,
                                   qualities: [Double], byteLimit: Int) throws -> CompanionImageAttachment? {
        func candidate(_ length: Int) throws -> CompanionImageAttachment? {
            try autoreleasepool {
                guard let image = thumbnail(source, maxPixelSize: length) else { throw Failure.unreadable }
                return try fit(image, as: format, qualities: qualities, byteLimit: byteLimit)
            }
        }

        var low = min(64, fullLength)
        var high = fullLength
        // JPEG's resize quality ladder includes a lower quality than the initial full-size attempts.
        if format == .jpeg, let full = try candidate(high) { return full }
        guard var best = try candidate(low) else { return nil }
        for _ in 0..<8 {
            if high - low <= max(2, min(32, low / 50)) { break }
            let length = low + (high - low) / 2
            if let result = try candidate(length) {
                low = length
                best = result
            } else {
                high = length
            }
        }
        return best
    }

    private static func fit(_ image: CGImage, as format: Container, qualities: [Double],
                            byteLimit: Int) throws -> CompanionImageAttachment? {
        for quality in format == .png ? [1] : qualities {
            if let data = try autoreleasepool(invoking: { try encode(image, as: format, quality: quality, byteLimit: byteLimit) }) {
                return CompanionImageAttachment(bytes: CompanionImageBytes(data), mimeType: format.rawValue,
                                                width: image.width, height: image.height)
            }
        }
        return nil
    }

    /// Loads and processes one source at a time, so only one original is in memory (#833). A nil load is unreadable.
    @MainActor static func processAll<Source>(_ sources: [Source], limits: CompanionAttachmentLimits,
                                              load: @MainActor (Source) async throws -> Data?) async -> (images: [CompanionImageAttachment], problem: String?) {
        var images: [CompanionImageAttachment] = []
        var failures: [Error] = []
        var unreadable = 0
        for source in sources {
            do {
                guard let data = try await load(source) else { unreadable += 1; continue }
                // Decoding and re-encoding full-size photos stays off the main thread.
                images.append(try await Task.detached(priority: .userInitiated) { try process(data, limits: limits) }.value)
            } catch {
                failures.append(error)
            }
        }
        var problem: String?
        if let failure = failures.first ?? (unreadable > 0 ? Failure.unreadable : nil) {
            let count = failures.count + unreadable
            problem = count == 1 ? failure.localizedDescription : "\(count) images couldn't be added. \(failure.localizedDescription)"
        }
        return (images, problem)
    }

    /// Receives encoder output without retaining more than one desktop-sized candidate.
    private final class EncodedImage {
        let limit: Int
        var data = Data()
        var exceedsLimit = false

        init(limit: Int) { self.limit = limit }
    }

    private static func encode(_ image: CGImage, as format: Container, quality: Double, byteLimit: Int) throws -> Data? {
        guard byteLimit > 0 else { return nil }
        let output = EncodedImage(limit: byteLimit)
        var callbacks = CGDataConsumerCallbacks(putBytes: { info, buffer, count in
            guard let info else { return 0 }
            let output = Unmanaged<EncodedImage>.fromOpaque(info).takeUnretainedValue()
            if !output.exceedsLimit {
                if count > output.limit - output.data.count {
                    output.exceedsLimit = true
                } else {
                    output.data.append(buffer.assumingMemoryBound(to: UInt8.self), count: count)
                }
            }
            return count
        }, releaseConsumer: { info in
            if let info { Unmanaged<EncodedImage>.fromOpaque(info).release() }
        })
        let retained = Unmanaged.passRetained(output)
        guard let consumer = CGDataConsumer(info: retained.toOpaque(), cbks: &callbacks) else {
            retained.release()
            throw Failure.unsupported
        }
        let type = format == .png ? UTType.png : UTType.jpeg
        guard let destination = CGImageDestinationCreateWithDataConsumer(consumer, type.identifier as CFString, 1, nil) else {
            throw Failure.unsupported
        }
        // Only pass pixels and encoding options. If JPEG is the only fit, composite any alpha onto white.
        let options: [CFString: Any] = format == .png ? [:] : [
            kCGImageDestinationLossyCompressionQuality: quality,
            kCGImageDestinationBackgroundColor: CGColor(gray: 1, alpha: 1)
        ]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure.unreadable }
        return output.exceedsLimit ? nil : output.data
    }
}
