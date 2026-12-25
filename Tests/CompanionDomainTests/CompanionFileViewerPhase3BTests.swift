import Foundation
import Testing
import UniformTypeIdentifiers
@testable import CompanionDomain

@Suite struct CompanionFileViewerPhase3BTests {
    private func png() throws -> Data {
        try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Wl6hx8AAAAASUVORK5CYII="))
    }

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
        let fixtures: [(String, String, Data, UTType, String)] = [
            ("image", "image/jpeg", try png(), .png, "report.png"),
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

    @Test func saveTypesAreLiteralWritableMembersAndPreserveOriginalPayloads() throws {
        let bytes = Data([0, 1, 255])
        let fixtures: [(CompanionContent, UTType)] = [
            (.init(kind: "text", name: "main.swift", text: "let x = 1"), .plainText),
            (.init(kind: "text", name: "readme.md", text: "# Title"), .plainText),
            (.init(kind: "text", name: "tool.py", text: "pass"), .plainText),
            (.init(kind: "audio", name: "track.mp3", mimeType: "audio/mpeg", bytes: bytes), .data),
            (.init(kind: "video", name: "clip.mp4", mimeType: "video/mp4", bytes: bytes), .data),
            (.init(kind: "other", name: "files.zip", bytes: bytes), .data),
            (.init(kind: "text", name: "items.json", text: "{}"), .json),
            (.init(kind: "text", name: "items.csv", text: "a,b"), .commaSeparatedText),
            (.init(kind: "text", name: "items.tsv", text: "a\tb"), .tabSeparatedText),
            (.init(kind: "pdf", name: "book.pdf", bytes: Data("%PDF-1.7".utf8)), .pdf),
            (.init(kind: "image", name: "photo.png", bytes: try png()), .png),
            (.init(kind: "image", name: "art.svg", mimeType: "image/svg+xml", bytes: Data("<svg/>".utf8)), .svg),
            (.init(kind: "other", name: "blob.bin", bytes: bytes), .data)
        ]
        for (content, expected) in fixtures {
            let file = try CompanionFileExport(content: content)
            #expect(CompanionFileExport.supportedContentTypes.contains(file.saveContentType))
            #expect(file.saveContentType == expected)
            #expect(file.filename == content.name)
            #expect(file.bytes == (content.bytes ?? Data((content.text ?? "").utf8)))
        }
    }

    @Test func cancellationIsSilentButOtherExportErrorsAreReported() {
        #expect(CompanionFileExport.failureMessage(nil) == nil)
        let cancel = NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
        #expect(CompanionFileExport.failureMessage(cancel) == nil)
        for error in [NSError(domain: "Other", code: NSUserCancelledError), CocoaError(.fileWriteUnknown) as NSError] {
            #expect(CompanionFileExport.failureMessage(error) == error.localizedDescription)
        }
    }

    @Test func unverifiedExtensionsCannotChooseQuickLookArtifactFormats() throws {
        let bytes = Data("fake".utf8)
        for name in ["notes.pdf", "notes.PDF", "notes.png", "notes.jpg", "notes.svg"] {
            let file = try CompanionFileExport(content: .init(kind: "other", name: name, mimeType: "image/svg+xml", bytes: bytes))
            #expect(file.contentType == .data)
            #expect(file.filename == "notes.bin")
            #expect(file.bytes == bytes)
        }
        let text = try CompanionFileExport(content: .init(kind: "text", name: "notes.pdf", text: "fake"))
        #expect(text.filename == "notes.bin")
        let pdf = try CompanionFileExport(content: .init(kind: "other", name: "notes.pdf", bytes: Data("%PDF-1.7".utf8)))
        #expect(pdf.contentType == .pdf)
        #expect(pdf.filename == "notes.pdf")
        let image = try CompanionFileExport(content: .init(kind: "other", name: "notes.jpg", bytes: try png()))
        #expect(image.contentType == .png)
        #expect(image.filename == "notes.png")
    }

    @Test func mimeOnlySVGClaimsCannotPromoteUnverifiedText() throws {
        for kind in ["other", "text"] {
            for name in ["README", "test.bin", "test.zip"] {
                let content = CompanionContent(kind: kind, name: name, mimeType: "image/svg+xml", size: 4, text: "fake")
                let file = try CompanionFileExport(content: content)
                #expect(file.contentType == .data)
                #expect(file.saveContentType == .data)
                #expect(file.filename == (name == "README" ? "README.bin" : "test.bin"))
                #expect(file.bytes == Data("fake".utf8))
            }
        }
    }

    @Test func sizeChecksFollowTheSelectedUTF8Payload() throws {
        let bytes = Data(count: 4)
        expectUnavailable(.init(kind: "text", name: "a.txt", size: 4, bytes: bytes, text: "unrelated text"))
        let text = try CompanionFileExport(content: .init(kind: "text", name: "a.txt", size: 5, bytes: bytes, text: "exact"))
        #expect(text.bytes == Data("exact".utf8))
        expectUnavailable(.init(kind: "other", name: "backup.zip", size: 6000, text: "tiny"))
        expectUnavailable(.init(kind: "text", name: "a.txt", size: 1, text: "é"))
        let unicode = try CompanionFileExport(content: .init(kind: "text", name: "a.txt", size: 2, text: "é"))
        #expect(unicode.bytes == Data("é".utf8))
    }

    @Test func declaredSizeAndKindDetermineWhichPayloadCanBeExported() throws {
        let bytes = Data([0, 255, 2])
        for size in [0, 2, 4] {
            expectUnavailable(.init(kind: "other", name: "file.bin", size: size, bytes: bytes, text: "fallback"))
        }
        expectUnavailable(.init(kind: "pdf", name: "a.pdf", size: 42, bytes: Data("%PDF-1.7".utf8)))
        expectUnavailable(.init(kind: "image", name: "a.png", size: 1, bytes: try png()))
        for size in [-1, bytes.count] {
            let file = try CompanionFileExport(content: .init(kind: "other", name: "a.bin", size: size, bytes: bytes, text: "fallback"))
            #expect(file.bytes == bytes)
        }
        let text = try CompanionFileExport(content: .init(kind: "text", name: "a.txt", bytes: bytes, text: "exact"))
        #expect(text.bytes == Data("exact".utf8))
        expectUnavailable(.init(kind: "other", name: "empty.bin", bytes: Data(), text: "fallback"))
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
