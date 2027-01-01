import AnnexTestSupport
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Testing
import zlib
@testable import ClubhouseTransport
@testable import CompanionDomain

private let limits = CompanionAttachmentLimits(imageTypes: ["image/png", "image/jpeg", "image/gif", "image/webp"], maxImageBytes: 3_932_160, maxCount: 10)

/// Both noise fixtures consume the same deterministic sequence in channel order.
private struct PixelNoise {
    private var seed: UInt32 = 7

    mutating func next() -> UInt32 {
        seed = seed &* 1_664_525 &+ 1_013_904_223
        return seed
    }
}

/// Left half red, right half blue, so a rotation shows in the pixels as well as the size.
private func bitmap(width: Int, height: Int, alpha: Bool = false, noise: Bool = false, opaqueAlpha: Bool = false, noiseRows: Int? = nil) -> CGImage {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: alpha || opaqueAlpha ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue)!
    if noise, let pixels = context.data {
        var generator = PixelNoise()
        context.setFillColor(red: 0.15, green: 0.18, blue: 0.22, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let stride = context.bytesPerRow
        for row in 0..<(noiseRows ?? height) {
            var offset = row * stride
            for _ in 0..<width {
                let opacity = alpha ? generator.next() >> 24 : 255
                let red = (generator.next() >> 24) * opacity / 255
                let green = (generator.next() >> 24) * opacity / 255
                let blue = (generator.next() >> 24) * opacity / 255
                let rgba = (red << 24) | (green << 16) | (blue << 8) | opacity
                pixels.storeBytes(of: rgba.bigEndian, toByteOffset: offset, as: UInt32.self)
                offset += 4
            }
        }
    } else {
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: alpha ? 0.5 : 1)
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
    }
    return context.makeImage()!
}

private func encode(_ image: CGImage, type: UTType, properties: [CFString: Any] = [:]) -> Data? {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    return CGImageDestinationFinalize(destination) ? data as Data : nil
}

/// Strip the EXIF and Photoshop header segments that ImageIO may synthesize in test fixtures.
func jpegFixtureWithoutMetadata(_ data: Data) -> Data {
    let bytes = [UInt8](data)
    var output = Data(bytes.prefix(2))
    var offset = 2
    while offset + 4 <= bytes.count, bytes[offset] == 0xFF, (0xE0...0xEF).contains(bytes[offset + 1]) {
        let length = Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
        let end = offset + 2 + length
        precondition(length >= 2 && end <= bytes.count)
        if bytes[offset + 1] != 0xE1, bytes[offset + 1] != 0xED { output.append(contentsOf: bytes[offset..<end]) }
        offset = end
    }
    output.append(contentsOf: bytes[offset...])
    return output
}

private func bigEndian(_ value: UInt32) -> Data {
    withUnsafeBytes(of: value.bigEndian) { Data($0) }
}

private func littleEndian(_ value: UInt32) -> Data {
    withUnsafeBytes(of: value.littleEndian) { Data($0) }
}

private func pngChunk(_ name: String, payload: Data = Data()) -> Data {
    let body = Data(name.utf8) + payload
    let checksum = body.withUnsafeBytes { buffer in
        crc32(0, buffer.bindMemory(to: UInt8.self).baseAddress, UInt32(buffer.count))
    }
    return bigEndian(UInt32(payload.count)) + body + bigEndian(UInt32(checksum))
}

private func packedPNG(width: Int, height: Int, opacity: UInt16? = nil) throws -> Data {
    var scanlines: Data
    if let opacity {
        // Unassociated 16-bit RGBA, with deterministic image detail and near-opaque alpha.
        let rowLength = width * 8 + 1
        scanlines = Data(count: rowLength * height)
        scanlines.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            var generator = PixelNoise()
            let alpha = UInt64(opacity)
            for row in 0..<height {
                var offset = row * rowLength + 1
                for _ in 0..<width {
                    let red = UInt64(generator.next() >> 16)
                    let green = UInt64(generator.next() >> 16)
                    let blue = UInt64(generator.next() >> 16)
                    let rgba = (red << 48) | (green << 32) | (blue << 16) | alpha
                    bytes.storeBytes(of: rgba.bigEndian, toByteOffset: offset, as: UInt64.self)
                    offset += 8
                }
            }
        }
    } else {
        // Packed 1-bit scanlines for huge images, without allocating a decoded bitmap.
        scanlines = Data(count: ((width + 7) / 8 + 1) * height)
    }
    var size = compressBound(UInt(scanlines.count))
    var compressed = Data(count: Int(size))
    let status = compressed.withUnsafeMutableBytes { output in
        scanlines.withUnsafeBytes { input in
            compress2(output.bindMemory(to: UInt8.self).baseAddress, &size,
                      input.bindMemory(to: UInt8.self).baseAddress, UInt(input.count), Z_BEST_SPEED)
        }
    }
    try #require(status == Z_OK)
    compressed.count = Int(size)
    let header = bigEndian(UInt32(width)) + bigEndian(UInt32(height)) + Data(opacity == nil ? [1, 0, 0, 0, 0] : [16, 6, 0, 0, 0])
    return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        + pngChunk("IHDR", payload: header) + pngChunk("IDAT", payload: compressed) + pngChunk("IEND")
}

private func jpegSegment(_ marker: UInt8, _ payload: Data) -> Data {
    let length = payload.count + 2
    return Data([0xFF, marker, UInt8(length >> 8), UInt8(truncatingIfNeeded: length)]) + payload
}

private func webpFixture() throws -> Data {
    try #require(Data(base64Encoded: "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA"))
}

private func webpChunk(_ type: String, _ payload: Data) -> Data {
    Data(type.utf8) + littleEndian(UInt32(payload.count)) + payload + Data(count: payload.count % 2)
}

private func webpContainer(_ chunks: Data) -> Data {
    Data("RIFF".utf8) + littleEndian(UInt32(chunks.count + 4)) + Data("WEBP".utf8) + chunks
}

private func properties(_ data: Data) -> [CFString: Any] {
    let source = CGImageSourceCreateWithData(data as CFData, nil)!
    return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
}

private var cameraMetadata: [CFString: Any] { [
    kCGImagePropertyOrientation: 6,
    kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 37.33, kCGImagePropertyGPSLatitudeRef: "N",
                                    kCGImagePropertyGPSLongitude: 122.03, kCGImagePropertyGPSLongitudeRef: "W"],
    kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:10:26 09:41:00", kCGImagePropertyExifUserComment: "secret"],
    kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "SecretCam", kCGImagePropertyTIFFOrientation: 6]
] }

@Suite struct CompanionImageProcessorTests {
    @Test func appliesOrientationAndStripsLocationAndCameraMetadata() throws {
        let photo = try #require(encode(bitmap(width: 400, height: 200), type: .jpeg, properties: cameraMetadata))
        #expect(properties(photo)[kCGImagePropertyGPSDictionary] != nil, "Fixture carries GPS")
        let result = try CompanionImageProcessor.process(photo, limits: limits)
        #expect(result.mimeType == "image/jpeg")
        #expect((result.width, result.height) == (200, 400), "EXIF orientation 6 is applied to the pixels")
        let output = properties(result.bytes.data)
        #expect(output[kCGImagePropertyGPSDictionary] == nil)
        #expect((output[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFMake] == nil)
        let exif = output[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifDateTimeOriginal] == nil && exif?[kCGImagePropertyExifUserComment] == nil)
        #expect((output[kCGImagePropertyOrientation] as? Int ?? 1) == 1, "Upright pixels need no orientation tag")
        #expect(output[kCGImagePropertyPixelWidth] as? Int == 200)
    }

    @Test func cleanImagesPassThroughAtOriginalDimensions() throws {
        let png = try #require(encode(bitmap(width: 2796, height: 1290, opaqueAlpha: true), type: .png))
        let jpeg = jpegFixtureWithoutMetadata(try #require(encode(bitmap(width: 4000, height: 3000), type: .jpeg)))

        let gifBytes = NSMutableData()
        let gifEncoder = try #require(CGImageDestinationCreateWithData(gifBytes, UTType.gif.identifier as CFString, 2, nil))
        CGImageDestinationSetProperties(gifEncoder, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let frame = bitmap(width: 80, height: 60)
        let frameProperties = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.2]]
        CGImageDestinationAddImage(gifEncoder, frame, frameProperties as CFDictionary)
        CGImageDestinationAddImage(gifEncoder, bitmap(width: 80, height: 60, noise: true), frameProperties as CFDictionary)
        try #require(CGImageDestinationFinalize(gifEncoder))
        let gif = gifBytes as Data
        let gifSource = try #require(CGImageSourceCreateWithData(gif as CFData, nil))
        #expect(CGImageSourceGetCount(gifSource) == 2)

        // ImageIO can read WebP but doesn't supply a WebP encoder. This is a plain 1×1 VP8 image.
        let webp = try webpFixture()
        for (input, mime, width, height) in [(png, "image/png", 2796, 1290), (jpeg, "image/jpeg", 4000, 3000),
                                             (gif, "image/gif", 80, 60), (webp, "image/webp", 1, 1)] {
            let result = try CompanionImageProcessor.process(input, limits: limits)
            #expect(result.bytes.data == input, "Exact passthrough for \(mime)")
            #expect(result.mimeType == mime)
            #expect((result.width, result.height) == (width, height))
        }
    }

    @Test func progressiveJPEGWithMultipleScansPassesThrough() throws {
        let image = bitmap(width: 200, height: 100, noise: true)
        let progressive = [kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: true]]
        let fixture = jpegFixtureWithoutMetadata(try #require(encode(image, type: .jpeg, properties: progressive)))
        try #require(fixture.range(of: Data([0xff, 0xc2])) != nil, "Fixture contains progressive SOF2")
        #expect(try CompanionImageProcessor.process(fixture, limits: limits).bytes.data == fixture)
    }

    @Test func theDesktopByteLimitIsInclusive() throws {
        let jpeg = jpegFixtureWithoutMetadata(try #require(encode(bitmap(width: 20, height: 10), type: .jpeg)))
        let exact = CompanionAttachmentLimits(imageTypes: limits.imageTypes, maxImageBytes: jpeg.count, maxCount: limits.maxCount)
        #expect(try CompanionImageProcessor.process(jpeg, limits: exact).bytes.data == jpeg)
    }

    @Test(arguments: [UTType.jpeg, .png])
    func stripsCameraMetadataEvenWithUprightOrientation(type: UTType) throws {
        let image = bitmap(width: 96, height: 64)
        for key in [kCGImagePropertyGPSDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyExifDictionary] {
            var metadata = try #require(cameraMetadata[key] as? [CFString: Any])
            metadata.removeValue(forKey: kCGImagePropertyTIFFOrientation)
            let input = try #require(encode(image, type: type, properties: [key: metadata]))
            try #require(properties(input)[key] != nil)
            let result = try CompanionImageProcessor.process(input, limits: limits)
            #expect(result.bytes.data != input)
            #expect((result.width, result.height) == (96, 64))
            let output = properties(result.bytes.data)
            #expect(output[kCGImagePropertyGPSDictionary] == nil)
            #expect((output[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFMake] == nil)
            #expect((output[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifDateTimeOriginal] == nil)
        }
    }

    @Test func bakesNonUprightPNGOrientation() throws {
        let input = try #require(encode(bitmap(width: 96, height: 64), type: .png, properties: [kCGImagePropertyOrientation: 6]))
        try #require(properties(input)[kCGImagePropertyOrientation] as? Int == 6)
        let result = try CompanionImageProcessor.process(input, limits: limits)
        #expect((result.width, result.height) == (64, 96))
        #expect((properties(result.bytes.data)[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
    }

    @Test func screenshotsAndTransparentImagesStayPNG() throws {
        let screenshot = try #require(encode(bitmap(width: 300, height: 600), type: .png))
        #expect(try CompanionImageProcessor.process(screenshot, limits: limits).mimeType == "image/png")
        let transparent = try #require(encode(bitmap(width: 100, height: 100, alpha: true), type: .png))
        let result = try CompanionImageProcessor.process(transparent, limits: limits)
        #expect(result.mimeType == "image/png")
        #expect(properties(result.bytes.data)[kCGImagePropertyHasAlpha] as? Bool == true)
    }

    @Test func heicBecomesJPEG() throws {
        // Encoding HEIC needs a hardware encoder; a machine without one can't make the fixture.
        guard let heic = encode(bitmap(width: 640, height: 480), type: .heic, properties: cameraMetadata) else { return }
        let result = try CompanionImageProcessor.process(heic, limits: limits)
        #expect(result.mimeType == "image/jpeg")
        #expect((result.width, result.height) == (480, 640))
        #expect(CGImageSourceGetType(CGImageSourceCreateWithData(result.bytes.data as CFData, nil)!) as String? == UTType.jpeg.identifier)
        #expect(properties(result.bytes.data)[kCGImagePropertyGPSDictionary] == nil)
    }

    @Test func recompressesToFitTheDesktopLimit() throws {
        let noisy = try #require(encode(bitmap(width: 1800, height: 1800, noise: true), type: .png))
        let tight = CompanionAttachmentLimits(imageTypes: limits.imageTypes, maxImageBytes: 250_000, maxCount: 10)
        #expect(noisy.count > tight.maxImageBytes)
        let result = try CompanionImageProcessor.process(noisy, limits: tight)
        #expect(result.bytes.data.count <= tight.maxImageBytes)
    }

    @Test func fitsAnOversizedOpaqueScreenshotWithoutReducingDimensions() throws {
        // A screenshot-sized RGBA raster with a noisy content panel and solid surrounding UI.
        let input = try #require(encode(bitmap(width: 2796, height: 1290, noise: true, opaqueAlpha: true, noiseRows: 680), type: .png))
        #expect(input.count > limits.maxImageBytes)
        #expect(properties(input)[kCGImagePropertyHasAlpha] as? Bool == true)
        let result = try CompanionImageProcessor.process(input, limits: limits)
        #expect(result.mimeType == "image/jpeg")
        #expect(result.bytes.data.count <= limits.maxImageBytes)
        #expect((result.width, result.height) == (2796, 1290))
        print("Opaque PNG: \(input.count) bytes at 2796 × 1290 → \(result.bytes.data.count) bytes at \(result.width) × \(result.height)")
    }

    @Test func oversizedTransparentPNGKeepsAlphaAndMoreThanThreeQuartersOfTheLongEdge() throws {
        let input = try #require(encode(bitmap(width: 1450, height: 1000, alpha: true, noise: true), type: .png))
        #expect(input.count > limits.maxImageBytes)
        let result = try CompanionImageProcessor.process(input, limits: limits)
        #expect(result.mimeType == "image/png")
        #expect(result.bytes.data.count <= limits.maxImageBytes)
        #expect(result.width > 1450 * 3 / 4)
        #expect(result.width < 1450)
        #expect(abs(result.height - result.width * 1000 / 1450) <= 1)
        let source = try #require(CGImageSourceCreateWithData(result.bytes.data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let mask = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: nil, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.alphaOnly.rawValue)))
        mask.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(try #require(mask.data).load(as: UInt8.self) < 255)
        print("Transparent PNG: \(input.count) bytes at 1450 × 1000 → \(result.bytes.data.count) bytes at \(result.width) × \(result.height)")
    }

    @Test func transparencyFallsBackToJPEGOnlyWhenTheSmallestPNGDoesNotFit() throws {
        let input = try #require(encode(bitmap(width: 80, height: 80, alpha: true, noise: true), type: .png))
        let pngOnly = CompanionAttachmentLimits(imageTypes: ["image/png"], maxImageBytes: 6000, maxCount: 1)
        #expect(throws: CompanionImageProcessor.Failure.tooLarge) {
            try CompanionImageProcessor.process(input, limits: pngOnly)
        }
        let either = CompanionAttachmentLimits(imageTypes: ["image/png", "image/jpeg"], maxImageBytes: pngOnly.maxImageBytes, maxCount: 1)
        let result = try CompanionImageProcessor.process(input, limits: either)
        #expect(result.mimeType == "image/jpeg")
        #expect(result.bytes.data.count <= either.maxImageBytes)
        #expect((64...80).contains(result.width))
        #expect(result.width == result.height)
    }

    @Test func oversizedJPEGKeepsMostOfItsDimensions() throws {
        let input = try #require(encode(bitmap(width: 2600, height: 2000, noise: true), type: .jpeg,
                                        properties: [kCGImageDestinationLossyCompressionQuality: 1.0]))
        #expect(input.count > limits.maxImageBytes)
        let result = try CompanionImageProcessor.process(input, limits: limits)
        #expect(result.mimeType == "image/jpeg")
        #expect(result.bytes.data.count <= limits.maxImageBytes)
        #expect(result.width > 2600 * 9 / 10)
        #expect(result.width <= 2600 && result.height <= 2000)
        #expect(abs(result.height - result.width * 2000 / 2600) <= 1)
        print("JPEG: \(input.count) bytes at 2600 × 2000 → \(result.bytes.data.count) bytes at \(result.width) × \(result.height)")
    }

    @Test func refusesOversizedSourcesAndInvalidContainers() throws {
        let over = Data(count: 25 * 1024 * 1024 + 1)
        #expect(CompanionImageProcessor.maximumInputBytes == over.count - 1)
        #expect(throws: CompanionImageProcessor.Failure.sourceTooLarge) {
            try CompanionImageProcessor.process(over, limits: limits)
        }
        let signature = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
        let png = try #require(encode(bitmap(width: 30, height: 20), type: .png))
        let jpeg = try #require(encode(bitmap(width: 30, height: 20), type: .jpeg))
        let gif = try #require(encode(bitmap(width: 30, height: 20), type: .gif))
        let webp = try webpFixture()
        let fakeAVIF = bigEndian(16) + Data("ftypavif".utf8) + bigEndian(0)
        let invalidContainers: [Data] = [
            Data(), Data("%PDF-1.7".utf8), Data("<svg></svg>".utf8), Data("BMgarbage".utf8),
            Data([0x49, 0x49, 0x2A, 0]), fakeAVIF, signature, signature + Data("spoofed PNG".utf8),
            Data(png.prefix(png.count / 2)), Data(png.dropLast()), Data(jpeg.dropLast(2)),
            Data(gif.dropLast()), Data(webp.dropLast())
        ]
        for invalid in invalidContainers {
            #expect(throws: CompanionImageProcessor.Failure.unreadable) {
                try CompanionImageProcessor.process(invalid, limits: limits)
            }
        }
    }

    @Test func rejectsOversizedPNGDimensionsFromTheHeader() throws {
        for (width, height) in [(CompanionImageProcessor.maximumInputDimension + 1, 1), (10_000, 10_001)] {
            let input = try packedPNG(width: width, height: height)
            let info = properties(input)
            #expect(info[kCGImagePropertyPixelWidth] as? Int == width)
            #expect(info[kCGImagePropertyPixelHeight] as? Int == height)
            #expect(throws: CompanionImageProcessor.Failure.unreadable) {
                try CompanionImageProcessor.process(input, limits: limits)
            }
        }
    }

    private func expectCleanReencode(_ input: Data, label: String, containsSecret: Bool = true) throws {
        if containsSecret { try #require(input.range(of: Data("SECRET".utf8)) != nil, "\(label) fixture has a private payload") }
        let result = try CompanionImageProcessor.process(input, limits: limits)
        #expect(result.bytes.data != input, "\(label) must be re-encoded")
        #expect(result.bytes.data.range(of: Data("SECRET".utf8)) == nil, "\(label) private payload must be stripped")
        #expect(properties(result.bytes.data)[kCGImagePropertyGPSDictionary] == nil, "\(label) GPS must be stripped")
    }

    @Test func pngTextXMPAndPrivateChunksAreStripped() throws {
        let clean = try #require(encode(bitmap(width: 20, height: 10), type: .png))
        let xmp = Data("XML:com.adobe.xmp\0\0\0\0\0<x:xmpmeta xmlns:x='adobe:ns:meta/'>SECRET</x:xmpmeta>".utf8)
        for (name, type, payload) in [
            ("PNG author", "tEXt", Data("Author\0SECRET".utf8)),
            ("PNG custom text", "tEXt", Data("Custom\0SECRET".utf8)),
            ("PNG private chunk", "vpAg", Data("SECRET".utf8)),
            ("PNG XMP", "iTXt", xmp)
        ] {
            try expectCleanReencode(clean.dropLast(12) + pngChunk(type, payload: payload) + clean.suffix(12), label: name)
        }
    }

    @Test func jpegXMPCommentsPrivateSegmentsAndEXIFThumbnailsAreStripped() throws {
        let clean = jpegFixtureWithoutMetadata(try #require(encode(bitmap(width: 20, height: 10), type: .jpeg)))
        let secret = Data("SECRET".utf8)
        let xmp = Data("http://ns.adobe.com/xap/1.0/\0<x:xmpmeta xmlns:x='adobe:ns:meta/'>SECRET</x:xmpmeta>".utf8)
        let extendedXMP = Data("http://ns.adobe.com/xmp/extension/\0".utf8) + Data(repeating: 0x41, count: 32)
            + bigEndian(UInt32(secret.count)) + bigEndian(0) + secret
        let embedded = clean.prefix(2) + jpegSegment(0xFE, secret) + clean.dropFirst(2)
        // An empty IFD0 points to IFD1, whose two LONG entries describe the JPEG preview.
        let tiffHeader = Data([0x49, 0x49, 42, 0, 8, 0, 0, 0, 0, 0, 14, 0, 0, 0, 2, 0])
        let thumbnailOffset = Data([1, 2, 4, 0, 1, 0, 0, 0]) + littleEndian(44)
        let thumbnailLength = Data([2, 2, 4, 0, 1, 0, 0, 0]) + littleEndian(UInt32(embedded.count))
        let exif = Data("Exif\0\0".utf8) + tiffHeader + thumbnailOffset + thumbnailLength + littleEndian(0) + embedded
        for (name, marker, payload): (String, UInt8, Data) in [
            ("JPEG XMP", 0xE1, xmp), ("JPEG extended XMP", 0xE1, extendedXMP),
            ("JPEG comment", 0xFE, secret), ("JPEG APP9", 0xE9, secret),
            ("JPEG APP13", 0xED, secret), ("JPEG MPF APP2", 0xE2, Data("MPF\0SECRET".utf8)),
            ("JPEG false ICC APP2", 0xE2, Data("ICC_PROFILE\0".utf8) + Data([1, 1]) + secret),
            ("JPEG EXIF thumbnail", 0xE1, exif)
        ] {
            try expectCleanReencode(clean.prefix(2) + jpegSegment(marker, payload) + clean.dropFirst(2), label: name)
        }
    }

    @Test func gifCommentsAndXMPApplicationExtensionsAreStripped() throws {
        let clean = try #require(encode(bitmap(width: 20, height: 10), type: .gif))
        let secretBlock = Data([6]) + Data("SECRET".utf8) + Data([0])
        let comment = Data([0x21, 0xFE]) + secretBlock
        let xmp = Data([0x21, 0xFF, 11]) + Data("XMP DataXMP".utf8) + secretBlock
        for (label, metadata) in [("GIF comment", comment), ("GIF XMP", xmp)] {
            try expectCleanReencode(clean.dropLast() + metadata + clean.suffix(1), label: label)
        }
    }

    @Test func webpMetadataFlagsAndUnlistedChunksAreStripped() throws {
        let clean = try webpFixture()
        let pixelChunk = Data(clean.dropFirst(12))
        let secret = Data("SECRET".utf8)
        let xmp = Data("<x:xmpmeta xmlns:x='adobe:ns:meta/'>SECRET</x:xmpmeta>".utf8)
        let extendedXMP = webpChunk("VP8X", Data([0x04] + [UInt8](repeating: 0, count: 9)))
        let extendedEXIF = webpChunk("VP8X", Data([0x08] + [UInt8](repeating: 0, count: 9)))
        try expectCleanReencode(webpContainer(extendedXMP + pixelChunk + webpChunk("XMP ", xmp)), label: "WebP XMP")
        try expectCleanReencode(webpContainer(pixelChunk + webpChunk("junk", secret + Data([1]))), label: "WebP private chunk")
        try expectCleanReencode(webpContainer(extendedEXIF + pixelChunk), label: "WebP EXIF flag", containsSecret: false)
        try expectCleanReencode(webpContainer(extendedXMP + pixelChunk), label: "WebP XMP flag", containsSecret: false)
    }

    @Test func firstTerminatorPreventsConcatenatedJPEGAndPNGDataLeaks() throws {
        let image = bitmap(width: 20, height: 10)
        let jpeg = jpegFixtureWithoutMetadata(try #require(encode(image, type: .jpeg)))
        let withGPS = try #require(encode(image, type: .jpeg, properties: cameraMetadata))
        try #require(properties(withGPS)[kCGImagePropertyGPSDictionary] != nil)
        try expectCleanReencode(jpeg + withGPS, label: "Second JPEG with GPS", containsSecret: false)
        let png = try #require(encode(image, type: .png))
        try expectCleanReencode(png + Data("SECRET".utf8) + pngChunk("IEND"), label: "PNG data after first IEND")
    }

    @Test func decodableImagesWithTrailersAreNormalized() throws {
        let image = bitmap(width: 20, height: 10)
        let jpeg = jpegFixtureWithoutMetadata(try #require(encode(image, type: .jpeg)))
        let png = try #require(encode(image, type: .png))
        let gif = try #require(encode(image, type: .gif))
        let webp = try webpFixture()
        for (label, input) in [
            ("JPEG NUL trailer", jpeg + Data(count: 8)), ("JPEG Samsung SEFT trailer", jpeg + Data("SECRETSEFT".utf8)),
            ("PNG NUL trailer", png + Data(count: 4)), ("GIF NUL trailer", gif + Data(count: 4)),
            ("WebP NUL trailer", webp + Data(count: 4))
        ] {
            try expectCleanReencode(input, label: label, containsSecret: label.contains("SEFT"))
        }
    }

    @Test func transcodesTIFFBMPAndAVIFEvenWhenTheHostAllowsTheirRawTypes() throws {
        let image = bitmap(width: 16, height: 12)
        let tiff = try #require(encode(image, type: .tiff, properties: cameraMetadata))
        let bmp = try #require(encode(image, type: .bmp))
        // A 16×12 AVIF fixture generated from a solid RGB color.
        let avif = try #require(Data(base64Encoded: "AAAAIGZ0eXBhdmlmAAAAAGF2aWZtaWYxbWlhZk1BMUIAAADrbWV0YQAAAAAAAAAhaGRscgAAAAAAAAAAcGljdAAAAAAAAAAAAAAAAAAAAAAOcGl0bQAAAAAAAQAAAB5pbG9jAAAAAEQAAAEAAQAAAAEAAAETAAAAKQAAAChpaW5mAAAAAAABAAAAGmluZmUCAAAAAAEAAGF2MDFDb2xvcgAAAABqaXBycAAAAEtpcGNvAAAAFGlzcGUAAAAAAAAAEAAAAAwAAAAQcGl4aQAAAAADCAgIAAAADGF2MUOBAAwAAAAAE2NvbHJuY2x4AAEADQAGgAAAABdpcG1hAAAAAAAAAAEAAQQBAoMEAAAAMW1kYXQSAAoJGAz+2iAhoNCAMhoUx4eGZQIIIJ5AAAB1jwL8xJNFPcXU97Lc0A=="))
        let acceptsRaw = CompanionAttachmentLimits(imageTypes: limits.imageTypes + ["image/tiff", "image/bmp", "image/avif"],
                                                  maxImageBytes: limits.maxImageBytes, maxCount: limits.maxCount)
        for (data, width, height) in [(tiff, 12, 16), (bmp, 16, 12), (avif, 16, 12)] {
            let result = try CompanionImageProcessor.process(data, limits: acceptsRaw)
            #expect(result.mimeType == "image/jpeg" || result.mimeType == "image/png")
            #expect(result.bytes.data != data)
            #expect((result.width, result.height) == (width, height))
            #expect(properties(result.bytes.data)[kCGImagePropertyGPSDictionary] == nil)
        }
    }

    @Test func wideAndHighMegapixelPhotosPassThroughOrDecodeWithinTheRasterBudget() throws {
        for (width, height) in [(8064, 6048), (16_382, 3800)] {
            let packed = try packedPNG(width: width, height: height)
            let png = try #require(CGImageSourceCreateWithData(packed as CFData, nil))
            let raster = try #require(CGImageSourceCreateImageAtIndex(png, 0, nil))
            let clean = jpegFixtureWithoutMetadata(try #require(encode(raster, type: .jpeg)))
            let exact = try CompanionImageProcessor.process(clean, limits: limits)
            #expect(exact.bytes.data == clean)
            #expect((exact.width, exact.height) == (width, height))

            let source = clean.prefix(2) + jpegSegment(0xE9, Data("SECRET".utf8)) + clean.dropFirst(2)
            let fit = try CompanionImageProcessor.process(source, limits: limits)
            #expect(fit.bytes.data.count <= limits.maxImageBytes)
            #expect(fit.bytes.data.range(of: Data("SECRET".utf8)) == nil)
            #expect(fit.width * fit.height <= 32 * 1024 * 1024)
            #expect(fit.width * fit.height > 32_000_000)
            #expect(fit.width < width && fit.height < height)
            #expect(abs(fit.height - fit.width * height / width) <= 1)
            print("Large JPEG: \(source.count) bytes at \(width) × \(height) → \(fit.bytes.data.count) bytes at \(fit.width) × \(fit.height)")
        }
    }

    @Test func highDepthPNGDistinguishesOpaqueFromAlmostOpaqueAlpha() throws {
        for opacity in [UInt16.max, 65_000, 65_534] {
            let input = try packedPNG(width: 1600, height: 1200, opacity: opacity)
            #expect(input.count > limits.maxImageBytes)
            #expect(properties(input)[kCGImagePropertyDepth] as? Int == 16)
            #expect(properties(input)[kCGImagePropertyHasAlpha] as? Bool == true)
            let result = try CompanionImageProcessor.process(input, limits: limits)
            #expect(result.bytes.data.count <= limits.maxImageBytes)
            if opacity == UInt16.max {
                #expect(result.mimeType == "image/jpeg")
                #expect((result.width, result.height) == (1600, 1200))
            } else {
                #expect(result.mimeType == "image/png")
                #expect(properties(result.bytes.data)[kCGImagePropertyHasAlpha] as? Bool == true)
            }
            print("16-bit PNG alpha \(opacity): \(input.count) bytes at 1600 × 1200 → \(result.bytes.data.count) bytes at \(result.width) × \(result.height)")
        }
    }

    @Test func refusesUnreadableAndUnsupportedImages() throws {
        #expect(throws: CompanionImageProcessor.Failure.unreadable) { try CompanionImageProcessor.process(Data("not an image".utf8), limits: limits) }
        let photo = try #require(encode(bitmap(width: 20, height: 20), type: .jpeg))
        let webpOnly = CompanionAttachmentLimits(imageTypes: ["image/webp"], maxImageBytes: 1_000_000, maxCount: 1)
        #expect(throws: CompanionImageProcessor.Failure.unsupported) { try CompanionImageProcessor.process(photo, limits: webpOnly) }
    }
}

@Suite struct CompanionUserImageProjectionTests {
    private let reference = String(repeating: "a", count: 64) + ".png"

    @Test func echoedImageBlocksBecomeImagesWithFileNamesOnly() {
        var projector = CompanionChatProjector()
        projector.apply(.object(["sessionId": .string("s"), "seq": .integer(1), "type": .string("session_started"),
                                 "data": .object(["capabilities": .object(["images": .bool(true)])])]))
        #expect(projector.capabilities.contains(.images))
        projector.apply(.object(["sessionId": .string("s"), "seq": .integer(2), "type": .string("user_message"), "data": .object([
            "messageId": .string("m1"), "clientCommandId": .string("cmd"),
            "content": .array([
                .object(["type": .string("text"), "text": .string("Look at these")]),
                .object(["type": .string("image"), "mimeType": .string("image/png"), "mediaRef": .string(reference), "path": .string("/Users/me/Desktop/shot.png"), "width": .integer(1179), "height": .integer(2556)]),
                .object(["type": .string("image"), "mimeType": .string("image/jpeg"), "path": .string(#"C:\Users\me\photo.jpg"#)]),
                .object(["type": .string("image"), "mediaRef": .string("../../etc/passwd")])
            ])])]))
        guard case .message(let message)? = projector.items.last else { Issue.record("No message"); return }
        #expect(message.text == "Look at these", "Images are not text")
        #expect(message.clientCommandID == "cmd")
        #expect(message.images.map(\.mediaRef) == [reference, nil, nil], "Older or invalid references show as placeholders")
        #expect(message.images.map(\.name) == ["shot.png", "photo.jpg", nil])
        #expect(message.images.first?.width == 1179)
        #expect(Set(message.images.map(\.id)).count == 3)
    }

    @Test func imageCapabilityFollowsTheSession() {
        var projector = CompanionChatProjector()
        projector.updateCapabilities(.object(["images": .bool(true)]))
        projector.updateCapabilities(.object(["steer": .bool(true)]))
        #expect(projector.capabilities.contains(.images), "Absent keys keep their earlier value")
        projector.updateCapabilities(.object(["images": .bool(false)]))
        #expect(!projector.capabilities.contains(.images))
    }
}

@MainActor private final class AttachmentService: CompanionService {
    enum Outcome { case accept, reject(Error) }
    var uploads: [CompanionImageAttachment] = []
    var uploadOutcomes: [Outcome] = []
    var sent: [CompanionSendRequest] = []
    var sendOutcomes: [Outcome] = []
    func upload(_ image: CompanionImageAttachment, target: CompanionTarget) async throws -> String {
        uploads.append(image)
        if !uploadOutcomes.isEmpty, case .reject(let error) = uploadOutcomes.removeFirst() { throw error }
        return "upload-\(uploads.count)"
    }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt {
        sent.append(request)
        if !sendOutcomes.isEmpty, case .reject(let error) = sendOutcomes.removeFirst() { throw error }
        return .init(clientCommandID: request.clientCommandID)
    }
}

@Suite @MainActor struct CompanionAttachmentStoreTests {
    private let target = CompanionTarget(hostID: "host", projectID: "project", agentID: "agent")
    private func store(attachments: CompanionAttachmentLimits? = limits, capabilities: CompanionCapabilities = [.chat, .images],
                       clock: AnnexClock = .live) -> (CompanionStore, AttachmentService) {
        let service = AttachmentService()
        let store = CompanionStore(service: service, clock: clock)
        store.apply(.hosts([.init(id: "host", name: "Desk", endpoint: "desk.local", connection: .connected, projects: [
            .init(id: "project", name: "Project", agents: [.init(id: target, name: "Agent", subtitle: "", status: .idle, capabilities: capabilities)])
        ], attachments: attachments)]))
        return (store, service)
    }
    private func image(_ index: Int = 0) -> CompanionImageAttachment {
        .init(bytes: .init(Data([0x89, 0x50, UInt8(index)])), mimeType: "image/png", width: 10, height: 10)
    }
    private var lastMessage: (CompanionStore) -> CompanionMessage? {
        { store in
            guard case .message(let message)? = store.conversation(for: target).items.last else { return nil }
            return message
        }
    }

    @Test func attachingNeedsTheDesktopCapabilityAndAnImageSession() {
        #expect(store().0.attachmentLimits(for: target) == limits)
        #expect(store(attachments: nil).0.attachmentLimits(for: target) == nil, "An older desktop sends text only")
        #expect(store(capabilities: [.chat]).0.attachmentLimits(for: target) == nil, "The session must report images: true")
        #expect(store(capabilities: [.chat, .wake]).0.attachmentLimits(for: target) == nil, "A sleeping agent is woken with text")
    }

    @Test func attachmentsStopAtTheAdvertisedCount() {
        let (store, _) = store(attachments: .init(imageTypes: ["image/png"], maxImageBytes: 100, maxCount: 2))
        store.addAttachments([image(0), image(1), image(2)], to: target)
        #expect(store.attachmentDrafts[target]?.count == 2)
        store.removeAttachment(store.attachmentDrafts[target]![0].id, from: target)
        #expect(store.attachmentDrafts[target]?.count == 1)
    }

    @Test func uploadsEveryImageThenSendsOnceWithTheirIds() async {
        let (store, service) = store()
        store.addAttachments([image(0), image(1)], to: target)
        store.drafts[target] = "  Here they are "
        await store.sendDraft(to: target)
        #expect(service.uploads.count == 2)
        #expect(service.sent.count == 1)
        #expect(service.sent.first?.attachmentIDs == ["upload-1", "upload-2"])
        #expect(service.sent.first?.text == "Here they are")
        #expect(store.attachmentDrafts[target] == nil && store.drafts[target] == "")
        let message = lastMessage(store)
        #expect(message?.delivery == .accepted)
        #expect(message?.images.count == 2 && message?.images.allSatisfy { $0.local != nil } == true, "The bubble keeps the phone's copies")
    }

    @Test func imagesAloneCanBeSent() async {
        let (store, service) = store()
        store.addAttachments([image()], to: target)
        await store.sendDraft(to: target)
        #expect(service.sent.first?.text == "")
        #expect(service.sent.first?.attachmentIDs == ["upload-1"])
        store.drafts[target] = "   "
        await store.sendDraft(to: target)
        #expect(service.sent.count == 1, "Nothing to send without text or images")
    }

    @Test func expiredIdsAreUploadedAgainAndSentAsANewCommand() async {
        let (store, service) = store()
        service.sendOutcomes = [.reject(CompanionAttachmentError.attachmentUnavailable), .accept]
        store.addAttachments([image(0), image(1)], to: target)
        await store.sendDraft(to: target)
        #expect(service.uploads.count == 4)
        #expect(service.sent.map(\.attachmentIDs) == [["upload-1", "upload-2"], ["upload-3", "upload-4"]])
        #expect(service.sent[0].clientCommandID != service.sent[1].clientCommandID)
        let message = lastMessage(store)
        #expect(message?.clientCommandID == service.sent[1].clientCommandID)
        #expect(message?.delivery == .accepted)
        #expect(store.conversation(for: target).items.count == 1)
    }

    @Test func aRetryReusesUploadedIdsUnderANewCommandId() async throws {
        let (store, service) = store()
        service.sendOutcomes = [.reject(CompanionServiceError.rejected("Busy")), .accept]
        store.addAttachments([image()], to: target)
        await store.sendDraft(to: target)
        let failed = try #require(lastMessage(store))
        #expect(failed.delivery == .failed("Busy"))
        await store.retry(messageID: failed.id, target: target)
        #expect(service.uploads.count == 1, "Ids live for a day; the images aren't uploaded again")
        #expect(service.sent.map(\.attachmentIDs) == [["upload-1"], ["upload-1"]])
        #expect(service.sent[0].clientCommandID != service.sent[1].clientCommandID)
        #expect(lastMessage(store)?.delivery == .accepted)
    }

    @Test func aSessionThatRefusesImagesHidesTheAttachButton() async {
        let (store, service) = store()
        service.sendOutcomes = [.reject(CompanionAttachmentError.imagesNotSupported)]
        store.addAttachments([image()], to: target)
        await store.sendDraft(to: target)
        #expect(lastMessage(store)?.delivery == .failed(CompanionAttachmentError.imagesNotSupported.localizedDescription))
        #expect(store.attachmentLimits(for: target) == nil)
    }

    @Test func uploadFailuresShowOnTheBubbleWithoutSending() async {
        let (store, service) = store()
        service.uploadOutcomes = [.reject(CompanionServiceError.rejected("This image is too large for the computer."))]
        store.addAttachments([image()], to: target)
        store.drafts[target] = "caption"
        await store.sendDraft(to: target)
        #expect(service.sent.isEmpty)
        #expect(lastMessage(store)?.delivery == .failed("This image is too large for the computer."))
    }

    @Test func aShortRetryAfterIsWaitedOut() async {
        let clock = AnnexManualClock()
        let (store, service) = store(clock: clock.clock)
        service.uploadOutcomes = [.reject(CompanionAttachmentError.rateLimited(retryAfter: 3)), .accept]
        store.addAttachments([image()], to: target)
        let sending = Task { await store.sendDraft(to: target) }
        await clock.waitForSleepers(1)
        clock.advance(by: .milliseconds(2999))
        #expect(clock.sleeperCount == 1, "Still waiting out Retry-After")
        #expect(service.uploads.count == 1)
        #expect(lastMessage(store)?.delivery == .uploading(completed: 0, total: 1))
        clock.advance(by: .milliseconds(1))
        await sending.value
        #expect(service.uploads.count == 2)
        #expect(service.sent.first?.attachmentIDs == ["upload-2"])
        let (limited, limitedService) = self.store()
        limitedService.uploadOutcomes = [.reject(CompanionAttachmentError.rateLimited(retryAfter: 600))]
        limited.addAttachments([image()], to: target)
        await limited.sendDraft(to: target)
        #expect(limitedService.uploads.count == 1, "A long wait is left to the user")
        #expect(lastMessage(limited)?.delivery == .failed(CompanionAttachmentError.rateLimited(retryAfter: 600).localizedDescription))
    }

    /// Without Retry-After the store waits 5 s, at most twice; a third refusal is the user's to retry.
    @Test func aRateLimitWithoutRetryAfterWaitsFiveSecondsAtMostTwice() async {
        let clock = AnnexManualClock()
        let (store, service) = store(clock: clock.clock)
        let limited = CompanionAttachmentError.rateLimited(retryAfter: nil)
        service.uploadOutcomes = [.reject(limited), .reject(limited), .reject(limited)]
        store.addAttachments([image()], to: target)
        let sending = Task { await store.sendDraft(to: target) }
        for attempt in 1...2 {
            await clock.waitForSleepers(1)
            #expect(service.uploads.count == attempt)
            clock.advance(by: .seconds(5))
        }
        await sending.value
        #expect(service.uploads.count == 3)
        #expect(service.sent.isEmpty)
        #expect(lastMessage(store)?.delivery == .failed(limited.localizedDescription))
    }

    /// Leaving the conversation mid-wait cancels the wait; nothing more is uploaded or sent.
    @Test func cancellingDuringARateLimitWaitStopsTheUpload() async {
        let clock = AnnexManualClock()
        let (store, service) = store(clock: clock.clock)
        service.uploadOutcomes = [.reject(CompanionAttachmentError.rateLimited(retryAfter: 2)), .accept]
        store.addAttachments([image()], to: target)
        let sending = Task { await store.sendDraft(to: target) }
        await clock.waitForSleepers(1)
        sending.cancel()
        await sending.value
        #expect(clock.sleeperCount == 0)
        #expect(service.uploads.count == 1)
        #expect(service.sent.isEmpty)
    }

    @Test func theEchoKeepsThePhonesCopyOfEachImage() async throws {
        let (store, service) = store()
        store.addAttachments([image()], to: target)
        await store.sendDraft(to: target)
        let commandID = try #require(service.sent.first?.clientCommandID)
        let reference = String(repeating: "b", count: 64) + ".png"
        store.apply(.upsert(target, .message(.init(id: "m1", role: .user, text: "", clientCommandID: commandID,
                                                   images: [.init(id: "m1-image-0", mimeType: "image/png", mediaRef: reference)])), sequence: 3))
        let items = store.conversation(for: target).items
        #expect(items.count == 1, "The echo replaces the optimistic bubble")
        let echoed = try #require(lastMessage(store))
        #expect(echoed.id == "m1")
        #expect(echoed.images.first?.mediaRef == reference)
        #expect(echoed.images.first?.local != nil, "Shown from the phone even with Rich chat content off")
        let content = try await store.content(.localImage("m1-image-0"), target: target)
        #expect(content.bytes == Data([0x89, 0x50, 0]))
        // A full timeline from the desktop keeps it too.
        store.apply(.timeline(target, items: [.message(.init(id: "m1", role: .user, text: "", clientCommandID: commandID,
                                                             images: [.init(id: "m1-image-0", mediaRef: reference)]))], sequence: 4, reset: false))
        #expect(lastMessage(store)?.images.first?.local != nil)
    }
}

private actor AttachmentTransport: AnnexTransporting {
    private var continuation: AsyncThrowingStream<AnnexTransportEvent, Error>.Continuation?
    private(set) var commands: [AnnexCommand] = []
    private(set) var uploads: [(agent: String, mime: String)] = []
    func events() -> AsyncThrowingStream<AnnexTransportEvent, Error> {
        let pair = AsyncThrowingStream<AnnexTransportEvent, Error>.makeStream()
        continuation = pair.continuation
        return pair.stream
    }
    func connect() { continuation?.yield(.connection(.connected)) }
    func disconnect() {}
    func read(_ route: AnnexReadRoute) throws -> AnnexJSON {
        switch route {
        case .capabilities:
            return .object(["version": .integer(1), "epoch": .string("epoch"), "controlAuth": .string("mtls-pinned-client"), "client": .object(["version": .string("0.43.0")]), "controlAvailable": .bool(true),
                            "idempotency": .object(["scope": .string("peer-and-epoch"), "maxEntries": .integer(256), "ttlMs": .integer(60000)]),
                            "commands": .array([.string("chat.send")]),
                            "attachments": .object(["version": .integer(1), "imageTypes": .array([.string("image/png"), .string("image/jpeg")]),
                                                    "maxImageBytes": .integer(3_932_160), "maxCount": .integer(10)])])
        case .projects: return .array([.object(["id": .string("project"), "name": .string("Project")])])
        case .agents: return .array([.object(["id": .string("agent"), "name": .string("Agent"), "status": .string("running"), "executionMode": .string("chat")])])
        case .chat:
            return .object(["sessionId": .string("session"), "state": .string("idle"), "events": .array([]),
                            "capabilities": .object(["images": .bool(true)])])
        default: throw AnnexTransportError.unsupportedCapability("fixture")
        }
    }
    func upload(agentID: String, data: Data, mimeType: String) throws -> AnnexAttachmentUpload {
        uploads.append((agentID, mimeType))
        if uploads.count > 1 { throw AnnexTransportError.rateLimited(code: "rate_limited", retryAfterSeconds: 7) }
        return try JSONDecoder().decode(AnnexAttachmentUpload.self, from: Data(#"{"version":1,"attachmentId":"att-1","mimeType":"image/png","bytes":3}"#.utf8))
    }
    func execute(_ command: AnnexCommand) throws -> AnnexCommandReceipt {
        commands.append(command)
        return try JSONDecoder().decode(AnnexCommandReceipt.self, from: Data(#"{"version":1,"commandId":"\#(command.commandID)","epoch":"epoch","status":"rejected","error":{"code":"attachment_unavailable","message":"gone"}}"#.utf8))
    }
}

@Suite @MainActor struct CompanionLiveAttachmentTests {
    private let target = CompanionTarget(hostID: "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef", projectID: "project", agentID: "agent")

    @Test func liveServiceGatesUploadsAndMapsTheDesktopsAnswers() async throws {
        let transport = AttachmentTransport()
        let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 8443), verifiedHostID: target.hostID,
                                       verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "01", count: 32)))
        let service = CompanionLiveService()
        let store = CompanionStore(service: service)
        store.start()
        defer { store.stop(); service.remove(hostID: target.hostID) }
        await service.register(.init(host: host, alias: "Fixture", transport: transport))
        try await waitUntil { store.hosts.first?.connection == .connected }
        await store.load(target)
        try await waitUntil { store.attachmentLimits(for: target) != nil }
        #expect(store.attachmentLimits(for: target)?.imageTypes == ["image/png", "image/jpeg"])

        let image = CompanionImageAttachment(bytes: .init(Data([1, 2, 3])), mimeType: "image/png", width: 1, height: 1)
        #expect(try await service.upload(image, target: target) == "att-1")
        await #expect(throws: CompanionAttachmentError.rateLimited(retryAfter: 7)) { try await service.upload(image, target: target) }
        await #expect(throws: CompanionAttachmentError.attachmentUnavailable) {
            try await service.send(.init(target: target, text: "", clientCommandID: "cmd", isSteering: false, attachmentIDs: ["att-1"]))
        }
        let command = try #require(await transport.commands.first)
        #expect(try JSONDecoder().decode(AnnexJSON.self, from: command.encoded())["attachmentIds"] == .array([.string("att-1")]))
    }

    @Test func uploadErrorsMapToWhatThePhoneCanDo() {
        func mapped(_ error: AnnexTransportError) -> String { CompanionLiveService.uploadError(error).localizedDescription }
        #expect(CompanionLiveService.uploadError(AnnexTransportError.rejected(status: 409, code: "images_not_supported")) as? CompanionAttachmentError == .imagesNotSupported)
        #expect(mapped(.rejected(status: 409, code: "not_chat")) == CompanionLiveService.notChatMessage)
        #expect(mapped(.rejected(status: 413, code: "too_large")).contains("too large"))
        #expect(mapped(.rejected(status: 415, code: "unsupported_image")).contains("can't read"))
        #expect(CompanionLiveService.uploadError(AnnexTransportError.rateLimited(code: "quota_exceeded", retryAfterSeconds: 60)) as? CompanionAttachmentError == .rateLimited(retryAfter: 60))
        #expect(CompanionLiveService.uploadError(URLError(.timedOut)) is CompanionServiceError, "A lost upload can simply be tried again")
    }
}
