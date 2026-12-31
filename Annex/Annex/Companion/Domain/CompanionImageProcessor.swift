import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Prepares picked images for the desktop using its negotiated byte and format limits.
nonisolated enum CompanionImageProcessor {
    static let maximumInputBytes = 25 * 1024 * 1024
    static let maximumInputDimension = 32_768
    static let maximumInputPixels = 100_000_000
    // The source header limit allows large photos. Re-encoding asks ImageIO for a smaller raster.
    private static let maximumDecodePixels = 32 * 1024 * 1024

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
        case tiff = "image/tiff"
        case bmp = "image/bmp"
        case avif = "image/avif"

        func matches(_ type: String) -> Bool {
            switch self {
            case .png: type == UTType.png.identifier
            case .jpeg: type == UTType.jpeg.identifier
            case .gif: type == UTType.gif.identifier
            case .webp: type == UTType.webP.identifier
            case .heif: [UTType.heic.identifier, UTType.heif.identifier, "public.heics", "public.heifs"].contains(type)
            case .tiff: type == UTType.tiff.identifier
            case .bmp: type == UTType.bmp.identifier
            case .avif: type == "public.avif" || type == "public.avifs"
            }
        }

        func framing(_ data: Data) -> Framing? {
            data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                var walker = ContainerWalker(bytes: bytes)
                let end: Int?
                switch self {
                case .png: end = walker.pngEnd()
                case .jpeg: end = walker.jpegEnd()
                case .gif: end = walker.gifEnd()
                case .webp: end = walker.webpEnd()
                case .heif, .tiff, .bmp, .avif:
                    return Framing(end: bytes.count, allowsPassthrough: false)
                }
                guard let end else { return nil }
                return Framing(end: end, allowsPassthrough: walker.allowsPassthrough && end == bytes.count)
            }
        }

        private static let heifBrands = Set(["heic", "heix", "hevc", "hevx", "heim", "heis", "hevm", "hevs", "mif1", "msf1"]
            .map(ContainerWalker.word))
        private static let avifBrands = Set(["avif", "avis"].map(ContainerWalker.word))

        static func sniff(_ data: Data) -> Self? {
            if data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return .png }
            if data.starts(with: [0xFF, 0xD8, 0xFF]) { return .jpeg }
            if data.starts(with: "GIF87a".utf8) || data.starts(with: "GIF89a".utf8) { return .gif }
            if data.starts(with: "RIFF".utf8), data.dropFirst(8).starts(with: "WEBP".utf8) { return .webp }
            if data.starts(with: [0x49, 0x49, 0x2A, 0]) || data.starts(with: [0x4D, 0x4D, 0, 0x2A]) { return .tiff }
            if data.starts(with: "BM".utf8) { return .bmp }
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

                // AVIF can use a generic HEIF compatible brand. Give the codec-specific brand priority.
                let walker = ContainerWalker(bytes: bytes)
                let major = walker.word(at: headerSize)
                let compatibleOffsets = stride(from: headerSize + 8, to: Int(boxSize), by: 4)
                if avifBrands.contains(major) || compatibleOffsets.contains(where: { avifBrands.contains(walker.word(at: $0)) }) {
                    return .avif
                }
                return heifBrands.contains(major) || compatibleOffsets.contains(where: { heifBrands.contains(walker.word(at: $0)) })
                    ? .heif : nil
            }
        }
    }

    private struct Framing {
        let end: Int
        let allowsPassthrough: Bool
    }

    /// Validate framing independently of ImageIO's metadata projection. Decode only the first image container.
    private struct ContainerWalker {
        let bytes: UnsafeRawBufferPointer
        var allowsPassthrough = true

        func matches(_ value: String, at offset: Int) -> Bool {
            let end = offset + value.utf8.count
            return end <= bytes.count && bytes[offset..<end].elementsEqual(value.utf8)
        }

        func word(at offset: Int) -> UInt32 {
            UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
        }

        static func word(_ value: String) -> UInt32 {
            value.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
        }

        private static let pngChunks = Set([
            "IHDR", "PLTE", "IDAT", "IEND", "tRNS", "cHRM", "gAMA", "iCCP", "sBIT", "sRGB",
            "bKGD", "hIST", "pHYs", "sPLT", "cICP", "mDCv", "cLLI"
        ].map(word))

        mutating func pngEnd() -> Int? {
            var offset = 8
            var hasPixels = false
            while bytes.count - offset >= 12 {
                let payload = Int(word(at: offset))
                guard payload <= bytes.count - offset - 12 else { return nil }
                let type = word(at: offset + 4)
                if offset == 8 {
                    guard type == Self.word("IHDR"), payload == 13 else { return nil }
                }
                if type == Self.word("IDAT") { hasPixels = true }
                if !Self.pngChunks.contains(type) { allowsPassthrough = false }
                offset += 12 + payload
                if type == Self.word("IEND") {
                    return hasPixels && payload == 0 && word(at: offset - 4) == 0xAE426082 ? offset : nil
                }
            }
            return nil
        }

        mutating func jpegEnd() -> Int? {
            var offset = 2
            var inScan = false
            var sawScan = false
            var iccSegments = 0
            var nextICCSegment = 1
            var expectedICCBytes = 0
            var iccBytes = 0
            while offset < bytes.count {
                if inScan {
                    while offset < bytes.count && bytes[offset] != 0xFF { offset += 1 }
                }
                guard offset < bytes.count, bytes[offset] == 0xFF else { return nil }
                repeat { offset += 1 } while offset < bytes.count && bytes[offset] == 0xFF
                guard offset < bytes.count else { return nil }
                let marker = bytes[offset]
                offset += 1
                // Byte stuffing and standalone restart markers are part of entropy-coded scan data.
                if inScan && (marker == 0 || (0xD0...0xD7).contains(marker)) { continue }
                if marker == 0xD9 {
                    if iccSegments > 0 && (nextICCSegment != iccSegments + 1 || iccBytes != expectedICCBytes) {
                        allowsPassthrough = false
                    }
                    return sawScan ? offset : nil
                }
                inScan = false
                guard marker != 0, !(0xD0...0xD8).contains(marker) else { return nil }
                if marker == 0x01 { allowsPassthrough = false; continue } // Standalone TEM marker.
                guard bytes.count - offset >= 2 else { return nil }
                let length = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
                guard length >= 2, length <= bytes.count - offset else { return nil }
                let payload = offset + 2
                switch marker {
                case 0xE0: // JFIF without an embedded thumbnail.
                    if length != 16 || !matches("JFIF\0", at: payload) || bytes[payload + 12] != 0 || bytes[payload + 13] != 0 {
                        allowsPassthrough = false
                    }
                case 0xE2:
                    if length >= 16, matches("ICC_PROFILE\0", at: payload),
                       bytes[payload + 12] == nextICCSegment, nextICCSegment <= bytes[payload + 13] {
                        let segmentCount = Int(bytes[payload + 13])
                        if nextICCSegment == 1, length >= 16 + 128, matches("acsp", at: payload + 14 + 36) {
                            iccSegments = segmentCount
                            expectedICCBytes = Int(word(at: payload + 14))
                        }
                        if segmentCount != iccSegments { allowsPassthrough = false }
                        nextICCSegment += 1
                        iccBytes += length - 16
                    } else {
                        allowsPassthrough = false
                    }
                case 0xEE:
                    if length != 14 || !matches("Adobe", at: payload) { allowsPassthrough = false }
                case 0xC0...0xC3, 0xC4, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF, 0xDB, 0xDD:
                    break // SOF, DHT, DQT and DRI.
                case 0xDA:
                    inScan = true
                    sawScan = true
                default:
                    allowsPassthrough = false
                }
                offset += length
            }
            return nil
        }

        private func gifSubBlocksEnd(at start: Int) -> Int? {
            var offset = start
            while offset < bytes.count {
                let length = Int(bytes[offset])
                offset += 1
                if length == 0 { return offset }
                guard length <= bytes.count - offset else { return nil }
                offset += length
            }
            return nil
        }

        private func gifColorTableSize(_ flags: UInt8) -> Int {
            flags & 0x80 == 0 ? 0 : 3 << (Int(flags & 7) + 1)
        }

        mutating func gifEnd() -> Int? {
            guard bytes.count >= 13 else { return nil }
            var offset = 13 + gifColorTableSize(bytes[10])
            var hasPixels = false
            while offset < bytes.count {
                let block = bytes[offset]
                offset += 1
                switch block {
                case 0x3B:
                    return hasPixels ? offset : nil
                case 0x2C:
                    guard bytes.count - offset >= 9 else { return nil }
                    offset += 9 + gifColorTableSize(bytes[offset + 8])
                    guard offset < bytes.count, let end = gifSubBlocksEnd(at: offset + 1) else { return nil }
                    offset = end
                    hasPixels = true
                case 0x21:
                    guard bytes.count - offset >= 2 else { return nil }
                    let label = bytes[offset]
                    let start = offset + 1
                    guard let end = gifSubBlocksEnd(at: start) else { return nil }
                    switch label {
                    case 0xF9:
                        if end - start != 6 || bytes[start] != 4 { allowsPassthrough = false }
                    case 0xFF:
                        if end - start != 17 || bytes[start] != 11
                            || !(matches("NETSCAPE2.0", at: start + 1) || matches("ANIMEXTS1.0", at: start + 1))
                            || bytes[start + 12] != 3 || bytes[start + 13] != 1 { allowsPassthrough = false }
                    default:
                        allowsPassthrough = false
                    }
                    offset = end
                default:
                    return nil
                }
            }
            return nil
        }

        private mutating func walkWebPChunks(from start: Int, to end: Int, inFrame: Bool = false) -> Bool {
            var offset = start
            while offset < end {
                guard end - offset >= 8 else { return false }
                let size = Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self)))
                let payload = offset + 8
                let paddedSize = size + (size & 1)
                guard paddedSize <= end - payload else { return false }
                if paddedSize != size && bytes[payload + size] != 0 { allowsPassthrough = false }
                switch word(at: offset) {
                case Self.word("VP8 "), Self.word("VP8L"), Self.word("ALPH"):
                    break
                case Self.word("VP8X") where !inFrame:
                    if size != 10 || bytes[payload] & 0xCD != 0 || bytes[payload + 1] != 0
                        || bytes[payload + 2] != 0 || bytes[payload + 3] != 0 { allowsPassthrough = false }
                case Self.word("ANIM") where !inFrame:
                    if size != 6 { allowsPassthrough = false }
                case Self.word("ICCP") where !inFrame:
                    break
                case Self.word("ANMF") where !inFrame:
                    guard size >= 16, walkWebPChunks(from: payload + 16, to: payload + size, inFrame: true) else { return false }
                default:
                    allowsPassthrough = false
                }
                offset = payload + paddedSize
            }
            return true
        }

        mutating func webpEnd() -> Int? {
            let size = Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 4, as: UInt32.self)))
            guard size >= 4, size <= bytes.count - 8, size.isMultiple(of: 2),
                  walkWebPChunks(from: 12, to: size + 8) else { return nil }
            return size + 8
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
        guard let container = Container.sniff(data), let framing = container.framing(data) else { throw Failure.unreadable }
        let imageData = framing.end == data.count ? data : data.prefix(framing.end)
        guard let source = CGImageSourceCreateWithData(imageData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let detectedType = CGImageSourceGetType(source) as String?, container.matches(detectedType),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) > 0,
              let properties = checkedProperties(source, at: 0) else { throw Failure.unreadable }

        let mayPassThrough = framing.allowsPassthrough && data.count <= limits.maxImageBytes
            && limits.imageTypes.contains(container.rawValue)
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        let longEdge = max(width, height)
        var upright = isUpright(properties)
        if mayPassThrough, upright {
            // A retained animation keeps every frame, so check later frames' headers too.
            for index in 1..<CGImageSourceGetCount(source) {
                guard let frame = checkedProperties(source, at: index) else { throw Failure.unreadable }
                if !isUpright(frame) { upright = false }
            }
        }
        if mayPassThrough, upright {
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

        let decodeLength = boundedDecodeLength(width: width, height: height)
        let fullQuality = [0.92, 0.86, 0.80]
        let resizeQuality = [0.85, 0.78, 0.70]
        let full: (format: Container, attachment: CompanionImageAttachment?) = try autoreleasepool {
            guard let image = thumbnail(source, maxPixelSize: decodeLength),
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

        if let result = try largestFit(source, fullLength: decodeLength, as: full.format,
                                       qualities: resizeQuality, byteLimit: limits.maxImageBytes) {
            return result
        }
        if full.format == .png, allowsJPEG,
           let result = try largestFit(source, fullLength: decodeLength, as: .jpeg,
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

    private static func isUpright(_ properties: [CFString: Any]) -> Bool {
        guard let orientation = properties[kCGImagePropertyOrientation] else { return true }
        return orientation as? Int == 1
    }

    private static func boundedDecodeLength(width: Int, height: Int) -> Int {
        let longEdge = max(width, height)
        let shortEdge = min(width, height)
        guard width > maximumDecodePixels / height else { return longEdge }
        var length = Int(sqrt(Double(maximumDecodePixels) * Double(longEdge) / Double(shortEdge)))
        // Round the short edge up to account for ImageIO's integer thumbnail dimensions.
        while length * ((length * shortEdge + longEdge - 1) / longEdge) > maximumDecodePixels {
            length -= 1
        }
        return length
    }

    private static func hasTransparency(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: break
        }

        // Check every pixel so a tiny transparent detail can't disappear in a downsampled alpha test.
        // Use an 8-bit alpha-only raster for ordinary screenshots.
        if image.bitsPerComponent > 8 { return hasHighDepthTransparency(image) }
        guard let mask = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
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

    private static func hasHighDepthTransparency(_ image: CGImage) -> Bool {
        // A 16-bit alpha value near full opacity can round up to 255. Inspect in 16-bit tiles.
        let tileHeight = min(16, image.height)
        let bitmapInfo = CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard image.bitsPerComponent <= 16,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let tile = CGContext(data: nil, width: image.width, height: tileHeight, bitsPerComponent: 16,
                                   bytesPerRow: 0, space: space, bitmapInfo: bitmapInfo),
              let pixels = tile.data else { return true }
        tile.setBlendMode(.copy)
        for top in stride(from: 0, to: image.height, by: tileHeight) {
            let height = min(tileHeight, image.height - top)
            guard let strip = image.cropping(to: CGRect(x: 0, y: top, width: image.width, height: height)) else { return true }
            tile.draw(strip, in: CGRect(x: 0, y: tileHeight - height, width: image.width, height: height))
            for row in 0..<height {
                let samples = (pixels + row * tile.bytesPerRow).assumingMemoryBound(to: UInt16.self)
                for column in 0..<image.width where samples[4 * column + 3] != UInt16.max { return true }
            }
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
