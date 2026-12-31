import AnnexTestSupport
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Testing
import zlib
@testable import ClubhouseTransport
@testable import CompanionDomain

private let limits = CompanionAttachmentLimits(imageTypes: ["image/png", "image/jpeg", "image/gif", "image/webp"], maxImageBytes: 3_932_160, maxCount: 10)

/// Left half red, right half blue, so a rotation shows in the pixels as well as the size.
private func bitmap(width: Int, height: Int, alpha: Bool = false, noise: Bool = false, opaqueAlpha: Bool = false, noiseRows: Int? = nil) -> CGImage {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: alpha || opaqueAlpha ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue)!
    if noise, let pixels = context.data?.bindMemory(to: UInt8.self, capacity: context.bytesPerRow * height) {
        var seed: UInt32 = 7
        context.setFillColor(red: 0.15, green: 0.18, blue: 0.22, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        func sample() -> UInt8 {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return UInt8(truncatingIfNeeded: seed >> 24)
        }
        for row in 0..<(noiseRows ?? height) {
            for column in 0..<width {
                let offset = row * context.bytesPerRow + column * 4
                let opacity = alpha ? sample() : 255
                for channel in 0..<3 {
                    pixels[offset + channel] = UInt8(Int(sample()) * Int(opacity) / 255)
                }
                pixels[offset + 3] = opacity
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
        let jpeg = try #require(encode(bitmap(width: 4000, height: 3000), type: .jpeg, properties: [kCGImagePropertyOrientation: 1]))

        let gifBytes = NSMutableData()
        let gifEncoder = try #require(CGImageDestinationCreateWithData(gifBytes, UTType.gif.identifier as CFString, 2, nil))
        let frame = bitmap(width: 80, height: 60)
        let frameProperties = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.2]]
        CGImageDestinationAddImage(gifEncoder, frame, frameProperties as CFDictionary)
        CGImageDestinationAddImage(gifEncoder, bitmap(width: 80, height: 60, noise: true), frameProperties as CFDictionary)
        try #require(CGImageDestinationFinalize(gifEncoder))
        let gif = gifBytes as Data
        let gifSource = try #require(CGImageSourceCreateWithData(gif as CFData, nil))
        #expect(CGImageSourceGetCount(gifSource) == 2)

        // ImageIO can read WebP but doesn't supply a WebP encoder. This is a plain 1×1 VP8 image.
        let webp = try #require(Data(base64Encoded: "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA"))
        for (input, mime, width, height) in [(png, "image/png", 2796, 1290), (jpeg, "image/jpeg", 4000, 3000),
                                             (gif, "image/gif", 80, 60), (webp, "image/webp", 1, 1)] {
            let result = try CompanionImageProcessor.process(input, limits: limits)
            #expect(result.bytes.data == input, "Exact passthrough for \(mime)")
            #expect(result.mimeType == mime)
            #expect((result.width, result.height) == (width, height))
        }
    }

    @Test func theDesktopByteLimitIsInclusive() throws {
        // Pad a valid JPEG with application segments to reach the exact negotiated limit.
        let jpeg = try #require(encode(bitmap(width: 20, height: 10), type: .jpeg))
        var padded = Data(jpeg.prefix(2))
        var remaining = limits.maxImageBytes - jpeg.count
        while remaining > 0 {
            // Don't leave a tail smaller than the four-byte segment header.
            let size = remaining <= 65_537 ? remaining : min(65_537, remaining - 4)
            let payloadSize = size - 2
            padded.append(contentsOf: [0xff, 0xef, UInt8(payloadSize >> 8), UInt8(truncatingIfNeeded: payloadSize)])
            padded.append(Data(count: size - 4))
            remaining -= size
        }
        padded.append(jpeg.dropFirst(2))
        #expect(padded.count == limits.maxImageBytes)
        #expect(try CompanionImageProcessor.process(padded, limits: limits).bytes.data == padded)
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
        let bmp = try #require(encode(bitmap(width: 30, height: 20), type: .bmp))
        let tiff = try #require(encode(bitmap(width: 30, height: 20), type: .tiff))
        for invalid in [Data(), Data("%PDF-1.7".utf8), Data("<svg></svg>".utf8), bmp, tiff,
                        signature, signature + Data("spoofed PNG".utf8), Data(png.prefix(png.count / 2)),
                        Data(png.dropLast()), Data(jpeg.dropLast(2))] {
            #expect(throws: CompanionImageProcessor.Failure.unreadable) {
                try CompanionImageProcessor.process(invalid, limits: limits)
            }
        }
    }

    @Test func rejectsOversizedPNGDimensionsFromTheHeader() throws {
        func bigEndian(_ value: UInt32) -> [UInt8] {
            withUnsafeBytes(of: value.bigEndian) { Array($0) }
        }
        func chunk(_ name: String, payload: Data = Data()) -> Data {
            let body = Data(name.utf8) + payload
            let checksum = body.withUnsafeBytes { buffer in
                crc32(0, buffer.bindMemory(to: UInt8.self).baseAddress, UInt32(buffer.count))
            }
            return Data(bigEndian(UInt32(payload.count))) + body + Data(bigEndian(UInt32(checksum)))
        }

        for (width, height) in [(CompanionImageProcessor.maximumInputDimension + 1, 1), (4096, 8193)] {
            // Encode packed 1-bit scanlines directly. Even the oversized fixture needs only 4 MiB of
            // zero-filled scanlines and no decoded bitmap, while ImageIO sees a valid PNG header.
            let scanlines = Data(count: ((width + 7) / 8 + 1) * height)
            var compressedSize = compressBound(UInt(scanlines.count))
            var compressed = Data(count: Int(compressedSize))
            let status = compressed.withUnsafeMutableBytes { output in
                scanlines.withUnsafeBytes { input in
                    compress2(output.bindMemory(to: UInt8.self).baseAddress, &compressedSize,
                              input.bindMemory(to: UInt8.self).baseAddress, UInt(input.count), Z_BEST_COMPRESSION)
                }
            }
            try #require(status == Z_OK)
            compressed.count = Int(compressedSize)
            let dimensions = bigEndian(UInt32(width)) + bigEndian(UInt32(height))
            let header = Data(dimensions + [1, 0, 0, 0, 0]) // 1-bit grayscale, standard filters, no interlace.
            let input = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
                + chunk("IHDR", payload: header) + chunk("IDAT", payload: compressed) + chunk("IEND")
            let info = properties(input)
            #expect(info[kCGImagePropertyPixelWidth] as? Int == width)
            #expect(info[kCGImagePropertyPixelHeight] as? Int == height)
            #expect(throws: CompanionImageProcessor.Failure.unreadable) {
                try CompanionImageProcessor.process(input, limits: limits)
            }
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
