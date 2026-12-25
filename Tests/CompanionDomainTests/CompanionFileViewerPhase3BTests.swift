import Foundation
import Testing
import UniformTypeIdentifiers
@testable import CompanionDomain

@Suite struct CompanionFileViewerPhase3BTests {
    @Test func pageNumbersClampAndZoomStartsAtFit() {
        var model = CompanionPDFViewerModel()
        #expect(model.pageIndicatorLabel.isEmpty)
        model.setPage(2, of: 14)
        #expect(model.pageIndicatorLabel == "Page 2 of 14")
        model.setPage(-1, of: 14)
        #expect(model.currentPage == 1)
        model.setPage(10, of: 3)
        #expect(model.pageIndicatorLabel == "Page 3 of 3")
        model.setPage(0, of: -1)
        #expect(model.pageCount == 0)
        #expect(CompanionPDFViewerModel.minimumZoomFactor == 1.0)
        #expect(CompanionPDFViewerModel.maximumZoomFactor == 8.0)
    }

    @Test func findWrapsAndChangingQueryDropsOldResults() {
        var model = CompanionPDFViewerModel(pageCount: 14)
        model.query = "first"
        #expect(model.matchSummaryLabel == "No matches")
        #expect(model.nextIndex() == nil)
        #expect(model.previousIndex() == nil)
        model.setMatches(count: 7)
        #expect(model.currentMatchIndex == 0)
        #expect(model.previousIndex() == 6)
        #expect(model.matchSummaryLabel == "7 of 7")
        #expect(model.nextIndex() == 0)
        #expect(model.nextIndex() == 1)
        #expect(model.matchSummaryLabel == "2 of 7")
        model.setPage(9, of: 14)
        #expect(model.currentMatchIndex == 1)
        model.query = "second"
        #expect(model.matchCount == 0)
        #expect(model.currentMatchIndex == nil)
        #expect(model.currentPage == 9)
        model.setMatches(count: 1)
        #expect(model.previousIndex() == 0)
        #expect(model.nextIndex() == 0)
        model.setMatches(count: .max)
        #expect(model.matchSummaryLabel == "1 of \(CompanionPDFViewerModel.matchLimit)+")
        #expect(model.previousIndex() == CompanionPDFViewerModel.matchLimit - 1)
        model.query = ""
        #expect(!model.hasMoreMatches)
        #expect(model.matchSummaryLabel == "No matches")
    }

    @Test func textExportsExactUTF8IncludingWhitespaceAndDecomposedScalars() throws {
        let text = "\u{FEFF}e\u{301}\t🥑\r\n\0  "
        let formats: [(String, UTType)] = [
            ("notes.txt", .plainText), ("Main.swift", .swiftSource), ("data.JSON", .json),
            ("sheet.csv", .commaSeparatedText), ("sheet.tsv", .tabSeparatedText),
            ("page.htm", .html), ("page.html", .html), ("README", .plainText),
            ("source.unknownphase3b", .plainText)
        ]
        for (name, type) in formats {
            let file = try CompanionFileExport(content: .init(kind: "text", name: name, text: text))
            #expect(file.bytes == Data(text.utf8))
            #expect(file.filename == name)
            #expect(file.contentType == type)
        }
        let markdown = try CompanionFileExport(content: .init(kind: "markdown", name: "readme.md", text: text))
        #expect(markdown.contentType.conforms(to: .text))
        #expect(markdown.filename == "readme.md")
        let json = try CompanionFileExport(content: .init(kind: "text", name: "data", mimeType: "application/json", text: "{}"))
        #expect(json.contentType == .json)
    }

    @Test func artifactsUseDetectedFormatsAndRejectSpoofedBytes() throws {
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Wl6hx8AAAAASUVORK5CYII="))
        let fixtures: [(String, String, Data, UTType, String)] = [
            ("image", "image/jpeg", png, .png, "report.png"),
            ("image", "image/svg+xml", Data("<svg/>".utf8), .svg, "report.svg"),
            ("pdf", "application/pdf", Data("%PDF-1.7\n".utf8), .pdf, "report.pdf")
        ]
        for (kind, mime, data, type, name) in fixtures {
            let content = CompanionContent(kind: kind, name: "../report.jpg", mimeType: mime, bytes: data)
            let file = try CompanionFileExport(content: content)
            #expect(file.contentType == type)
            #expect(file.filename == name)
            #expect(file.bytes == data)
        }
        for kind in ["pdf", "image"] {
            expectUnavailable(.init(kind: kind, name: "spoof", bytes: Data("fake".utf8), text: "fallback"))
        }
    }

    @Test func mediaUsesValidatedMIMEAndSize() throws {
        let bytes = Data([0, 1, 2])
        for (kind, mime, ext, base) in [("audio", "audio/mpeg", "mp3", UTType.audio), ("video", "video/mp4", "mp4", .movie)] {
            var content = CompanionContent(kind: kind, name: "C:\\temp\\clip.zip", mimeType: mime, size: bytes.count, bytes: bytes)
            let file = try CompanionFileExport(content: content)
            #expect(file.filename == "clip." + ext)
            #expect(file.bytes == bytes)
            #expect(file.contentType.conforms(to: base))
            content.size = 4
            expectUnavailable(content)
            content.size = nil
            content.mimeType = "application/octet-stream"
            expectUnavailable(content)
        }
    }

    @Test func binaryAndArchivesPreserveLoadedBytesOnly() throws {
        let data = Data([0, 255, 10])
        for (name, type) in [("backup.zip", UTType.zip), ("binary.unknownphase3b", .data), ("blob", .data)] {
            let file = try CompanionFileExport(content: .init(kind: "unsupported", name: name, bytes: data))
            #expect(file.contentType == type)
            #expect(file.filename == name)
            #expect(file.bytes == data)
        }
        expectUnavailable(.init(kind: "zip", name: "metadata.zip", size: 500))
        let types: [UTType] = [.data, .plainText, .pdf, .svg, .image, .audio, .movie, .archive, .json, .commaSeparatedText, .tabSeparatedText, .html]
        #expect(Set(types).isSubset(of: Set(CompanionFileExport.supportedContentTypes)))
    }

    @Test func namesRemainSingleBoundedComponents() throws {
        let names = ["../../evil..name.txt", "C:\\private\\a:\0\rb\n.txt", "\u{202E}..\u{7F}.txt",
                     "/\u{301}../\\..", "⌘...\0:..txt", "", ".", "..", ".../", "abc." + String(repeating: "a", count: 500),
                     String(repeating: "📄", count: 200) + ".csv", String(repeating: "a", count: 179) + "...evil.txt"]
        for name in names {
            let file = try CompanionFileExport(content: .init(kind: "text", name: name, text: "abc"))
            let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))
            #expect(!file.filename.isEmpty)
            #expect(!file.filename.contains(".."))
            #expect(file.filename.rangeOfCharacter(from: forbidden) == nil)
            #expect((file.filename as NSString).deletingPathExtension.utf8.count <= 180)
            #expect(file.filename.utf8.count <= 255)
            #expect(URL(filePath: "/tmp", directoryHint: .isDirectory).appending(component: file.filename).lastPathComponent == file.filename)
            if name.hasSuffix(".csv") { #expect(file.filename == String(repeating: "📄", count: 45) + ".csv") }
        }
    }

    @Test func refusesUnavailableAndOversizedPayloads() throws {
        let limit = CompanionContent.maximumPreviewBytes
        let folder = CompanionFolderListing(path: "/", name: "root", entries: [], truncated: false)
        for content in [
            CompanionContent(kind: "text", name: "empty", text: ""),
            .init(kind: "binary", name: "empty", bytes: Data()),
            .init(kind: "text", name: "partial", text: "prefix", truncated: true),
            .init(kind: "binary", name: "partial", bytes: Data([1]), truncated: true),
            .init(kind: "text", name: "large", text: "abc", tooLarge: true),
            .init(kind: "binary", name: "large", bytes: Data([1]), tooLarge: true),
            .init(kind: "text", name: "dir", text: "abc", folder: folder),
            .init(kind: "folder", name: "dir", bytes: Data([1])),
            .init(kind: "binary", name: "large", bytes: Data(count: limit + 1)),
            .init(kind: "text", name: "large", text: String(repeating: "é", count: limit / 2 + 1)),
            .init(kind: "binary", name: "large", size: limit + 1, bytes: Data([1]))
        ] { expectUnavailable(content) }
        let full = try CompanionFileExport(content: .init(kind: "binary", name: "full", bytes: Data(count: limit)))
        #expect(full.bytes.count == limit)
    }

    private func expectUnavailable(_ content: CompanionContent) {
        do {
            _ = try CompanionFileExport(content: content)
            Issue.record("Unexpected export of \(content.name)")
        } catch CompanionContentError.unavailable(let message) {
            #expect(!message.isEmpty)
        } catch {
            Issue.record("Unexpected error \(error)")
        }
    }
}
