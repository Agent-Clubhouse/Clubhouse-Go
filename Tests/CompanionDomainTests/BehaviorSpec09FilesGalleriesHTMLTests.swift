import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport
@testable import CompanionDomain

/// Wave 2 binding for Domain 09 (`file-and-gallery-previews.feature`, `html-preview-sandbox-and-source.feature`,
/// `artifact-preview-isolation.feature`).
///
/// Replies in the Desktop preview shape are fed through the real `CompanionLiveService` content read.
///
/// Desktop-host-only, not asserted here: content sniffing and `typeMismatch`, the host's read sizes (`largestRead`),
/// its `previewUnavailableReason` codes (Go shows its own limit text from `tooLarge`), remote-content consent, the
/// renderer process's memory budget and the sealed artifact view. Go has no received-file offer consumer, so the
/// "no rendered preview for a received file" rule has no Go route; one must set `permitsScriptedHTML = false`.
@Suite @MainActor struct BehaviorSpec09FilesGalleriesHTMLTests {
    private func cases(_ key: String) throws -> [(inputs: AnnexJSON, expected: AnnexJSON)] {
        let fixture = try BehaviorSpecFixtures.json("files-galleries-and-html-previews.json")
        let entries = try #require(BehaviorSpecFixtures.array(fixture[key]))
        #expect(!entries.isEmpty)
        return try entries.map { (try #require($0["inputs"]), try #require($0["expected"])) }
    }

    private var zipCaps: AnnexJSON {
        get throws { try JSONDecoder().decode(AnnexJSON.self, from: JSONEncoder().encode(AnnexZIPListingCaps.v1)) }
    }

    private func harness() async throws -> LiveServiceHarness {
        let caps = try zipCaps
        return try await LiveServiceHarness.start {
            await $0.setCapability("richContent", .object(["enabled": .bool(true),
                "zipListing": .object(["version": .integer(1), "caps": caps])]))
        }
    }

    private func read(_ harness: LiveServiceHarness, _ reply: [String: AnnexJSON]) async throws -> CompanionContent {
        await harness.transport.setRead("chatContent", .object(reply))
        return try await harness.service.content(.file(try #require(reply["name"]?.string)), target: harness.target)
    }

    @Test func htmlNamesAreRecognizedRegardlessOfCase() throws {
        for (inputs, expected) in try cases("htmlNames") {
            let names = try #require(BehaviorSpecFixtures.stringArray(inputs["names"]))
            let html = names.map { CompanionHTMLPreviewPolicy.isHTML(.init(kind: "text", name: $0, text: "<p></p>")) }
            #expect(html.map { AnnexJSON.bool($0) } == BehaviorSpecFixtures.array(expected["html"]))
        }
    }

    @Test func anImageNamedAsAPDFIsShownAsAnImageUnderItsOwnName() async throws {
        let h = try await harness()
        defer { h.stop() }
        for (inputs, expected) in try cases("imageTypes") {
            let base64 = try #require(inputs["base64"]?.string)
            let content = try await read(h, ["kind": .string("image"), "name": try #require(inputs["name"]),
                "mimeType": try #require(expected["mimeType"]), "base64": .string(base64), "typeMismatch": .bool(true)])
            #expect(content.kind == "image")
            #expect(content.name == inputs["name"]?.string)
            #expect(content.mimeType == expected["mimeType"]?.string)
            #expect(content.bytes == Data(base64Encoded: base64))
            #expect(content.pdfBytes == nil, "The name never routes image bytes to PDFKit")
            #expect(try CompanionFileExport(content: content).contentType == .png)
        }
    }

    @Test func receivedMarkupKeepsItsExactSourceAndNeverLoadsAsAPageResource() async throws {
        let h = try await harness()
        defer { h.stop() }
        for (inputs, expected) in try cases("receivedText") {
            let name = try #require(inputs["name"]?.string)
            let source = try #require(inputs["source"]?.string)
            let content = try await read(h, ["kind": .string("text"), "name": .string(name), "text": .string(source),
                "mimeType": try #require(expected["mimeType"]), "previewUnavailableReason": .string("html_preview_unavailable")])
            let expectedSource = try #require(expected["source"]?.string)
            #expect(content.text?.utf8.elementsEqual(expectedSource.utf8) == true)
            #expect(content.mimeType == expected["mimeType"]?.string)
            if name.hasSuffix(".md") {
                #expect(!CompanionHTMLPreviewPolicy.isHTML(content), "Markup in a text file stays inert")
            }
            #expect(throws: CompanionHTMLSiblingError.refused) { try CompanionHTMLSiblingAsset(content) }
        }
    }

    @Test func oversizedFilesReturnInformationAndALimitWithoutBytes() async throws {
        let h = try await harness()
        defer { h.stop() }
        for (inputs, expected) in try cases("previewLimits") {
            let name = try #require(inputs["name"]?.string)
            let size = try #require(inputs["size"]?.integer)
            let content = try await read(h, ["kind": try #require(expected["kind"]), "name": .string(name), "size": .integer(size),
                "tooLarge": .bool(true), "previewUnavailableReason": try #require(expected["reason"])])
            #expect(content.kind == expected["kind"]?.string)
            #expect(content.name == name && content.size == Int(size))
            #expect(content.tooLarge && content.bytes == nil && content.text == nil && content.pdfBytes == nil)
            #expect(content.sizeLabel.contains(CompanionContent.byteLabel(size)))
            #expect(content.sizeLabel.contains("Preview limit"))
            #expect(throws: CompanionContentError.self) { try CompanionFileExport(content: content) }
        }

        // The phone's own ceiling holds even if a computer sends the bytes anyway.
        let over = Data(count: CompanionContent.maximumPreviewBytes + 1).base64EncodedString()
        await #expect(throws: CompanionServiceError.self) {
            try await read(h, ["kind": .string("pdf"), "name": .string("report.pdf"), "base64": .string(over)])
        }
    }

    @Test func textPreviewEndsAtACompleteCharacterAndSaysMoreExists() async throws {
        let h = try await harness()
        defer { h.stop() }
        for (inputs, expected) in try cases("textBoundary") {
            let prefix = String(repeating: try #require(inputs["prefix"]?.string),
                                count: Int(try #require(inputs["prefixLength"]?.integer)))
            let full = prefix + (try #require(inputs["suffix"]?.string))
            let length = Int(try #require(expected["textLength"]?.integer))
            let content = try await read(h, ["kind": .string("text"), "name": try #require(inputs["name"]),
                "text": .string(prefix), "size": .integer(Int64(full.utf8.count)), "truncated": .bool(true)])
            #expect(content.text?.utf16.count == length)
            #expect(content.text?.contains("\u{FFFD}") == false)
            #expect(content.truncated == BehaviorSpecFixtures.bool(expected["truncated"]))
            #expect(content.sizeLabel.contains("Partial preview"))
            #expect(throws: CompanionContentError.self) { try CompanionFileExport(content: content) }
        }
    }

    @Test func zipPreviewListsEntriesWithoutReceivingOrExtractingFiles() async throws {
        let h = try await harness()
        defer { h.stop() }
        for (inputs, expected) in try cases("zipListings") {
            let entries = try #require(BehaviorSpecFixtures.array(expected["entries"]))
            let archive = try #require(inputs["base64"]?.string)
            let size = try #require(Data(base64Encoded: archive)).count
            var reply: [String: AnnexJSON] = ["kind": .string("zip"), "name": try #require(inputs["name"]),
                "size": .integer(Int64(size)), "entryCount": .integer(Int64(entries.count)),
                "entries": .array(entries), "truncated": try #require(expected["truncated"]), "caps": try zipCaps]
            let content = try await read(h, reply)
            let listing = try #require(content.zipListing)
            #expect(content.bytes == nil && content.text == nil)
            #expect(listing.truncated == BehaviorSpecFixtures.bool(expected["truncated"]))
            #expect(listing.entries.map(\.name) == entries.compactMap { $0["name"]?.string })
            #expect(listing.entries.map(\.compressedSize) == entries.compactMap { $0["compressedSize"]?.integer })
            #expect(listing.entries.map(\.uncompressedSize) == entries.compactMap { $0["uncompressedSize"]?.integer })
            #expect(listing.entries.map(\.isDirectory) == entries.compactMap { BehaviorSpecFixtures.bool($0["isDirectory"]) })

            // A listing that also carries the archive is refused outright.
            reply["base64"] = try #require(inputs["base64"])
            await #expect(throws: CompanionServiceError.self) { try await read(h, reply) }
        }
    }

    @Test func inlineReportPolicyBlocksRemoteContentAndCannotBeRelaxed() throws {
        for (inputs, expected) in try cases("desktopResourcePolicy") {
            let directives = CompanionHTMLPreviewPolicy.csp.components(separatedBy: "; ")
            if BehaviorSpecFixtures.bool(inputs["remote"]) == false {
                for directive in try #require(BehaviorSpecFixtures.stringArray(expected["directives"])) {
                    #expect(directives.contains(directive), "Missing \(directive)")
                }
            } else {
                // Desktop-only consent. Go keeps forms and popups closed and offers no remote source at all.
                #expect(directives.contains("form-action 'none'") && directives.contains("sandbox allow-scripts"))
                let sibling = CompanionHTMLPreviewPolicy.csp(siblings: .init())
                for policy in [CompanionHTMLPreviewPolicy.csp, sibling] {
                    #expect(!policy.contains("http:") && !policy.contains("https:"))
                    #expect(policy.contains("connect-src 'none'"))
                }
            }
        }
        let origin = CompanionHTMLSiblingOrigin()
        let rules = try JSONDecoder().decode(AnnexJSON.self, from: Data(
            CompanionHTMLPreviewPolicy.rules(documentURL: origin.documentURL, siblings: origin).utf8))
        let first = try #require(BehaviorSpecFixtures.array(rules)?.first)
        #expect(first["trigger"]?["url-filter"]?.string == ".*" && first["action"]?["type"]?.string == "block")

        // The inline style and script survive preparation; the original Source is untouched.
        let source = "<style>p{color:teal}</style><script>let a = 1</script><img src=\"https://example.org/a.png\">"
        let prepared = String(decoding: try CompanionHTMLPreviewPolicy.document(source), as: UTF8.self)
        #expect(prepared.hasSuffix(source))
    }

    @Test func overBudgetPreviewIsRefusedWhileSourceStaysReadable() throws {
        // The Desktop memory budget is host-only. Go's own budget is source size, refused before anything renders.
        for (_, expected) in try cases("desktopBudget") {
            #expect(expected["reason"]?.string?.isEmpty == false)
            let source = String(repeating: "a", count: CompanionHTMLPreviewPolicy.maximumSourceBytes + 1)
            let content = CompanionContent(kind: "text", name: "report.html", text: source)
            #expect(throws: CompanionStructuredPreviewError.self) { try CompanionHTMLPreviewPolicy.document(source) }
            #expect(content.text == source)
        }
    }

    /// Go's counterpart of a sealed view: each opened page keeps the bytes it read and reaches only its own origin.
    @Test func eachPageViewKeepsItsOwnCopyAndRefusesAnotherViewsURL() async throws {
        let sealed = try cases("sealedCompanions")
        let inputs = try #require(sealed.first).inputs
        let name = try #require(inputs["name"]?.string)
        let published = try #require(inputs["published"]?.string)
        let edited = try #require(inputs["edited"]?.string)
        var onDisk = published
        var reads = 0
        let source = CompanionHTMLSiblingSource(document: "/work/report/index.html", windows: false,
            resolve: { .file(path: $0, name: ($0 as NSString).lastPathComponent, kind: "text", size: nil) },
            read: { path, admit in
                try admit(.file(path: path, name: name, kind: "text", size: nil))
                reads += 1
                return .init(kind: "text", name: name, text: onDisk)
            })
        func load(_ loader: CompanionHTMLSiblingLoader) async throws -> String {
            let asset: CompanionHTMLSiblingAsset = try await withCheckedThrowingContinuation { continuation in
                loader.load(name, id: UUID()) { continuation.resume(with: $0) }
            }
            return String(decoding: asset.bytes, as: UTF8.self)
        }

        let view = CompanionHTMLSiblingLoader(source)
        #expect(try await load(view) == sealed[0].expected["body"]?.string)
        onDisk = edited
        #expect(try await load(view) == sealed[0].expected["body"]?.string)
        #expect(reads == 1)
        let reopened = CompanionHTMLSiblingLoader(source)
        #expect(try await load(reopened) == edited)

        let status = try #require(sealed.last).expected
        let own = CompanionHTMLSiblingOrigin(), other = CompanionHTMLSiblingOrigin()
        func response(_ origin: CompanionHTMLSiblingOrigin) -> Int64 {
            own.relativePath(for: URL(string: origin.folderURL + name)!) == name ? 200 : 403
        }
        #expect(response(own) == status["ownStatus"]?.integer)
        #expect(response(other) == status["otherStatus"]?.integer)
        view.retire()
        await #expect(throws: CancellationError.self) { _ = try await load(view) }
        reopened.retire()
    }

    @Test func aRetiredReadPublishesNoContent() async throws {
        let h = try await harness()
        defer { h.stop() }
        for (inputs, expected) in try cases("retiredReads") {
            let name = try #require(inputs["name"]?.string)
            let reason = try #require(expected["reason"]?.string)
            await h.transport.failRead("chatContent", .rejected(status: 403, code: reason, message: nil))
            var published: CompanionContent?
            await #expect(throws: CompanionServiceError.self) {
                published = try await h.service.content(.file(name), target: h.target)
            }
            #expect(published == nil)
        }

        // A sibling read still in flight when its page retires never completes into the page.
        var gate: CheckedContinuation<Void, Never>?
        var completions = 0
        let loader = CompanionHTMLSiblingLoader(.init(document: "/work/index.html", windows: false,
            resolve: { .file(path: $0, name: "index.html", kind: "text", size: nil) },
            read: { _, _ in
                await withCheckedContinuation { gate = $0 }
                return .init(kind: "text", name: "style.css", text: "body{}")
            }))
        loader.load("style.css", id: UUID()) { _ in completions += 1 }
        try await waitUntil("the sibling read to start") { gate != nil }
        loader.retire()
        gate?.resume()
        try await waitUntil("the retired read to finish") { loader.running == 0 }
        #expect(completions == 0 && loader.cachedBytes == 0)
    }

    @Test func theGalleryStartsAtTheOpenedImageAndEndsAtTheLast() throws {
        let images: [CompanionContentReference] = ["one.png", "two.png", "three.png"].map { .file($0) }
        let gallery = try #require(CompanionImageGallery(opening: images[1], confirmed: images))
        #expect(gallery.references == images)
        #expect(gallery.initialIndex == 1 && gallery.initialReference == images[1])
        #expect(CompanionImageGallery(opening: .file("notes.md"), confirmed: images) == nil)
    }
}
