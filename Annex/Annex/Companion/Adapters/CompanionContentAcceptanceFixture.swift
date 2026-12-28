#if DEBUG && canImport(UIKit)
import UIKit
import AVFoundation
import ClubhouseTransport
import CryptoKit
import UniformTypeIdentifiers

/// Opt-in synthetic service data only. No desktop filesystem, transport or URL is accessed.
@MainActor enum CompanionContentAcceptanceFixture {
    static var enabled: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.contains("--companion-preview") && arguments.contains("--companion-preview-content-acceptance")
    }
    static let barePath = "/Volumes/Sample/Workspace/.clubhouse/agents/Sample-Helper/sample-page.txt"
    static var statReleased = false
    static let homeText = "~/.clubhouse/scratch/home.txt"
    static let temporaryText = "/tmp/clubhouse-preview/scratch.txt"
    static let homePDF = "~/.clubhouse/scratch/acceptance.pdf"
    static let exportImage = "~/.clubhouse/scratch/original.png"
    static let exportImageBytes: Data = {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 3000, height: 2400), format: format).pngData { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 3000, height: 2400))
            ("Synthetic original image" as NSString).draw(at: CGPoint(x: 40, y: 40),
                withAttributes: [.font: UIFont.systemFont(ofSize: 64), .foregroundColor: UIColor.white])
        }
    }()
    static let linkHref = "Some%20Folder/notes.md#intro"
    static let folderHref = "Some%20Folder/"
    static let truncatedHref = "Big%20Folder/"
    static let missingLink = "missing.md"
    static let notAllowedLink = "/Users/river/private/keys.md"
    static let folderPath = "/Users/river/clubhouse/Some Folder"
    static let linkFile = folderPath + "/notes.md"
    static let codeSpanFile = "Some Folder/notes.md"
    static let codeSpanFolder = "Some Folder/"
    static let markdownText = "# Phone notes\r\n\r\n**Keep** trailing spaces  \r\nCaf\u{00e9} \u{1f680}\r\n\r\n- [x] Native preview\r\n\r\n![Blocked local image](./private.png)\r\n"
    static let markdownPath = "phone-notes.md"
    static let structuredSources = [
        "sample.swift": "// Sample only\r\nlet greeting = \"Café 🚀\"\r\n",
        "sample.json": "{\"name\":\"Café\",\"items\":[1,true,null,{\"nested\":\"value\"}]}",
        "sample.csv": "name,note\r\nCafé,\"hello, world\"\r\n",
        "partial.json": "{\"prefix\":true}",
        "budget.swift": String(String(repeating: "/* ", count: (512 * 1024) / 3 + 1).prefix(512 * 1024))
    ]
    static let audioSample: Data = {
        var data = Data()
        func string(_ value: String) { data.append(contentsOf: value.utf8) }
        func u16(_ value: UInt16) { data.append(UInt8(value & 255)); data.append(UInt8(value >> 8)) }
        func u32(_ value: UInt32) { u16(UInt16(value & 65535)); u16(UInt16(value >> 16)) }
        string("RIFF"); u32(8036); string("WAVEfmt "); u32(16); u16(1); u16(1)
        u32(8000); u32(8000); u16(1); u16(8); string("data"); u32(8000)
        data.append(Data(repeating: 128, count: 8000))
        return data
    }()
    /// A saved page and the files beside it (`--companion-preview-html-siblings`).
    static let siblingFolder = "/Users/river/clubhouse/report"
    static let siblingPages = [
        "report.html": """
        <h1>Report</h1><p id="picture">Picture waiting</p><img src="shots/open.png" width="160" alt="" onload="document.getElementById('picture').textContent='Picture loaded'">
        <p><a href="verification.txt">Read verification</a></p><p><a href="positions.json" download>Download positions</a></p>
        <p><a target="_blank" href="shots/open.png">Original picture</a></p><p><a href="appendix.html">Appendix</a></p><p><a href="outside.txt">Outside</a></p>
        """,
        "appendix.html": "<h1>Appendix page</h1>"
    ]
    static let siblingTexts = ["verification.txt": "Synthetic verification", "positions.json": "{\"positions\":[1,2]}"]
    static var history: CompanionHistory {
        if ProcessInfo.processInfo.arguments.contains("--companion-preview-html-siblings") {
            return .init(items: [.message(.init(id: "html-siblings-acceptance", role: .assistant,
                text: "Synthetic saved page: `\(siblingFolder)/report.html`."))], fileLinkRules: .init(anyPath: true))
        }
        if ProcessInfo.processInfo.arguments.contains("--companion-preview-gallery-attachments") {
            let images = (1...4).map { index in
                CompanionMessageImage(id: "tile-\(index)", mimeType: "image/png", name: "Tile \(index).png",
                                      local: CompanionImageBytes(CompanionSampleImage.png(index: index)))
            }
            return .init(items: [.message(.init(id: "gallery-tiles", role: .user, text: "", images: images))])
        }
        if ProcessInfo.processInfo.arguments.contains("--companion-preview-gallery-links") {
            return .init(items: [.message(.init(id: "gallery-links", role: .assistant,
                text: "[First](zen.png) [Second](blue.png) `arch.svg` `delta.png` `sample.md` `absent.png`"))])
        }
        if ProcessInfo.processInfo.arguments.contains("--companion-preview-gallery-errors") {
            return .init(items: [.message(.init(id: "gallery-errors", role: .assistant,
                text: "`zen.png` `large.png` `broken.png` `gone.png` `delta.png`"))])
        }
        if ProcessInfo.processInfo.arguments.contains("--companion-preview-html-chat") {
            return .init(items: [.message(.init(id: "html-chat-acceptance", role: .assistant,
                text: "Synthetic HTML files: `a-cdn-chart.html`, `b-web-font-image.html`, `c-inline-report.html`, `d-agent-dashboard.html`."))], fileLinkRules: .init(anyPath: true))
        }
        if ProcessInfo.processInfo.arguments.contains("--companion-preview-archive-media") {
            return .init(items: [.message(.init(id: "archive-media-acceptance", role: .assistant,
                text: "Synthetic files: `sample.zip`, `paths.zip`, `limited.zip`, `sample.wav`, `sample.mp4`, `partial.wav`, `invalid.wav`."))], fileLinkRules: .init(anyPath: true))
        }
        if ProcessInfo.processInfo.arguments.contains("--companion-preview-bare-file-stat") {
            return .init(items: [.message(.init(id: "sample-bare-file-stat", role: .assistant,
                text: "Sample bare file:\n\n\(barePath)"))], fileLinkRules: .init(anyPath: true))
        }
        if ProcessInfo.processInfo.arguments.contains("--companion-preview-file-stat") {
            return .init(items: [.message(.init(id: "sample-file-stat", role: .assistant,
                text: "Sample files: sample.md and missing.md. Version v0.43.0-beta.10."))], fileLinkRules: .init(anyPath: true))
        }
        if ProcessInfo.processInfo.arguments.contains("--companion-preview-structured-files") {
            return .init(items: [.message(.init(id: "structured-file-acceptance", role: .assistant,
                text: "Sample files: `sample.swift`, `sample.json`, `sample.csv`, `partial.json`, `budget.swift`."))], fileLinkRules: .init(anyPath: true))
        }
        if ProcessInfo.processInfo.arguments.contains("--companion-preview-artifact-export") {
            return .init(items: [
                .message(.init(id: "artifact-export-acceptance", role: .assistant,
                              text: "Synthetic original files: `\(homePDF)` and `\(exportImage)`."))
            ], fileLinkRules: .init(anyPath: true))
        }
        if ProcessInfo.processInfo.arguments.contains("--companion-preview-markdown-files") {
            return .init(items: [
                .message(.init(id: "markdown-file-acceptance", role: .assistant,
                              text: "Markdown: `\(markdownPath)` and `phone-notes.markdown` and `phone-notes.mdx`. [Line](\(markdownPath):4)."))
            ], fileLinkRules: .init(anyPath: true))
        }
        if ProcessInfo.processInfo.arguments.contains("--companion-preview-local-links") {
            return .init(items: [
                .message(.init(id: "local-links-acceptance", role: .assistant,
                              text: "Local links: [file](\(linkHref)), [missing](\(missingLink)), [folder](\(folderHref)), [big folder](\(truncatedHref)), [private](\(notAllowedLink)). Paths: `\(codeSpanFile)`, `\(codeSpanFolder)`."))
            ], fileLinkRules: .init(anyPath: true))
        }
        return .init(items: [
            .message(.init(id: "content-acceptance", role: .assistant,
                          text: "Synthetic scratch files: `\(homeText)`, `\(temporaryText)`, `\(homePDF)`."))
        ], fileLinkRules: .init(anyPath: true))
    }
    /// The desktop's chat-link answers for the links above and the entries of the folders it lists.
    static func resolve(_ href: String) -> CompanionLinkTarget {
        if href.hasPrefix(siblingFolder + "/") {
            let name = String(href.dropFirst(siblingFolder.count + 1))
            if name == "outside.txt" { return .file(path: homeText, name: "home.txt", kind: "text", size: nil) }
            let kind = name == "shots/open.png" ? "image" : siblingPages[name] != nil || siblingTexts[name] != nil ? "text" : nil
            return kind.map { .file(path: href, name: (name as NSString).lastPathComponent, kind: $0, size: nil) } ?? .missing
        }
        switch href {
        case "zen.png", "blue.png", "arch.svg", "delta.png", "large.png", "broken.png", "gone.png":
            return .file(path: href, name: href, kind: "image", size: nil)
        case _ where CompanionHTMLFixtureSample.sources[href] != nil:
            return .file(path: href, name: href, kind: "text", size: CompanionHTMLFixtureSample.sources[href]!.utf8.count)
        case "sample.zip", "paths.zip", "limited.zip", "sample.wav", "sample.mp4", "partial.wav", "invalid.wav":
            return .file(path: href, name: href, kind: href.hasSuffix("zip") ? "zip" : href.hasSuffix("mp4") ? "video" : "audio", size: nil)
        case "sample.md": return .file(path: href, name: href, kind: "text", size: 16)
        case _ where structuredSources[href] != nil:
            return .file(path: href, name: href, kind: "text", size: structuredSources[href]!.utf8.count)
        case markdownPath, "phone-notes.markdown", "phone-notes.mdx":
            return .file(path: href, name: href, kind: "text", size: markdownText.utf8.count)
        case linkHref, linkFile, folderPath + "/latest.md":
            return .file(path: linkFile, name: "notes.md", kind: "text", size: 1234)
        case folderHref:
            return .directory(.init(path: folderPath, name: "Some Folder", entries: [
                .init(name: "images", kind: .directory), .init(name: "latest.md", kind: .symlink),
                .init(name: "notes.md", kind: .file, size: 1234), .init(name: "socket", kind: .other)
            ], truncated: false))
        case folderPath + "/images":
            return .directory(.init(path: folderPath + "/images", name: "images", entries: [], truncated: false))
        case truncatedHref:
            return .directory(.init(path: "/Users/river/clubhouse/Big Folder", name: "Big Folder",
                                    entries: (1...12).map { .init(name: String(format: "file-%03d.txt", $0), kind: .file, size: $0 * 10) },
                                    truncated: true))
        case homeText, temporaryText, barePath:
            return .file(path: href, name: (href as NSString).lastPathComponent, kind: "text", size: nil)
        case homePDF:
            return .file(path: href, name: (href as NSString).lastPathComponent, kind: "pdf", size: nil)
        case exportImage:
            return .file(path: href, name: "original.png", kind: "image", size: exportImageBytes.count)
        case codeSpanFile: return resolve(linkFile)
        case codeSpanFolder: return resolve(folderHref)
        case notAllowedLink: return .notAllowed
        default: return .missing
        }
    }
    static func content(path: String) throws -> CompanionContent {
        let name = (path as NSString).lastPathComponent
        if path.hasPrefix(siblingFolder + "/") {
            if name == "open.png" { return .init(kind: "image", name: name, mimeType: "image/png", bytes: CompanionSampleImage.png(index: 1)) }
            if let text = siblingPages[name] ?? siblingTexts[name] { return .init(kind: "text", name: name, size: text.utf8.count, text: text) }
        }
        switch path {
        case "zen.png", "blue.png", "delta.png":
            return .init(kind: "image", name: name, mimeType: "image/png",
                         bytes: CompanionSampleImage.png(index: path == "zen.png" ? 0 : path == "blue.png" ? 1 : 3))
        case "arch.svg":
            let vector = #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><circle cx="50" cy="50" r="48" fill="purple"/></svg>"#
            return .init(kind: "image", name: name, mimeType: "image/svg+xml", bytes: Data(vector.utf8))
        case "large.png": return .init(kind: "image", name: name, tooLarge: true)
        case "broken.png": return .init(kind: "image", name: name, mimeType: "image/png", bytes: Data([1]))
        case "gone.png": throw CompanionLinkError.missing(hostName: "Studio Mac")
        case _ where CompanionHTMLFixtureSample.sources[path] != nil:
            let text = CompanionHTMLFixtureSample.sources[path]!
            return .init(kind: "text", name: name, mimeType: "text/html", size: text.utf8.count, text: text)
        case "sample.zip", "paths.zip", "limited.zip":
            let sample = try CompanionZIPFixtureSample.value(path == "sample.zip" ? "regular" : path == "paths.zip" ? "traversal-names" : "oversized-listed-count")
            let listing = try CompanionZIPListing(json: sample, capabilityAvailable: true)
            return .init(kind: "zip", name: name, mimeType: "application/zip", size: sample["size"]?.integer.flatMap { Int(exactly: $0) }, truncated: listing.truncated, zipListing: listing)
        case "sample.wav", "partial.wav", "invalid.wav":
            let bytes = path == "invalid.wav" ? Data("not media".utf8) : audioSample
            return .init(kind: "audio", name: name, mimeType: "audio/wav", size: bytes.count, bytes: bytes, truncated: path == "partial.wav")
        case "sample.md": return .init(kind: "text", name: name, text: "Sample file text")
        case _ where structuredSources[path] != nil:
            return .init(kind: "text", name: name, size: structuredSources[path]!.utf8.count, text: structuredSources[path], truncated: path == "partial.json")
        case markdownPath, "phone-notes.markdown", "phone-notes.mdx":
            return .init(kind: "text", name: name, text: markdownText, truncated: true)
        case linkFile:
            return .init(kind: "text", name: name, text: "Synthetic local link preview")
        case homeText, temporaryText, barePath:
            return .init(kind: "text", name: name, mimeType: "text/plain",
                         text: "Synthetic scratch preview\nRaw path: \(path)")
        case exportImage:
            return .init(kind: "image", name: name, mimeType: "image/png", bytes: exportImageBytes)
        case homePDF:
            let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 300, height: 400))
            let bytes = renderer.pdfData { context in
                for page in 1...2 {
                    context.beginPage()
                    ("Synthetic PDF page \(page)" as NSString).draw(at: CGPoint(x: 24, y: 24),
                        withAttributes: [.font: UIFont.systemFont(ofSize: 18), .foregroundColor: UIColor.black])
                    if page == 1 {
                        let url = URL(string: "https://example.invalid/never-fetched")!
                        let rectangle = CGRect(x: 24, y: 70, width: 252, height: 44)
                        ("example.invalid/never-fetched" as NSString).draw(in: rectangle,
                            withAttributes: [.font: UIFont.systemFont(ofSize: 12), .foregroundColor: UIColor.blue])
                        // PDF link bounds use bottom-left PDF space; drawing uses top-left user space.
                        context.setURL(url, for: context.cgContext.convertToDeviceSpace(rectangle))
                    }

                }
            }
            return .init(kind: "pdf", name: name, mimeType: "application/pdf", bytes: bytes)
        default:
            throw CompanionContentError.unavailable(CompanionContentReference.unavailableLinkMessage(hostName: "Studio Mac"))
        }
    }

    /// Two generated frames only. No captured video, file picker, network or desktop content.
    static func videoContent() async throws -> CompanionContent {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        let writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB, kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64])
        writer.add(input)
        defer { if writer.status != .completed { writer.cancelWriting() } }
        guard writer.startWriting() else { throw CompanionContentError.unavailable("Synthetic video could not be generated.") }
        writer.startSession(atSourceTime: .zero)
        var pixel: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32ARGB, nil, &pixel) == kCVReturnSuccess, let pixel else {
            throw CompanionContentError.unavailable("Synthetic video buffer could not be generated.")
        }
        CVPixelBufferLockBaseAddress(pixel, [])
        if let address = CVPixelBufferGetBaseAddress(pixel) { memset(address, 128, CVPixelBufferGetDataSize(pixel)) }
        CVPixelBufferUnlockBaseAddress(pixel, [])
        for frame in 0..<2 {
            var waits = 0
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation(); waits += 1
                guard waits < 500, writer.status == .writing else { throw CompanionContentError.unavailable("Synthetic video encoder was unavailable.") }
                try await AnnexClock.live.sleep(.milliseconds(10))
            }
            guard adaptor.append(pixel, withPresentationTime: CMTime(value: Int64(frame), timescale: 2)) else {
                throw CompanionContentError.unavailable("Synthetic video frame could not be generated.")
            }
        }
        input.markAsFinished(); await writer.finishWriting()
        guard writer.status == .completed else { throw CompanionContentError.unavailable("Synthetic video could not finish.") }
        let bytes = try Data(contentsOf: file)
        return .init(kind: "video", name: "sample.mp4", mimeType: "video/mp4", size: bytes.count, bytes: bytes)
    }

    static func recordExportContent(_ content: CompanionContent, path: String) {
        guard ProcessInfo.processInfo.arguments.contains("--companion-preview-artifact-export") else { return }
        guard let bytes = content.bytes else { preconditionFailure("Synthetic artifact export must carry complete file bytes") }
        let hash = SHA256.hash(data: bytes).lowercaseHex
        print("ARTIFACT_EXPORT_FIXTURE_CONTENT path=\(path) bytes=\(bytes.count) sha256=\(hash)")
    }

    static func recordSavedExport(_ url: URL) throws {
        guard enabled, ProcessInfo.processInfo.arguments.contains("--companion-preview-artifact-export") else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let bytes = try Data(contentsOf: url)
        guard let type = try url.resourceValues(forKeys: [.contentTypeKey]).contentType else {
            throw CompanionContentError.unavailable("The saved synthetic file didn't report its content type.")
        }
        let hash = SHA256.hash(data: bytes).lowercaseHex
        print("ARTIFACT_EXPORT_SAVED name=\(url.lastPathComponent) type=\(type.identifier) bytes=\(bytes.count) sha256=\(hash)")
    }
}
#endif
