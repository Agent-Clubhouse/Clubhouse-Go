import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Darwin)
import Darwin
#endif
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

/// Deterministic mutation-efficacy tests for Track M8 file, archive, export, temporary-copy,
/// and pasted-image security invariants (`CompanionZIPListing`, `CompanionMediaPreview`,
/// `CompanionArtifactExport`, `CompanionHTMLTemporaryCopy`, `CompanionPastedImages`).
@Suite struct CompanionFileSecurityMutationEfficacyTests {

    // MARK: - ZIP Listing & Media Preview Helpers

    private static let defaultZIPCaps: AnnexJSON = .object([
        "maxEntries": .integer(1000),
        "maxDirectoryEntries": .integer(10000),
        "maxNameBytes": .integer(1024),
        "maxCentralDirectoryBytes": .integer(4_194_304),
        "maxTotalUncompressedBytes": .integer(1_073_741_824),
        "maxCompressionRatio": .integer(1000)
    ])

    private static func zipEntry(
        _ name: String,
        compressed: Int64 = 5,
        uncompressed: Int64 = 10,
        directory: Bool = false
    ) -> AnnexJSON {
        .object([
            "name": .string(name),
            "compressedSize": .integer(compressed),
            "uncompressedSize": .integer(uncompressed),
            "isDirectory": .bool(directory)
        ])
    }

    private static func zipListing(
        _ entries: [AnnexJSON],
        kind: String = "zip",
        count: Int64? = nil,
        truncated: Bool = false,
        caps: AnnexJSON = defaultZIPCaps,
        extra: [String: AnnexJSON] = [:]
    ) -> AnnexJSON {
        var object: [String: AnnexJSON] = [
            "kind": .string(kind),
            "entries": .array(entries),
            "entryCount": .integer(count ?? Int64(entries.count)),
            "truncated": .bool(truncated),
            "caps": caps
        ]
        for (key, value) in extra { object[key] = value }
        return .object(object)
    }

    // MARK: - M1: CompanionZIPListing & CompanionMediaPreview

    @Test func zipEntryDepthTracksDirectoriesEmptySegmentsAndClampsBetweenZeroAndEight() throws {
        let specs: [(name: String, isDirectory: Bool, expectedDepth: Int)] = [
            ("readme.txt", false, 0),
            ("docs/", true, 0),
            ("docs", true, 0),
            ("docs/sub/", true, 1),
            ("docs/sub/file.txt", false, 2),
            ("/absolute", false, 1),
            ("a//b.txt", false, 2),
            ("1/2/3/4/5/6/7/8/file.txt", false, 8),
            ("1/2/3/4/5/6/7/8/9/10/file.txt", false, 8),
            ("1/2/3/4/5/6/7/8/9/", true, 8)
        ]
        let json = Self.zipListing(specs.map { Self.zipEntry($0.name, directory: $0.isDirectory) })
        let listing = try CompanionZIPListing(json: json, capabilityAvailable: true)
        for (entry, spec) in zip(listing.entries, specs) {
            #expect(entry.depth == spec.expectedDepth, "Unexpected depth for \(spec.name)")
        }
    }

    @Test func zipListingEnforcesKindCapsEnvelopeAndEmptyArchiveBoundaries() throws {
        // Empty 0-entry archive is valid.
        let empty = try CompanionZIPListing(
            json: Self.zipListing([], count: 0, truncated: false),
            capabilityAvailable: true,
            advertisedCaps: .v1
        )
        #expect(empty.entries.isEmpty)
        #expect(empty.entryCount == 0)
        #expect(!empty.truncated)

        // Non-zip kind must be rejected.
        for wrongKind in ["tar", "folder", "text", ""] {
            #expect(throws: AnnexTransportError.self) {
                _ = try CompanionZIPListing(
                    json: Self.zipListing([Self.zipEntry("a.txt")], kind: wrongKind),
                    capabilityAvailable: true
                )
            }
        }

        // Unsupported caps (exceeding v1 ceilings or zero) must be rejected.
        let overMaxEntriesCaps: AnnexJSON = .object([
            "maxEntries": .integer(1001),
            "maxDirectoryEntries": .integer(10000),
            "maxNameBytes": .integer(1024),
            "maxCentralDirectoryBytes": .integer(4_194_304),
            "maxTotalUncompressedBytes": .integer(1_073_741_824),
            "maxCompressionRatio": .integer(1000)
        ])
        let zeroRatioCaps: AnnexJSON = .object([
            "maxEntries": .integer(1000),
            "maxDirectoryEntries": .integer(10000),
            "maxNameBytes": .integer(1024),
            "maxCentralDirectoryBytes": .integer(4_194_304),
            "maxTotalUncompressedBytes": .integer(1_073_741_824),
            "maxCompressionRatio": .integer(0)
        ])
        for badCaps in [overMaxEntriesCaps, zeroRatioCaps] {
            #expect(throws: AnnexTransportError.self) {
                _ = try CompanionZIPListing(
                    json: Self.zipListing([Self.zipEntry("a.txt")], caps: badCaps),
                    capabilityAvailable: true
                )
            }
        }

        // Advertised host caps must match payload caps exactly.
        let tighterCaps = AnnexZIPListingCaps(
            maxEntries: 500,
            maxDirectoryEntries: 5000,
            maxNameBytes: 512,
            maxCentralDirectoryBytes: 1_048_576,
            maxTotalUncompressedBytes: 64 * 1024 * 1024,
            maxCompressionRatio: 100
        )
        #expect(throws: AnnexTransportError.self) {
            _ = try CompanionZIPListing(
                json: Self.zipListing([Self.zipEntry("a.txt")]),
                capabilityAvailable: true,
                advertisedCaps: tighterCaps
            )
        }

        // Stray inline text or raw base64 archive bytes must never be accepted alongside a ZIP listing.
        #expect(throws: AnnexTransportError.self) {
            _ = try CompanionZIPListing(
                json: Self.zipListing([Self.zipEntry("a.txt")], extra: ["text": .string("inline")]),
                capabilityAvailable: true
            )
        }
        #expect(throws: AnnexTransportError.self) {
            _ = try CompanionZIPListing(
                json: Self.zipListing([Self.zipEntry("a.txt")], extra: ["base64": .string("UEsDBAo=")]),
                capabilityAvailable: true
            )
        }
    }

    @Test func zipListingEnforcesExactByteNameSizeRatioDirectoryAndTruncationBounds() throws {
        // Exact maxDirectoryEntries boundary is accepted; +1 is rejected.
        let atDirLimit = try CompanionZIPListing(
            json: Self.zipListing([Self.zipEntry("a.txt")], count: 10000, truncated: true),
            capabilityAvailable: true
        )
        #expect(atDirLimit.entryCount == 10000)
        #expect(atDirLimit.truncated)
        #expect(throws: AnnexTransportError.self) {
            _ = try CompanionZIPListing(
                json: Self.zipListing([Self.zipEntry("a.txt")], count: 10001, truncated: true),
                capabilityAvailable: true
            )
        }

        // truncated == true requires entryCount > entries.count strictly.
        #expect(throws: AnnexTransportError.self) {
            _ = try CompanionZIPListing(
                json: Self.zipListing([Self.zipEntry("a.txt")], count: 1, truncated: true),
                capabilityAvailable: true
            )
        }

        // UTF-8 byte budget (not Character count): 512 x "é" == 1024 bytes passes, 513 x "é" == 1026 bytes fails.
        let exactUTF8Name = String(repeating: "é", count: 512)
        #expect(exactUTF8Name.utf8.count == 1024)
        let exactNameListing = try CompanionZIPListing(
            json: Self.zipListing([Self.zipEntry(exactUTF8Name)]),
            capabilityAvailable: true
        )
        #expect(exactNameListing.entries.first?.name == exactUTF8Name)

        let overUTF8Name = String(repeating: "é", count: 513)
        #expect(overUTF8Name.count == 513 && overUTF8Name.utf8.count == 1026)
        #expect(throws: AnnexTransportError.self) {
            _ = try CompanionZIPListing(
                json: Self.zipListing([Self.zipEntry(overUTF8Name)]),
                capabilityAvailable: true
            )
        }

        // Negative compressedSize is refused; 0/0 empty entry is allowed; 0/1 is refused.
        #expect(throws: AnnexTransportError.self) {
            _ = try CompanionZIPListing(
                json: Self.zipListing([Self.zipEntry("neg.bin", compressed: -1, uncompressed: 0)]),
                capabilityAvailable: true
            )
        }
        let zeroEntry = try CompanionZIPListing(
            json: Self.zipListing([Self.zipEntry("empty.txt", compressed: 0, uncompressed: 0)]),
            capabilityAvailable: true
        )
        #expect(zeroEntry.entries.first?.compressedSize == 0)
        #expect(throws: AnnexTransportError.self) {
            _ = try CompanionZIPListing(
                json: Self.zipListing([Self.zipEntry("zero-div.bin", compressed: 0, uncompressed: 1)]),
                capabilityAvailable: true
            )
        }

        // Exact compression ratio (5000 / 5 == 1000) is allowed; 5001 / 5 is refused.
        let exactRatio = try CompanionZIPListing(
            json: Self.zipListing([Self.zipEntry("edge.bin", compressed: 5, uncompressed: 5000)]),
            capabilityAvailable: true
        )
        #expect(exactRatio.entries.first?.uncompressedSize == 5000)
        #expect(throws: AnnexTransportError.self) {
            _ = try CompanionZIPListing(
                json: Self.zipListing([Self.zipEntry("bomb.bin", compressed: 5, uncompressed: 5001)]),
                capabilityAvailable: true
            )
        }

        // Cumulative maxTotalUncompressedBytes (1 GiB): exact sum allowed, sum across entries > 1 GiB refused.
        let halfGiB: Int64 = 536_870_912
        let atTotalCap = try CompanionZIPListing(
            json: Self.zipListing([
                Self.zipEntry("part1.bin", compressed: halfGiB, uncompressed: halfGiB),
                Self.zipEntry("part2.bin", compressed: halfGiB, uncompressed: halfGiB)
            ]),
            capabilityAvailable: true
        )
        #expect(atTotalCap.entries.count == 2)
        #expect(throws: AnnexTransportError.self) {
            _ = try CompanionZIPListing(
                json: Self.zipListing([
                    Self.zipEntry("part1.bin", compressed: 600_000_000, uncompressed: 600_000_000),
                    Self.zipEntry("part2.bin", compressed: 600_000_000, uncompressed: 600_000_000)
                ]),
                capabilityAvailable: true
            )
        }
    }

    @Test func mediaPreviewAllowlistsAudioAndVideoKindsAndMapsExtensions() throws {
        let bytes = Data([0x01, 0x02, 0x03, 0x04])
        let expectedAudio: [(String, String)] = [
            ("audio/mpeg", "mp3"),
            ("audio/mp4", "m4a"),
            ("audio/aac", "aac"),
            ("audio/wav", "wav"),
            ("audio/ogg", "ogg"),
            ("audio/flac", "flac")
        ]
        for (mime, ext) in expectedAudio {
            let payload = try CompanionMediaPreview.payload(
                CompanionContent(kind: "audio", name: "clip", mimeType: mime, size: bytes.count, bytes: bytes)
            )
            #expect(payload.fileExtension == ext)
            #expect(payload.bytes == bytes)
        }
        let expectedVideo: [(String, String)] = [
            ("video/mp4", "mp4"),
            ("video/webm", "webm"),
            ("video/ogg", "ogv")
        ]
        for (mime, ext) in expectedVideo {
            let payload = try CompanionMediaPreview.payload(
                CompanionContent(kind: "video", name: "clip", mimeType: mime, size: bytes.count, bytes: bytes)
            )
            #expect(payload.fileExtension == ext)
            #expect(payload.bytes == bytes)
        }
        #expect(throws: CompanionContentError.self) {
            _ = try CompanionMediaPreview.payload(
                CompanionContent(kind: "video", name: "clip", mimeType: nil, size: bytes.count, bytes: bytes)
            )
        }
    }

    // MARK: - M2: CompanionArtifactExport

    #if canImport(ImageIO) && canImport(UniformTypeIdentifiers)
    private static func makeImageBytes(_ type: UTType, width: Int = 16, height: Int = 16) -> Data {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    private static func makeMinimalPDFBytes() -> Data {
        let data = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 64, height: 64)
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)!
        context.beginPDFPage(nil)
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    @Test func artifactExportSupportedTypesIncludePDFSVGAndStayDeterministicallySorted() {
        let types = CompanionArtifactExport.supportedContentTypes
        #expect(types.contains(.pdf))
        #expect(types.contains(.svg))
        #expect(types.contains(.png))
        let identifiers = types.map(\.identifier)
        #expect(identifiers == identifiers.sorted())
    }

    @Test func artifactExportEnforcesCompletenessSizeCapFolderAndTypeValidation() throws {
        let pdfBytes = Self.makeMinimalPDFBytes()
        let svgBytes = Data("<svg xmlns=\"http://www.w3.org/2000/svg\"/>".utf8)

        // Valid PDF and SVG exports succeed.
        let pdfExport = try CompanionArtifactExport(
            content: CompanionContent(kind: "pdf", name: "report.pdf", bytes: pdfBytes)
        )
        #expect(pdfExport.contentType == .pdf)
        #expect(pdfExport.filename == "report.pdf")
        #expect(pdfExport.bytes == pdfBytes)

        let svgExport = try CompanionArtifactExport(
            content: CompanionContent(kind: "image", name: "diagram.svg", mimeType: "image/svg+xml", bytes: svgBytes)
        )
        #expect(svgExport.contentType == .svg)
        #expect(svgExport.filename == "diagram.svg")

        // Empty payloads must be refused even for PDF or SVG kinds.
        #expect(throws: CompanionContentError.self) {
            _ = try CompanionArtifactExport(content: CompanionContent(kind: "pdf", name: "empty.pdf", bytes: Data()))
        }
        #expect(throws: CompanionContentError.self) {
            _ = try CompanionArtifactExport(
                content: CompanionContent(kind: "image", name: "empty.svg", mimeType: "image/svg+xml", bytes: Data())
            )
        }

        // Exact 8 MiB boundary is accepted.
        let exactLimitPDF = Data(repeating: 0x20, count: CompanionContent.maximumPreviewBytes)
        let maxExport = try CompanionArtifactExport(
            content: CompanionContent(kind: "pdf", name: "max.pdf", bytes: exactLimitPDF)
        )
        #expect(maxExport.bytes.count == CompanionContent.maximumPreviewBytes)

        // Content with a folder listing attached must be refused even when kind/bytes look valid.
        let folder = CompanionFolderListing(path: "/tmp/dir", name: "dir", entries: [], truncated: false)
        var folderContent = CompanionContent(kind: "pdf", name: "dir.pdf", bytes: pdfBytes)
        folderContent.folder = folder
        #expect(throws: CompanionContentError.self) {
            _ = try CompanionArtifactExport(content: folderContent)
        }

        // ImageIO recognizes PDF as com.adobe.pdf (not conforming to .image): kind=="image" must refuse PDF bytes.
        let source = try #require(CGImageSourceCreateWithData(pdfBytes as CFData, nil))
        let detected = try #require(CGImageSourceGetType(source))
        #expect(UTType(detected as String) == .pdf)
        #expect(throws: CompanionContentError.self) {
            _ = try CompanionArtifactExport(
                content: CompanionContent(kind: "image", name: "spoof.png", mimeType: "image/png", bytes: pdfBytes)
            )
        }

        // Non-image kind with image/svg+xml MIME must be refused.
        #expect(throws: CompanionContentError.self) {
            _ = try CompanionArtifactExport(
                content: CompanionContent(kind: "text", name: "diagram.svg", mimeType: "image/svg+xml", bytes: svgBytes)
            )
        }

        // Image kind with non-ImageIO bytes and non-SVG MIME must be refused.
        #expect(throws: CompanionContentError.self) {
            _ = try CompanionArtifactExport(
                content: CompanionContent(kind: "image", name: "raw.png", mimeType: "image/png", bytes: Data("plain".utf8))
            )
        }
    }

    @Test func artifactExportFilenameSanitizesExtensionsDotsLengthAndEmptyFallbacks() throws {
        let jpegBytes = Self.makeImageBytes(.jpeg)
        let pngBytes = Self.makeImageBytes(.png)
        let pdfBytes = Self.makeMinimalPDFBytes()

        // Lowercases and preserves valid matching alias extension (.JPG -> .jpg rather than .JPG or .jpeg).
        let jpegExport = try CompanionArtifactExport(
            content: CompanionContent(kind: "image", name: "Vacation.JPG", bytes: jpegBytes)
        )
        #expect(jpegExport.contentType == .jpeg)
        #expect(jpegExport.filename == "Vacation.jpg")

        let upperPNG = try CompanionArtifactExport(
            content: CompanionContent(kind: "image", name: "Screen.PNG", bytes: pngBytes)
        )
        #expect(upperPNG.filename == "Screen.png")

        // Trims leading/trailing dots and whitespace from sanitized stem.
        let dotted = try CompanionArtifactExport(
            content: CompanionContent(kind: "image", name: "  ...hidden... .png", bytes: pngBytes)
        )
        #expect(dotted.filename == "hidden.png")

        // Keeps exactly 180 UTF-8 bytes in stem and drops byte 181+.
        let exact180 = String(repeating: "a", count: 180)
        let at180 = try CompanionArtifactExport(
            content: CompanionContent(kind: "image", name: exact180 + ".png", bytes: pngBytes)
        )
        #expect(at180.filename == exact180 + ".png")

        let over180 = try CompanionArtifactExport(
            content: CompanionContent(kind: "image", name: exact180 + "xyz.png", bytes: pngBytes)
        )
        #expect(over180.filename == exact180 + ".png")

        // Empty sanitized stem falls back to "image" for images and "document" for PDFs.
        let emptyImage = try CompanionArtifactExport(
            content: CompanionContent(kind: "image", name: "...:::.png", bytes: pngBytes)
        )
        #expect(emptyImage.filename == "image.png")

        let emptyPDF = try CompanionArtifactExport(
            content: CompanionContent(kind: "pdf", name: "...:::.pdf", bytes: pdfBytes)
        )
        #expect(emptyPDF.filename == "document.pdf")
    }
    #endif

    // MARK: - M4: CompanionPastedImages

    #if canImport(ImageIO) && canImport(UniformTypeIdentifiers)
    private static let pasteLimits = CompanionAttachmentLimits(
        imageTypes: ["image/png", "image/jpeg"],
        maxImageBytes: 3_932_160,
        maxCount: 3
    )

    @Test func pastedImagesAcceptedTypesAndProviderFailureEdgeCases() async {
        #expect(CompanionPastedImages.acceptedTypes == [.image, .fileURL])

        // Provider claiming an image representation that yields nil data must produce .unreadable, not .notImage.
        let failingImageProvider = NSItemProvider()
        failingImageProvider.registerDataRepresentation(for: .png) { completion in
            completion(nil, URLError(.cannotDecodeRawData))
            return nil
        }
        #expect(await CompanionPastedImages.load(failingImageProvider) == .unreadable)

        // Non-file URL stored in a .fileURL representation must stay .notImage (never treated as local file).
        let remoteURLProvider = NSItemProvider()
        let remoteURL = URL(string: "https://example.invalid/photo.png")!
        remoteURLProvider.registerDataRepresentation(for: .fileURL) { completion in
            completion(remoteURL.dataRepresentation, nil)
            return nil
        }
        #expect(await CompanionPastedImages.load(remoteURLProvider) == .notImage)
    }

    #if canImport(Darwin)
    @Test func pastedImageFileEnforcesExactMaximumInputBytesBoundary() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("m8-paste-cap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func makeSparseFile(named name: String, byteSize: Int64) throws -> URL {
            let url = dir.appendingPathComponent(name)
            let fd = open(url.path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
            try #require(fd >= 0)
            defer { close(fd) }
            try #require(ftruncate(fd, byteSize) == 0)
            return url
        }

        let maxBytes = Int64(CompanionImageProcessor.maximumInputBytes)
        let overURL = try makeSparseFile(named: "over.png", byteSize: maxBytes + 1)
        let over = CompanionPastedImages.content(ofFile: overURL)
        #expect(over == .sourceTooLarge)
        let batch = await CompanionPastedImages.attachments(from: [over], limits: Self.pasteLimits, remaining: 1)
        #expect(batch.problem == CompanionImageProcessor.Failure.sourceTooLarge.localizedDescription)

        let exactURL = try makeSparseFile(named: "exact.png", byteSize: maxBytes)
        switch CompanionPastedImages.content(ofFile: exactURL) {
        case .image(let data):
            #expect(data.count == CompanionImageProcessor.maximumInputBytes)
        case .notImage, .unreadable, .sourceTooLarge:
            Issue.record("Expected exact maximumInputBytes image file to be readable")
        }
    }
    #endif

    @Test func pastedImagesBatchHandlesUnreadableTookItemNilLimitsNegativeRoomAndCombinedProblems() async {
        let png = Self.makeImageBytes(.png)

        // 1) .unreadable items still set tookItem=true so raw garbage is not pasted into the text field.
        let mixed = await CompanionPastedImages.attachments(
            from: [.unreadable, .notImage, .image(png)],
            limits: Self.pasteLimits,
            remaining: 3
        )
        #expect(mixed.tookItem == [true, false, true])
        #expect(mixed.images.count == 1)

        // 2) Only non-image items with limits == nil must return cleanly with nil problem.
        let onlyNonImages = await CompanionPastedImages.attachments(
            from: [.notImage, .notImage],
            limits: nil,
            remaining: 0
        )
        #expect(onlyNonImages == .init(images: [], tookItem: [false, false], problem: nil))

        // 3) Negative remaining room clamps to 0 without crashing and reports the max-count limit.
        let negativeRoom = await CompanionPastedImages.attachments(
            from: [.image(png)],
            limits: Self.pasteLimits,
            remaining: -2
        )
        #expect(negativeRoom.images.isEmpty)
        #expect(negativeRoom.tookItem == [true])
        #expect(negativeRoom.problem == "You can attach up to 3 images.")

        // 4) Exact remaining room produces no overflow problem.
        let exactRoom = await CompanionPastedImages.attachments(
            from: [.image(png), .image(png)],
            limits: Self.pasteLimits,
            remaining: 2
        )
        #expect(exactRoom.images.count == 2)
        #expect(exactRoom.problem == nil)

        // 5) Processing failure AND excess images beyond room must preserve BOTH messages.
        let combined = await CompanionPastedImages.attachments(
            from: [.unreadable, .image(png)],
            limits: Self.pasteLimits,
            remaining: 1
        )
        #expect(combined.images.isEmpty)
        #expect(combined.tookItem == [true, true])
        #expect(combined.problem == "That image couldn't be read. You can attach up to 3 images.")
    }
    #endif
}

// MARK: - M3: CompanionHTMLTemporaryCopy (Serialized With CompanionHTMLPreviewPolicyTests)

#if canImport(Darwin) && canImport(CryptoKit)
extension CompanionHTMLPreviewPolicyTests {
    /// Nested under `CompanionHTMLPreviewPolicyTests` so Swift Testing strictly serializes all
    /// tests touching the shared `clubhouse-html-full-view` temporary root.
    @Suite(.serialized) struct CompanionFileSecurityMutationEfficacyHTMLTemporaryCopyTests {
        private static func lstatFile(_ url: URL) throws -> stat {
            var info = stat()
            let rc = lstat(url.path, &info)
            try #require(rc == 0)
            return info
        }

        private static func setMtime(_ url: URL, seconds: Int, nanos: Int) throws {
            let ts = timespec(tv_sec: seconds, tv_nsec: nanos)
            let times = [ts, ts]
            let rc = utimensat(AT_FDCWD, url.path, times, AT_SYMLINK_NOFOLLOW)
            try #require(rc == 0)
        }

        private static func sha256Hex(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }

        private static func makeOwnerJSON(data: Data, info: stat, expiresAt: Date) throws -> Data {
            let payload: [String: Any] = [
                "hash": sha256Hex(data),
                "expiresAt": expiresAt.timeIntervalSinceReferenceDate,
                "stamp": [
                    "device": UInt64(info.st_dev),
                    "inode": UInt64(info.st_ino),
                    "size": Int64(info.st_size),
                    "modifiedSeconds": Int64(info.st_mtimespec.tv_sec),
                    "modifiedNanos": Int64(info.st_mtimespec.tv_nsec)
                ]
            ]
            return try JSONSerialization.data(withJSONObject: payload)
        }

        @Test func htmlCopyDetectsMtimeSecondNanosecondInodeAndInPlaceHashTampering() throws {
            // 1) mtime seconds change only (same inode, size, nanos, bytes) -> preserved.
            let secCopy = try CompanionHTMLTemporaryCopy.create("<h1>MtimeSec</h1>")
            defer {
                try? FileManager.default.removeItem(at: secCopy.url)
                try? FileManager.default.removeItem(at: secCopy.url.appendingPathExtension("owner"))
            }
            let secStat = try Self.lstatFile(secCopy.url)
            try Self.setMtime(secCopy.url, seconds: secStat.st_mtimespec.tv_sec + 2, nanos: secStat.st_mtimespec.tv_nsec)
            #expect(!secCopy.removeIfUnchanged())
            #expect(FileManager.default.fileExists(atPath: secCopy.url.path))

            // 2) mtime nanoseconds change only (same inode, size, seconds, bytes) -> preserved.
            let nsecCopy = try CompanionHTMLTemporaryCopy.create("<h1>MtimeNsec</h1>")
            defer {
                try? FileManager.default.removeItem(at: nsecCopy.url)
                try? FileManager.default.removeItem(at: nsecCopy.url.appendingPathExtension("owner"))
            }
            let nsecStat = try Self.lstatFile(nsecCopy.url)
            let bumpedNsec = (nsecStat.st_mtimespec.tv_nsec + 123_456) % 999_000_000
            try #require(bumpedNsec != nsecStat.st_mtimespec.tv_nsec)
            try Self.setMtime(nsecCopy.url, seconds: nsecStat.st_mtimespec.tv_sec, nanos: bumpedNsec)
            #expect(!nsecCopy.removeIfUnchanged())
            #expect(FileManager.default.fileExists(atPath: nsecCopy.url.path))

            // 3) Inode change only (identical bytes, size, device, exact tv_sec and tv_nsec) -> preserved.
            let inodeCopy = try CompanionHTMLTemporaryCopy.create("<h1>InodeOnly</h1>")
            let keptOriginal = inodeCopy.url.appendingPathExtension("keep")
            defer {
                for url in [inodeCopy.url, keptOriginal, inodeCopy.url.appendingPathExtension("owner")] {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            let origStat = try Self.lstatFile(inodeCopy.url)
            let origBytes = try Data(contentsOf: inodeCopy.url)
            try FileManager.default.moveItem(at: inodeCopy.url, to: keptOriginal)
            try origBytes.write(to: inodeCopy.url)
            try Self.setMtime(inodeCopy.url, seconds: origStat.st_mtimespec.tv_sec, nanos: origStat.st_mtimespec.tv_nsec)
            let replacedStat = try Self.lstatFile(inodeCopy.url)
            #expect(replacedStat.st_ino != origStat.st_ino)
            #expect(replacedStat.st_mtimespec.tv_sec == origStat.st_mtimespec.tv_sec)
            #expect(replacedStat.st_mtimespec.tv_nsec == origStat.st_mtimespec.tv_nsec)
            #expect(!inodeCopy.removeIfUnchanged())
            #expect(FileManager.default.fileExists(atPath: inodeCopy.url.path))

            // 4) In-place byte tamper with restored identical mtime/inode/size -> SHA-256 hash rejects deletion.
            let hashCopy = try CompanionHTMLTemporaryCopy.create("<h1>OriginalHTML</h1>")
            defer {
                try? FileManager.default.removeItem(at: hashCopy.url)
                try? FileManager.default.removeItem(at: hashCopy.url.appendingPathExtension("owner"))
            }
            let hashStat = try Self.lstatFile(hashCopy.url)
            let tampered = Data("<h1>TamperedHTML</h1>".utf8)
            #expect(tampered.count == Int(hashStat.st_size))
            let fd = open(hashCopy.url.path, O_WRONLY | O_NOFOLLOW)
            try #require(fd >= 0)
            let written = tampered.withUnsafeBytes { raw in
                pwrite(fd, raw.baseAddress, tampered.count, 0)
            }
            close(fd)
            #expect(written == tampered.count)
            try Self.setMtime(hashCopy.url, seconds: hashStat.st_mtimespec.tv_sec, nanos: hashStat.st_mtimespec.tv_nsec)
            let afterTamper = try Self.lstatFile(hashCopy.url)
            #expect(afterTamper.st_ino == hashStat.st_ino)
            #expect(afterTamper.st_size == hashStat.st_size)
            #expect(afterTamper.st_mtimespec.tv_sec == hashStat.st_mtimespec.tv_sec)
            #expect(afterTamper.st_mtimespec.tv_nsec == hashStat.st_mtimespec.tv_nsec)
            #expect(!hashCopy.removeIfUnchanged())
            #expect(try Data(contentsOf: hashCopy.url) == tampered)
        }

        @Test func htmlCopyCleanupRemovesMatchingManifestAndPreservesMismatchedManifests() throws {
            // Normal cleanup deletes both .html and .owner.
            let cleanCopy = try CompanionHTMLTemporaryCopy.create("<h1>Clean</h1>")
            let cleanOwner = cleanCopy.url.appendingPathExtension("owner")
            defer {
                try? FileManager.default.removeItem(at: cleanCopy.url)
                try? FileManager.default.removeItem(at: cleanOwner)
            }
            #expect(FileManager.default.fileExists(atPath: cleanOwner.path))
            #expect(cleanCopy.removeIfUnchanged())
            #expect(!FileManager.default.fileExists(atPath: cleanCopy.url.path))
            #expect(!FileManager.default.fileExists(atPath: cleanOwner.path))

            // Manifest with mismatched hash must be preserved even after .html is removed.
            let hashMismatchCopy = try CompanionHTMLTemporaryCopy.create("<h1>HashMismatch</h1>")
            let hashMismatchOwner = hashMismatchCopy.url.appendingPathExtension("owner")
            defer {
                try? FileManager.default.removeItem(at: hashMismatchCopy.url)
                try? FileManager.default.removeItem(at: hashMismatchOwner)
            }
            var hashJSON = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: hashMismatchOwner)) as? [String: Any])
            hashJSON["hash"] = String(repeating: "0", count: 64)
            try JSONSerialization.data(withJSONObject: hashJSON).write(to: hashMismatchOwner)
            #expect(hashMismatchCopy.removeIfUnchanged())
            #expect(!FileManager.default.fileExists(atPath: hashMismatchCopy.url.path))
            #expect(FileManager.default.fileExists(atPath: hashMismatchOwner.path))

            // Manifest with mismatched stamp must be preserved even after .html is removed.
            let stampMismatchCopy = try CompanionHTMLTemporaryCopy.create("<h1>StampMismatch</h1>")
            let stampMismatchOwner = stampMismatchCopy.url.appendingPathExtension("owner")
            defer {
                try? FileManager.default.removeItem(at: stampMismatchCopy.url)
                try? FileManager.default.removeItem(at: stampMismatchOwner)
            }
            var stampJSON = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: stampMismatchOwner)) as? [String: Any])
            var stampObj = try #require(stampJSON["stamp"] as? [String: Any])
            let inode = try #require((stampObj["inode"] as? NSNumber)?.uint64Value)
            stampObj["inode"] = inode &+ 1
            stampJSON["stamp"] = stampObj
            try JSONSerialization.data(withJSONObject: stampJSON).write(to: stampMismatchOwner)
            #expect(stampMismatchCopy.removeIfUnchanged())
            #expect(!FileManager.default.fileExists(atPath: stampMismatchCopy.url.path))
            #expect(FileManager.default.fileExists(atPath: stampMismatchOwner.path))
        }

        @Test func htmlCopyExpirySweepEnforcesTTLBoundaryManifestCapExtensionAndPathGuards() throws {
            // 1) TTL is 600s; verify persisted expiresAt window and deterministic before/at/after sweep boundaries
            // using a controlled past timestamp so no unrelated snapshot in the shared root is touched.
            let beforeCreate = Date()
            let ttlCopy = try CompanionHTMLTemporaryCopy.create("<h1>TTLCheck</h1>")
            let afterCreate = Date()
            let ttlOwner = ttlCopy.url.appendingPathExtension("owner")
            defer {
                try? FileManager.default.removeItem(at: ttlCopy.url)
                try? FileManager.default.removeItem(at: ttlOwner)
            }
            var ownerObj = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: ttlOwner)) as? [String: Any])
            let expiresInterval = try #require((ownerObj["expiresAt"] as? NSNumber)?.doubleValue)
            let createdExpiry = Date(timeIntervalSinceReferenceDate: expiresInterval)
            #expect(createdExpiry >= beforeCreate.addingTimeInterval(590))
            #expect(createdExpiry <= afterCreate.addingTimeInterval(610))

            let controlledExpiry = Date(timeIntervalSinceReferenceDate: 1_000_000)
            ownerObj["expiresAt"] = controlledExpiry.timeIntervalSinceReferenceDate
            try JSONSerialization.data(withJSONObject: ownerObj).write(to: ttlOwner)

            CompanionHTMLTemporaryCopy.sweepExpired(now: controlledExpiry.addingTimeInterval(-1))
            #expect(FileManager.default.fileExists(atPath: ttlCopy.url.path))

            CompanionHTMLTemporaryCopy.sweepExpired(now: controlledExpiry)
            #expect(FileManager.default.fileExists(atPath: ttlCopy.url.path))

            CompanionHTMLTemporaryCopy.sweepExpired(now: controlledExpiry.addingTimeInterval(0.001))
            #expect(!FileManager.default.fileExists(atPath: ttlCopy.url.path))
            #expect(!FileManager.default.fileExists(atPath: ttlOwner.path))

            // 2) create() triggers sweepExpired() automatically.
            let expiredBeforeCreate = try CompanionHTMLTemporaryCopy.create("<h1>ExpiredForCreate</h1>")
            let expiredOwner = expiredBeforeCreate.url.appendingPathExtension("owner")
            defer {
                try? FileManager.default.removeItem(at: expiredBeforeCreate.url)
                try? FileManager.default.removeItem(at: expiredOwner)
            }
            var expObj = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: expiredOwner)) as? [String: Any])
            expObj["expiresAt"] = Date.distantPast.timeIntervalSinceReferenceDate
            try JSONSerialization.data(withJSONObject: expObj).write(to: expiredOwner)

            let trigger = try CompanionHTMLTemporaryCopy.create("<h1>TriggerSweep</h1>")
            let triggerOwner = trigger.url.appendingPathExtension("owner")
            defer {
                try? FileManager.default.removeItem(at: trigger.url)
                try? FileManager.default.removeItem(at: triggerOwner)
            }
            #expect(!FileManager.default.fileExists(atPath: expiredBeforeCreate.url.path))

            // 3) Forged expired manifest for non-.html file (<UUID>.txt) or non-UUID file (notes-<id>.html) must not unlink.
            let nonHTMLURL = CompanionHTMLTemporaryCopy.root.appendingPathComponent(UUID().uuidString).appendingPathExtension("txt")
            let nonHTMLOwner = nonHTMLURL.appendingPathExtension("owner")
            let nonUUIDURL = CompanionHTMLTemporaryCopy.root.appendingPathComponent("not-a-uuid-\(UUID().uuidString.prefix(8))").appendingPathExtension("html")
            let nonUUIDOwner = nonUUIDURL.appendingPathExtension("owner")
            defer {
                for url in [nonHTMLURL, nonHTMLOwner, nonUUIDURL, nonUUIDOwner] {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            let payload = Data("<h1>KeepMe</h1>".utf8)
            try payload.write(to: nonHTMLURL)
            try Self.makeOwnerJSON(data: payload, info: try Self.lstatFile(nonHTMLURL), expiresAt: .distantPast).write(to: nonHTMLOwner)
            try payload.write(to: nonUUIDURL)
            try Self.makeOwnerJSON(data: payload, info: try Self.lstatFile(nonUUIDURL), expiresAt: .distantPast).write(to: nonUUIDOwner)

            CompanionHTMLTemporaryCopy.sweepExpired()
            #expect(FileManager.default.fileExists(atPath: nonHTMLURL.path))
            #expect(FileManager.default.fileExists(atPath: nonUUIDURL.path))

            // 4) Non-.owner sibling manifest (.alt) containing valid expired JSON must be ignored by sweepExpired.
            let altCopy = try CompanionHTMLTemporaryCopy.create("<h1>IgnoreAlt</h1>")
            let altOwner = altCopy.url.appendingPathExtension("owner")
            let altManifest = altCopy.url.appendingPathExtension("alt")
            defer {
                try? FileManager.default.removeItem(at: altCopy.url)
                try? FileManager.default.removeItem(at: altOwner)
                try? FileManager.default.removeItem(at: altManifest)
            }
            let altStat = try Self.lstatFile(altCopy.url)
            let altData = try Data(contentsOf: altCopy.url)
            try Self.makeOwnerJSON(data: altData, info: altStat, expiresAt: .distantPast).write(to: altManifest)
            CompanionHTMLTemporaryCopy.sweepExpired()
            #expect(FileManager.default.fileExists(atPath: altCopy.url.path))

            // 5) Manifest > 2048 bytes is refused by sweepExpired; exact 2048-byte manifest is accepted.
            let capCopy = try CompanionHTMLTemporaryCopy.create("<h1>ManifestCap</h1>")
            let capOwner = capCopy.url.appendingPathExtension("owner")
            defer {
                try? FileManager.default.removeItem(at: capCopy.url)
                try? FileManager.default.removeItem(at: capOwner)
            }
            let capStat = try Self.lstatFile(capCopy.url)
            let capData = try Data(contentsOf: capCopy.url)
            let compactOwner = try Self.makeOwnerJSON(data: capData, info: capStat, expiresAt: .distantPast)
            try #require(compactOwner.count < 2048)

            let overCapOwner = compactOwner + Data(repeating: 0x20, count: 2049 - compactOwner.count)
            try overCapOwner.write(to: capOwner)
            CompanionHTMLTemporaryCopy.sweepExpired()
            #expect(FileManager.default.fileExists(atPath: capCopy.url.path))

            let exactCapOwner = compactOwner + Data(repeating: 0x20, count: 2048 - compactOwner.count)
            try exactCapOwner.write(to: capOwner)
            CompanionHTMLTemporaryCopy.sweepExpired()
            #expect(!FileManager.default.fileExists(atPath: capCopy.url.path))
            #expect(!FileManager.default.fileExists(atPath: capOwner.path))
        }
    }
}
#endif
