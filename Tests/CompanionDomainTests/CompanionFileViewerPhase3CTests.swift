import Foundation
import Testing
@testable import CompanionDomain

@Suite struct CompanionFileViewerPhase3CTests {
    @Test(arguments: ["Makefile", "src/MAKEFILE", "Dockerfile", "build.v2/dOcKeRfiLe", #"C:\src\Makefile"#,
                      "app.SWIFT", "data.Json", "changes.DIFF", "patch.patch", "system.log", "table.CSV", "table.TsV"])
    func routesCodeAndStructuredFiles(_ name: String) {
        #expect(CompanionSyntaxPreview.isSupportedFileName(name))
    }

    @Test(arguments: ["", "Makefile.txt", "Dockerfile.dev", "fooMakefile", "Makefile/notes",
                      "data.csv/README", "script.swift.bak", "swift", "tsv", "log", "notes.md", "plain.txt"])
    func requiresAnExactBasenameOrSupportedExtension(_ name: String) {
        #expect(!CompanionSyntaxPreview.isSupportedFileName(name))
    }

    @Test func onlyCompleteCurrentTextOrMediaCanOfferExport() {
        for content in [CompanionContent(kind: "text", name: "report.html", text: "<p>Hello</p>"),
                        CompanionContent(kind: "audio", name: "sample.wav", mimeType: "audio/wav", bytes: Data([1]))] {
            #expect(CompanionFilePreview.canOfferExport(content, sourceMatches: true))
            #expect(!CompanionFilePreview.canOfferExport(content, sourceMatches: false))
            var partial = content
            partial.truncated = true
            #expect(!CompanionFilePreview.canOfferExport(partial, sourceMatches: true))
            var oversized = content
            oversized.tooLarge = true
            #expect(!CompanionFilePreview.canOfferExport(oversized, sourceMatches: true))
        }
    }

    @Test func exportChecksTheSelectedPayloadInUTF8Bytes() {
        var content = CompanionContent(kind: "text", name: "__init__.py", bytes: Data([0]), text: "")
        #expect(!CompanionFilePreview.canOfferExport(content, sourceMatches: true))
        content.text = "é"
        content.size = 1
        #expect(!CompanionFilePreview.canOfferExport(content, sourceMatches: true))
        content.size = 2
        #expect(CompanionFilePreview.canOfferExport(content, sourceMatches: true))
        content.size = -1
        #expect(CompanionFilePreview.canOfferExport(content, sourceMatches: true))
        content.kind = "other"
        content.size = 2
        #expect(!CompanionFilePreview.canOfferExport(content, sourceMatches: true))
        content.size = 1
        #expect(CompanionFilePreview.canOfferExport(content, sourceMatches: true))
    }

    @Test func exportRequiresNonemptyBoundedBytesEvenWithoutSizeFlags() {
        let limit = CompanionContent.maximumPreviewBytes
        var text = CompanionContent(kind: "text", name: "__init__.py", text: "")
        #expect(!CompanionFilePreview.canOfferExport(text, sourceMatches: true))
        text.text = String(repeating: "x", count: limit)
        #expect(CompanionFilePreview.canOfferExport(text, sourceMatches: true))
        text.text?.append("x")
        #expect(!CompanionFilePreview.canOfferExport(text, sourceMatches: true))

        var file = CompanionContent(kind: "other", name: "sample.bin")
        #expect(!CompanionFilePreview.canOfferExport(file, sourceMatches: true))
        file.bytes = Data()
        #expect(!CompanionFilePreview.canOfferExport(file, sourceMatches: true))
        file.bytes = Data(count: limit + 1)
        #expect(!CompanionFilePreview.canOfferExport(file, sourceMatches: true))
        let media = CompanionContent(kind: "video", name: "clip.mp4", mimeType: "video/mp4", size: 2, bytes: Data([0]))
        #expect(!CompanionFilePreview.canOfferExport(media, sourceMatches: true))
    }

    @Test func mediaSummaryUsesPlaybackFormatAndLocalizedByteCount() throws {
        let audio = CompanionContent(kind: "audio", name: "track", mimeType: "audio/mpeg", bytes: Data(count: 412_000))
        let video = CompanionContent(kind: "video", name: "clip.bin", mimeType: "video/mp4",
                                     size: 2_400_000, bytes: Data(count: 2_400_000))
        let mp3 = try CompanionMediaPreview.payload(audio)
        let mp4 = try CompanionMediaPreview.payload(video)
        #expect(CompanionFilePreview.mediaSummary(mp3) == "MP3 · \(CompanionContent.byteLabel(412_000))")
        #expect(CompanionFilePreview.mediaSummary(mp4) == "MP4 · \(CompanionContent.byteLabel(2_400_000))")
    }

    @Test func eitherViewerCanProtectDismissalUntilBothReset() {
        let disabled = CompanionFilePreview.shouldDisableInteractiveDismiss(imageZoomScale:htmlZoomScale:)
        let imageFit = CompanionImageZoomMath.minimumZoomScale
        let htmlFit = CompanionHTMLZoom.minimumScale
        #expect(!disabled(imageFit, htmlFit))
        #expect(!disabled(CompanionImageZoomMath.zoomedThreshold, CompanionHTMLZoom.interactiveDismissThreshold))
        #expect(disabled(CompanionImageZoomMath.zoomedThreshold.nextUp, htmlFit))
        #expect(disabled(imageFit, CompanionHTMLZoom.interactiveDismissThreshold.nextUp))
        #expect(disabled(2, 3))
        #expect(disabled(2, htmlFit))
        #expect(!disabled(imageFit, .nan))
    }
}
