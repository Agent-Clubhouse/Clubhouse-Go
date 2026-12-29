import Foundation
import Testing
@testable import CompanionDomain

struct CompanionRichTextPasteTests {

    // MARK: - Plain-Text & Raw Code / Existing-Markdown Protection

    @Test func plainTextOnlyPasteboardReturnsNil() {
        #expect(CompanionRichTextPaste.markdown(htmlData: nil, rtfData: nil, plainText: "Hello world") == nil)
        #expect(CompanionRichTextPaste.markdown(htmlData: Data(), rtfData: Data(), plainText: "Hello world") == nil)
    }

    @Test func plainHTMLWrappersPreserveRawPlainText() {
        let html = """
        <div style="color: #222; font-family: -apple-system, sans-serif;">
          <span>Check foo_bar, a * b, a[0], and #12</span>
        </div>
        """
        #expect(CompanionRichTextPaste.markdown(fromHTML: html, plainText: "Check foo_bar, a * b, a[0], and #12") == nil)
    }

    @Test func vsCodeSyntaxHighlightedHTMLPreservesRawPlainText() {
        let plain = "func foo_bar(a: Int, b: Int) -> Int {\n    // a * b + arr[0]\n    return a * b\n}"
        let html = """
        <meta charset='utf-8'>
        <div style="color: #d4d4d4; background-color: #1e1e1e; font-family: Menlo, Monaco, 'Courier New', monospace; font-size: 12px; white-space: pre;">
          <div><span style="color: #569cd6; font-weight: bold;">func</span><span style="color: #d4d4d4;"> </span><span style="color: #dcdcaa;">foo_bar</span>(a: Int, b: Int) -&gt; Int {</div>
          <div>    <span style="color: #6a9955; font-style: italic;">// a * b + arr[0]</span></div>
          <div>    <span style="color: #c586c0;">return</span> a * b</div>
          <div>}</div>
        </div>
        """
        #expect(CompanionRichTextPaste.markdown(fromHTML: html, plainText: plain) == nil)
    }

    @Test func xcodeSyntaxHighlightedRTFPreservesRawPlainText() {
        let plain = "func foo_bar() { let x = a[0] * b }"
        let rtf = #"{\rtf1\ansi\ansicpg1252{\fonttbl\f0\fmodern\fcharset0 Menlo-Regular;}{\colortbl;\red0\green0\blue255;\red0\green128\blue0;}\f0\fs24 \cf1\b func\b0  foo_bar() \{ \cf2\i let\i0  x = a[0] * b \}}"#
        #expect(CompanionRichTextPaste.markdown(fromRTF: rtf, plainText: plain) == nil)

        // Large-font monospace code (e.g. 18pt Terminal/Xcode or UIKit-synthesized RTF) must never become a heading.
        let largeMonoRTF = #"{\rtf1\ansi{\fonttbl\f0\fmodern Menlo;}\f0\fs36 let foo_bar = a * b[0]}"#
        #expect(CompanionRichTextPaste.markdown(fromRTF: largeMonoRTF, plainText: "let foo_bar = a * b[0]") == nil)

        // Plain iOS 17pt (\fs34) system body RTF must never become a heading.
        let iosBodyRTF = #"{\rtf1\ansi{\fonttbl\f0\fswiss Helvetica;}\f0\fs34 Plain iOS body text}"#
        #expect(CompanionRichTextPaste.markdown(fromRTF: iosBodyRTF, plainText: "Plain iOS body text") == nil)

        // Large-font all-monospace HTML must never become a heading.
        let largeMonoHTML = #"<div style="font-family: Menlo, monospace; font-size: 24px">let foo_bar = a * b[0]</div>"#
        #expect(CompanionRichTextPaste.markdown(fromHTML: largeMonoHTML, plainText: "let foo_bar = a * b[0]") == nil)
    }

    @Test func userAuthoredMarkdownInPlainHTMLOrRTFIsUntouched() {
        let md = "**already** [md](https://example.com) and `code` and foo_bar"
        let html = "<div>\(md)</div>"
        let rtf = "{\\rtf1\\ansi \(md)}"
        #expect(CompanionRichTextPaste.markdown(fromHTML: html, plainText: md) == nil)
        #expect(CompanionRichTextPaste.markdown(fromRTF: rtf, plainText: md) == nil)
    }

    @Test func ordinaryProsePunctuationIsNotBackslashEscaped() {
        let html = "<p>Use <strong>foo_bar</strong> with a * b, items[0], and #1.</p>"
        let md = CompanionRichTextPaste.markdown(fromHTML: html, plainText: "Use foo_bar with a * b, items[0], and #1.")
        #expect(md == "Use **foo_bar** with a * b, items[0], and #1.")
    }

    // MARK: - Google Docs

    @Test func googleDocsNormalWeightBWrapperNeverBoldsPlainPaste() {
        let html = """
        <meta charset="utf-8">
        <b style="font-weight:normal;" id="docs-internal-guid-12345678-aaaa-bbbb-cccc-1234567890ab">
          <p dir="ltr" style="line-height:1.38;margin-top:0pt;margin-bottom:0pt;">
            <span style="font-size:11pt;font-family:Arial,sans-serif;font-weight:400;font-style:normal;">Just plain text from Docs.</span>
          </p>
        </b>
        """
        #expect(CompanionRichTextPaste.markdown(fromHTML: html, plainText: "Just plain text from Docs.") == nil)
    }

    @Test func googleDocsFormattingSpansAndNestedAriaLevelLists() {
        let html = """
        <meta charset="utf-8">
        <b style="font-weight:normal;" id="docs-internal-guid-abcdef01-2345-6789-abcd-ef0123456789">
          <h1 dir="ltr"><span style="font-size:20pt;font-weight:700;">Launch Notes</span></h1>
          <p dir="ltr"><span style="font-weight:400;">Ship </span><span style="font-weight:700;">fast </span><span style="font-weight:700;">safely</span><span style="font-weight:400;">, with </span><span style="font-style:italic;">care</span><span style="font-weight:400;">, not </span><span style="text-decoration:line-through;">hacks</span><span style="font-weight:400;">, via </span><span style="font-family:'Courier New',monospace;">swift test</span><span style="font-weight:400;">.</span></p>
          <ul>
            <li dir="ltr" aria-level="1"><p><span>Top bullet</span></p></li>
            <li dir="ltr" aria-level="2"><p><span>Nested bullet</span></p></li>
          </ul>
          <ol>
            <li dir="ltr" aria-level="1"><p><span>Step one</span></p></li>
            <li dir="ltr" aria-level="2"><p><span>Sub-step A</span></p></li>
            <li dir="ltr" aria-level="2"><p><span>Sub-step B</span></p></li>
            <li dir="ltr" aria-level="1"><p><span>Step two</span></p></li>
          </ol>
        </b>
        """
        let expected = """
        # Launch Notes

        Ship **fast safely**, with *care*, not ~~hacks~~, via `swift test`.

        - Top bullet
          - Nested bullet

        1. Step one
           1. Sub-step A
           2. Sub-step B
        2. Step two
        """
        #expect(CompanionRichTextPaste.markdown(fromHTML: html) == expected)
    }

    // MARK: - Apple Notes (HTML & RTF)

    @Test func appleNotesHTMLHeadingsInlineFormattingNestedListsAndMonospace() {
        let html = """
        <div><span style="font-size: 28px"><b>Weekly Plan</b></span></div>
        <div><br></div>
        <div>Review <b>priority</b>, <i>scope</i>, and <s>old tasks</s> in <a href="https://example.com/plan">the doc</a>.</div>
        <div>Run <span style="font-family: Menlo">git status</span> first.</div>
        <ul>
          <li>Design</li>
          <ul>
            <li>Wire paste hook</li>
            <li>Add tests</li>
          </ul>
          <li>Verify</li>
        </ul>
        """
        let expected = """
        # Weekly Plan

        Review **priority**, *scope*, and ~~old tasks~~ in [the doc](https://example.com/plan).

        Run `git status` first.

        - Design
          - Wire paste hook
          - Add tests
        - Verify
        """
        #expect(CompanionRichTextPaste.markdown(fromHTML: html) == expected)
    }

    @Test func appleNotesRTFHeadingsListsLinksUnicodeAndMonospace() {
        let rtf = #"""
        {\rtf1\ansi\ansicpg1252\cocoartf2761
        {\fonttbl\f0\fswiss\fcharset0 Helvetica;\f1\fmodern\fcharset0 Menlo-Regular;}
        {\colortbl;\red255\green255\blue255;\red0\green0\blue255;}
        {\*\expandedcolortbl;;\cssrgb\c0\c0\c100000;}
        {\info{\author Secret Metadata}}
        {\pict\pngblip 89504E470D0A1A0A}
        \pard\f0\fs48\b Release Checklist\b0\par
        \pard\f0\fs24 Check \b bold\b0 , \i italic\i0 , \strike old\strike0 , \f1 cmd_run\f0 , caf\'e9, and \u-10179?\u-8640? in {\field{\*\fldinst{HYPERLINK "https://example.com/docs(v2)"}}{\fldrslt Docs}}.\par
        \pard\li720\ls1\ilvl0{\listtext	•	}First item\par
        \pard\li1440\ls1\ilvl1{\listtext	◦	}Nested item\par
        \pard\li720\ls2\ilvl0{\listtext	1.	}One\par
        \pard\li720\ls2\ilvl0{\listtext	2.	}Two\par
        }
        """#
        let expected = """
        # Release Checklist

        Check **bold**, *italic*, ~~old~~, `cmd_run`, café, and 🙀 in [Docs](https://example.com/docs%28v2%29).

        - First item
          - Nested item
        1. One
        2. Two
        """
        #expect(CompanionRichTextPaste.markdown(fromRTF: rtf) == expected)
    }

    @Test func rtfMacRomanAndUTF8CodepagesAndPnTextLists() {
        let macRTF = #"{\rtf1\mac\deff0{\fonttbl{\f0 Helvetica;}}\b Caf\'8e\b0}"#
        #expect(CompanionRichTextPaste.markdown(fromRTF: macRTF) == "**Café**")

        let utf8RTF = #"{\rtf1\ansi\ansicpg65001{\fonttbl{\f0 Helvetica;}}\i \u8212?\'e2\'9c\'93\i0}"#
        #expect(CompanionRichTextPaste.markdown(fromRTF: utf8RTF) == "*—✓*")

        let pnList = #"{\rtf1\ansi{\fonttbl{\f0 Arial;}}\pard\li360{\pntext \'b7\tab}Alpha\par\pard\li720{\pntext o\tab}Beta\par\pard Normal tail\par}"#
        #expect(CompanionRichTextPaste.markdown(fromRTF: pnList) == "- Alpha\n  - Beta\n\nNormal tail")
    }

    @Test func rtfMultiLineMonospaceBlockInMixedDocumentBecomesFencedCode() {
        let rtf = #"{\rtf1\ansi{\fonttbl{\f0 Helvetica;}{\f1\fmodern Menlo;}}\pard\f0\fs36\b Snippet\b0\par\pard\f1\fs24 let a = 1\par\pard\f1\fs24 let b = 2\par}"#
        let expected = """
        ## Snippet

        ```
        let a = 1
        let b = 2
        ```
        """
        #expect(CompanionRichTextPaste.markdown(fromRTF: rtf) == expected)
    }

    // MARK: - Microsoft Word

    @Test func wordHeadingsConditionalCommentsMsoListsAndTables() {
        let html = """
        <html>
        <head>
        <style>p.MsoNormal { margin: 0; }</style>
        <!--[if gte mso 9]><xml><w:WordDocument><w:View>Normal</w:View></w:WordDocument></xml><![endif]-->
        </head>
        <body>
        <p class="MsoHeading1">Spec Overview<o:p></o:p></p>
        <p class="MsoNormal">Read <a href="https://example.com/spec">the spec</a>.<o:p>&nbsp;</o:p></p>
        <p class="MsoListParagraphCxSpFirst" style="mso-list:l0 level1 lfo1">
          <!--[if !supportLists]><span style="mso-list:Ignore">·<span>&nbsp;&nbsp;</span></span><![endif]-->Bullet one<o:p></o:p>
        </p>
        <p class="MsoListParagraphCxSpMiddle" style="mso-list:l0 level2 lfo1">
          <![if !supportLists]><span style="mso-list:Ignore">o<span>&nbsp;&nbsp;</span></span><![endif]>Nested bullet<o:p></o:p>
        </p>
        <p class="MsoListParagraphCxSpLast" style="mso-list:l1 level1 lfo2">
          <!--[if !supportLists]--><span style="mso-list:Ignore">1.<span>&nbsp;&nbsp;</span></span><!--[endif]-->Ordered item<o:p></o:p>
        </p>
        <table>
          <tr><td><p class="MsoNormal"><b>Key</b></p></td><td><p class="MsoNormal"><b>Value</b></p></td></tr>
          <tr><td><p class="MsoNormal">a|b</p></td><td><p class="MsoNormal">42</p></td></tr>
        </table>
        </body>
        </html>
        """
        let expected = """
        # Spec Overview

        Read [the spec](https://example.com/spec).

        - Bullet one
          - Nested bullet
        1. Ordered item

        | **Key** | **Value** |
        | --- | --- |
        | a\\|b | 42 |
        """
        #expect(CompanionRichTextPaste.markdown(fromHTML: html) == expected)
    }

    // MARK: - Web HTML

    @Test func webRichHTMLBlocksCodeFencesBlockquotesListsHRAndTables() {
        let html = """
        <h2>API Guide</h2>
        <p>Use<strong> bold </strong>and <em>italic</em>, <del>removed</del>, and <code>`tick`</code>.</p>
        <pre><code class="language-swift">let fence = "```"\nprint(fence)\n</code></pre>
        <blockquote>
          <p>Outer quote</p>
          <blockquote><p>Nested quote</p></blockquote>
        </blockquote>
        <ol start="5">
          <li>Fifth</li>
          <li>Sixth</li>
        </ol>
        <hr>
        <table>
          <thead><tr><th>Name</th><th>Expr</th></tr></thead>
          <tbody><tr><td>OR</td><td>a | b</td></tr></tbody>
        </table>
        """
        let expected = """
        ## API Guide

        Use **bold** and *italic*, ~~removed~~, and `` `tick` ``.

        ````swift
        let fence = "```"
        print(fence)
        ````

        > Outer quote
        >
        > > Nested quote

        5. Fifth
        6. Sixth

        ---

        | Name | Expr |
        | --- | --- |
        | OR | a \\| b |
        """
        #expect(CompanionRichTextPaste.markdown(fromHTML: html) == expected)
    }

    @Test func complexColspanTableDegradesGracefullyWithoutBrokenGFM() {
        let html = """
        <table>
          <tr><th colspan="2">Summary</th></tr>
          <tr><td><b>Left</b></td><td>Right</td></tr>
        </table>
        """
        let md = CompanionRichTextPaste.markdown(fromHTML: html)
        #expect(md == "Summary\n\n**Left** | Right")
    }

    @Test func singlePassHTMLEntityDecodingNoDoubleUnescapingAndSurrogateRejection() {
        let html = "<p><strong>&amp;lt;script&amp;gt;</strong> &#147;smart&#148; &#x2014; &#0; &#xD800; &copy; &unknown;</p>"
        let md = CompanionRichTextPaste.markdown(fromHTML: html)
        #expect(md == "**&lt;script&gt;** “smart” — &#0; &#xD800; © &unknown;")
    }

    @Test func safeLinkDestinationEncodingAndLabelBracketEscaping() {
        let html = #"<p>See <a href="https://example.com/a (b)/doc v1">Ref [1]</a> or <a href="mailto:team@example.com">Email</a>.</p>"#
        let md = CompanionRichTextPaste.markdown(fromHTML: html)
        #expect(md == #"See [Ref \[1\]](https://example.com/a%20%28b%29/doc%20v1) or [Email](mailto:team@example.com)."#)
    }

    // MARK: - Security: Malicious HTML & Unsafe Link Schemes

    @Test func dangerousTagsAndRemoteImagesAreStripped() {
        let html = """
        <html>
        <head>
          <base href="https://evil.example/">
          <meta http-equiv="refresh" content="0;url=https://evil.example/">
          <link rel="stylesheet" href="https://evil.example/a.css">
          <style>body { background: url(https://evil.example/track.png); }</style>
        </head>
        <body>
          <script>var x = "<b>INJECTED</b>"; fetch("https://evil.example");</script>
          <noscript><p><b>NOSCRIPT</b></p></noscript>
          <template><p><b>TEMPLATE</b></p></template>
          <svg onload="alert(1)"><text>SVG_TEXT</text><svg><text>NESTED</text></svg></svg>
          <iframe src="https://evil.example/frame">IFRAME_TEXT</iframe>
          <object data="https://evil.example/obj">OBJ_TEXT</object>
          <embed src="https://evil.example/emb">
          <p>Safe <b>content</b><img src="https://evil.example/pixel.png" alt="tracker"> here.</p>
          <!--><b>After short comment</b>
        </body>
        </html>
        """
        let md = CompanionRichTextPaste.markdown(fromHTML: html)
        #expect(md == "Safe **content** here.\n\n**After short comment**")
        #expect(md?.contains("INJECTED") == false)
        #expect(md?.contains("NOSCRIPT") == false)
        #expect(md?.contains("TEMPLATE") == false)
        #expect(md?.contains("SVG_TEXT") == false)
        #expect(md?.contains("IFRAME_TEXT") == false)
        #expect(md?.contains("OBJ_TEXT") == false)
        #expect(md?.contains("evil.example") == false)
        #expect(md?.contains("![") == false)
    }

    @Test func unsafeLinkSchemesDegradeCleanlyToVisibleText() {
        let unsafeHrefs = [
            "javascript:alert(1)",
            "JAVASCRIPT:alert(1)",
            "  javascript:alert(1)  ",
            "j a v a s c r i p t:alert(1)",
            "java\tscript:alert(1)",
            "java\nscript:alert(1)",
            "&#106;avascript:alert(1)",
            "&#x6a;avascript:alert(1)",
            "data:text/html,<script>alert(1)</script>",
            "vbscript:msgbox(1)",
            "file:///etc/passwd",
            "tel:+15551234567",
            "clubhouse://agent/123",
            "//evil.example/protocol-relative",
            "/relative/path",
            "../parent/path",
            "http://",
            "mailto:   "
        ]
        for href in unsafeHrefs {
            // Standalone unsafe link has no semantic formatting -> falls back to plain text (nil).
            let solo = "<a href=\"\(href)\">Click me</a>"
            #expect(CompanionRichTextPaste.markdown(fromHTML: solo, plainText: "Click me") == nil, "Solo unsafe href should not emit link: \(href)")

            // Inside formatted paragraph -> degrades cleanly to visible text, no link destination.
            let mixed = "<p><b>Keep</b> <a href=\"\(href)\">Click me</a></p>"
            let md = CompanionRichTextPaste.markdown(fromHTML: mixed)
            #expect(md == "**Keep** Click me", "Mixed unsafe href should degrade to visible text: \(href)")
        }
    }

    @Test func unsafeRTFHyperlinkDegradesToVisibleText() {
        let rtf = #"{\rtf1\ansi \b Bold\b0  {\field{\*\fldinst{HYPERLINK "javascript:alert(1)"}}{\fldrslt Click me}}}"#
        #expect(CompanionRichTextPaste.markdown(fromRTF: rtf) == "**Bold** Click me")

        let soloUnsafe = #"{\rtf1\ansi {\field{\*\fldinst{HYPERLINK "file:///etc/passwd"}}{\fldrslt secret}}}"#
        #expect(CompanionRichTextPaste.markdown(fromRTF: soloUnsafe, plainText: "secret") == nil)
    }

    // MARK: - Bounds & Malformed Inputs

    @Test func oversizeInputsReturnNil() {
        let bigHTML = "<p><b>" + String(repeating: "a", count: CompanionRichTextPaste.maxInputBytes + 1) + "</b></p>"
        #expect(CompanionRichTextPaste.markdown(fromHTML: bigHTML) == nil)
        #expect(CompanionRichTextPaste.markdown(htmlData: Data(bigHTML.utf8), rtfData: nil, plainText: "fallback") == nil)

        let bigRTF = "{\\rtf1\\ansi \\b " + String(repeating: "a", count: CompanionRichTextPaste.maxInputBytes + 1) + "}"
        #expect(CompanionRichTextPaste.markdown(fromRTF: bigRTF) == nil)
        #expect(CompanionRichTextPaste.markdown(htmlData: nil, rtfData: Data(bigRTF.utf8), plainText: "fallback") == nil)
    }

    @Test func deeplyNestedHTMLAndRTFReturnNil() {
        let openDivs = String(repeating: "<div>", count: CompanionRichTextPaste.maxNestingDepth + 5)
        let closeDivs = String(repeating: "</div>", count: CompanionRichTextPaste.maxNestingDepth + 5)
        let deepHTML = "\(openDivs)<b>hello</b>\(closeDivs)"
        #expect(CompanionRichTextPaste.markdown(fromHTML: deepHTML, plainText: "hello") == nil)

        let openBraces = String(repeating: "{", count: CompanionRichTextPaste.maxNestingDepth + 5)
        let closeBraces = String(repeating: "}", count: CompanionRichTextPaste.maxNestingDepth + 5)
        let deepRTF = "{\\rtf1\\ansi \(openBraces)\\b hello\(closeBraces)}"
        #expect(CompanionRichTextPaste.markdown(fromRTF: deepRTF, plainText: "hello") == nil)
    }

    @Test func malformedRTFAndHTMLFallbackSafely() {
        #expect(CompanionRichTextPaste.markdown(fromRTF: "not rtf at all", plainText: "plain") == nil)
        #expect(CompanionRichTextPaste.markdown(fromRTF: #"{\rtf1\ansi \b unclosed brace"#, plainText: "unclosed") == nil)
        #expect(CompanionRichTextPaste.markdown(fromRTF: #"{\rtf1\ansi \b extra}}"#, plainText: "extra") == nil)

        // Unclosed script / comment / tag finish cleanly in linear time.
        #expect(CompanionRichTextPaste.markdown(fromHTML: "<script>unclosed script <b>nope</b>", plainText: "p") == nil)
        #expect(CompanionRichTextPaste.markdown(fromHTML: "<!-- unclosed comment <b>nope</b>", plainText: "p") == nil)
        #expect(CompanionRichTextPaste.markdown(fromHTML: "<p><b>Unclosed bold") == "**Unclosed bold**")
    }

    @Test func htmlPreferredOverRTFWithFallbackAndBOMSupport() {
        let htmlWithBOM = Data([0xEF, 0xBB, 0xBF]) + Data("<p><strong>From HTML</strong></p>".utf8)
        let rtf = Data(#"{\rtf1\ansi \i From RTF\i0}"#.utf8)
        #expect(CompanionRichTextPaste.markdown(htmlData: htmlWithBOM, rtfData: rtf, plainText: "From HTML") == "**From HTML**")

        // When HTML carries no semantic formatting, valid RTF can still convert if RTF has semantic formatting.
        let plainHTML = Data("<div>From RTF</div>".utf8)
        #expect(CompanionRichTextPaste.markdown(htmlData: plainHTML, rtfData: rtf, plainText: "From RTF") == "*From RTF*")

        // UTF-16 LE BOM HTML data decodes cleanly.
        let utf16HTML = "<p><strong>UTF16</strong></p>".data(using: .utf16LittleEndian)!
        let bomUTF16 = Data([0xFF, 0xFE]) + utf16HTML
        #expect(CompanionRichTextPaste.markdown(htmlData: bomUTF16, rtfData: nil, plainText: "UTF16") == "**UTF16**")
    }

    @Test func adjacentDelimitersCheckboxesAndLinearPathologicalInputs() {
        #expect(CompanionRichTextPaste.markdown(fromHTML: "<p><b>foo</b><i>bar</i> and <b><i>both</i></b></p>") == "**foo**_bar_ and ***both***")
        #expect(CompanionRichTextPaste.markdown(fromHTML: "<p><span style=\"font-style:oblique\">ob</span> <span style=\"text-decoration-line:line-through\">st</span></p>") == "*ob* ~~st~~")
        #expect(CompanionRichTextPaste.markdown(fromHTML: "<ul><li><input type=\"checkbox\" checked> Done</li><li><input type=\"checkbox\"> Todo</li></ul>") == "- [x] Done\n- [ ] Todo")

        // Pathological inputs stay bounded and linear-time (no quadratic backtracking).
        let manyAngles = String(repeating: "<", count: 100_000)
        #expect(CompanionRichTextPaste.markdown(fromHTML: manyAngles, plainText: manyAngles) == nil)
        let manyAmps = String(repeating: "&", count: 100_000)
        #expect(CompanionRichTextPaste.markdown(fromHTML: manyAmps, plainText: manyAmps) == nil)
        let bigUnclosedScript = "<script>" + String(repeating: "a", count: 200_000)
        #expect(CompanionRichTextPaste.markdown(fromHTML: bigUnclosedScript, plainText: "") == nil)
    }

    // MARK: - Desktop Portable 8-Scenario Parity (`Agent-Clubhouse/Clubhouse` PR #6801)

    @Test func desktopPortableEightScenariosMatchExactly() {
        func resolve(html: String, plainText: String, asPlainText: Bool = false) -> String {
            if asPlainText { return plainText }
            return CompanionRichTextPaste.markdown(fromHTML: html, plainText: plainText) ?? plainText
        }

        // 1. Apple Notes rich text paste with sibling nested `<ul>` inside `<ul>`
        let s1 = resolve(
            html: "<h2>Sprint Notes</h2><p>Ship <b>bold</b>, <i>italic</i>, and <s>old</s> items.</p><ul><li>Prepare rollout</li><ul><li>Verify alerts</li></ul><li>Notify team</li></ul>",
            plainText: "Sprint Notes\nShip bold, italic, and old items.\nPrepare rollout\nVerify alerts\nNotify team"
        )
        #expect(s1 == "## Sprint Notes\n\nShip **bold**, *italic*, and ~~old~~ items.\n\n- Prepare rollout\n  - Verify alerts\n- Notify team")

        // 2. Microsoft Word paste with Windows CF_HTML header prefix, MsoNormal, `<o:p>`, and table with `<br>`
        let s2 = resolve(
            html: "Version:0.9\r\nStartHTML:00000097\r\nEndHTML:00000999\r\n<html><head><style>p.MsoNormal{margin:0;}</style></head><body><!--StartFragment--><p class=\"MsoNormal\">See&nbsp;<a href=\"https://example.com/spec\">Spec</a><o:p>&nbsp;</o:p></p><table><thead><tr><th style=\"font-weight:bold\">Service</th><th>Owner | Team</th></tr></thead><tbody><tr><td><p class=\"MsoNormal\">API<o:p>&nbsp;</o:p></p></td><td><p>Core<br>Platform</p></td></tr></tbody></table><!--EndFragment--></body></html>",
            plainText: "See Spec\nService Owner | Team\nAPI Core Platform"
        )
        #expect(s2 == "See [Spec](https://example.com/spec)\n\n| Service | Owner \\| Team |\n| --- | --- |\n| API | Core Platform |")

        // 3. Google Docs non-bold document wrapper
        let s3 = resolve(
            html: "<meta charset=\"utf-8\"><b style=\"font-weight:normal;\" id=\"docs-internal-guid-1\"><p><span style=\"font-weight:400;\">Review the </span><span style=\"font-weight:700;\">launch checklist</span><span style=\"font-weight:400;\"> with </span><span style=\"font-style:italic;font-weight:400;\">care</span><span style=\"font-weight:400;\"> and open </span><a href=\"https://docs.example.com/launch\"><span style=\"font-weight:400;\">docs</span></a><span style=\"font-weight:400;\">.</span></p></b>",
            plainText: "Review the launch checklist with care and open docs."
        )
        #expect(s3 == "Review the **launch checklist** with *care* and open [docs](https://docs.example.com/launch).")

        // 4. Web and Slack rich paste (links, inline code, fenced ts, nested blockquote, hr)
        let s4 = resolve(
            html: "<p>Check <a href=\"https://example.com/guide\">Guide</a> and run <code>npm test</code></p><pre><code class=\"language-ts\">const ok = true;\n</code></pre><blockquote><p>Outer</p><blockquote><p>Inner</p></blockquote></blockquote><hr><p>Done</p>",
            plainText: "Check Guide and run npm test\nconst ok = true;\nOuter\nInner\nDone"
        )
        #expect(s4 == "Check [Guide](https://example.com/guide) and run `npm test`\n\n```ts\nconst ok = true;\n```\n\n> Outer\n>\n> > Inner\n\n---\n\nDone")

        // 5. Code editor & terminal syntax-highlighted paste preserves raw plain text verbatim
        let s5HTML = "<meta charset=\"utf-8\"><div style=\"color:#d4d4d4;background-color:#1e1e1e;font-family:Menlo, Monaco, monospace;white-space:pre;\"><div><span style=\"color:#569cd6;font-weight:bold;\">const</span><span style=\"color:#d4d4d4;\"> count_total = a * b;</span></div><div><span style=\"color:#6a9955;font-style:italic;\">// keep_raw *stars*</span></div></div>"
        let s5Plain = "const count_total = a * b;\n// keep_raw *stars*"
        #expect(CompanionRichTextPaste.markdown(fromHTML: s5HTML, plainText: s5Plain) == nil)
        #expect(resolve(html: s5HTML, plainText: s5Plain) == s5Plain)

        // 6. Malicious HTML and unsafe link schemes stripped cleanly
        let s6 = resolve(
            html: "<script>alert(1)</script><iframe src=\"https://evil.example\"></iframe><svg onload=\"alert(1)\"><text>bad</text></svg><p>Click <a href=\"javascript:alert(1)\">bad</a>, <a href=\"data:text/html,hi\">data</a>, and <a href=\"https://safe.example/doc\">safe</a>.<img src=\"https://evil.example/pixel.png\" onerror=\"alert(1)\"></p>",
            plainText: "Click bad, data, and safe."
        )
        #expect(s6 == "Click bad, data, and [safe](https://safe.example/doc).")

        // 7. Paste-as-plain-text (`asPlainText = true`) and unformatted HTML fallback preserve literal syntax
        let s7Plain = "foo_bar *keep* # heading **bold** arr[0]"
        #expect(resolve(html: "<h1>Ignored Heading</h1><p><strong>Ignored Bold</strong></p>", plainText: s7Plain, asPlainText: true) == s7Plain)
        #expect(CompanionRichTextPaste.markdown(fromHTML: "<div>\(s7Plain)</div>", plainText: s7Plain) == nil)

        // 8. Oversize clipboard HTML (14000 * "<p><b>oversize</b></p>" = 308,000 bytes > 256 KiB) falls back safely
        let s8HTML = String(repeating: "<p><b>oversize</b></p>", count: 14_000)
        let s8Plain = "plain fallback for oversize clipboard"
        #expect(s8HTML.utf8.count == 308_000)
        #expect(CompanionRichTextPaste.maxInputBytes == 256 * 1024)
        #expect(CompanionRichTextPaste.markdown(fromHTML: s8HTML, plainText: s8Plain) == nil)
        #expect(resolve(html: s8HTML, plainText: s8Plain) == s8Plain)
    }

    // MARK: - Review Regression Tests (P1, P2, P3)

    @Test func ariaLevelIntegerExtremesNeverOverflow() {
        let minHTML = "<ul><li aria-level=\"-9223372036854775808\">Min level</li></ul>"
        let maxHTML = "<ul><li aria-level=\"9223372036854775807\">Max level</li></ul>"
        #expect(CompanionRichTextPaste.markdown(fromHTML: minHTML) == "- Min level")
        #expect(CompanionRichTextPaste.markdown(fromHTML: maxHTML) == "                - Max level")
    }

    @Test func adversarialWideAndTallTableStaysBounded() {
        // 1 wide row (400 cells) + 200 single-cell rows = 80,000 padded cells if naive, exceeding the 4,096 cell cap.
        let wideRow = "<tr>" + String(repeating: "<td>c</td>", count: 400) + "</tr>"
        let tallRows = String(repeating: "<tr><td>r</td></tr>", count: 200)
        let html = "<table>\(wideRow)\(tallRows)</table><p><b>Done</b></p>"
        let md = CompanionRichTextPaste.markdown(fromHTML: html)
        #expect(md != nil)
        #expect(md?.contains("| --- |") == false, "Adversarial matrix must degrade cleanly rather than padding to 80,000 GFM cells")
        #expect(md?.hasSuffix("**Done**") == true)
    }

    @Test func leadingLineBreaksAndRepeatedRTFRunsStayLinear() {
        let manyHTMLBreaks = "<p>" + String(repeating: "<br>", count: 32_000) + "<b>hi</b></p>"
        #expect(CompanionRichTextPaste.markdown(fromHTML: manyHTMLBreaks) == "**hi**")

        let manyRTFBreaks = "{\\rtf1\\ansi " + String(repeating: "\\line ", count: 32_000) + "\\b hi\\b0}"
        #expect(CompanionRichTextPaste.markdown(fromRTF: manyRTFBreaks) == "**hi**")
    }

    @Test func linkLabelInjectionAndUnmatchedBackticksCannotBreakOut() {
        let backslashBreakout = #"<p><a href="https://good.example">x\](javascript:alert(1)) [y</a></p>"#
        let md1 = CompanionRichTextPaste.markdown(fromHTML: backslashBreakout)
        #expect(md1 == #"[x\\\](javascript:alert(1)) \[y](https://good.example)"#)

        let backtickBreakout = #"<p><a href="https://good.example">`x](javascript:alert(1))</a></p>"#
        let md2 = CompanionRichTextPaste.markdown(fromHTML: backtickBreakout)
        #expect(md2 == #"[\`x\](javascript:alert(1))](https://good.example)"#)

        let genuineCodeInLink = #"<p><a href="https://good.example">run <code>a[0]</code></a></p>"#
        let md3 = CompanionRichTextPaste.markdown(fromHTML: genuineCodeInLink)
        #expect(md3 == #"[run `a[0]`](https://good.example)"#)
    }

    @Test func genericContainerBlocksAndRTFTableCellsNeverJoinWords() {
        let detailsHTML = "<details><summary><b>Toggle</b></summary><p>One</p><p>Two</p></details>"
        #expect(CompanionRichTextPaste.markdown(fromHTML: detailsHTML) == "**Toggle**\n\nOne\n\nTwo")

        let customHTML = "<custom-card><p><b>Alpha</b></p><p>Beta</p></custom-card>"
        #expect(CompanionRichTextPaste.markdown(fromHTML: customHTML) == "**Alpha**\n\nBeta")

        let rtfTable = #"{\rtf1\ansi \b Name\b0\cell Age\cell\row Bob\cell 42\cell\row}"#
        #expect(CompanionRichTextPaste.markdown(fromRTF: rtfTable) == "**Name** | Age\n\nBob | 42")
    }

    @Test func listNonLiChildrenAndTableCaptionsArePreserved() {
        let wrappedList = "<ul><div><li>Wrapped A</li><li>Wrapped B</li></div><p>Note</p></ul>"
        #expect(CompanionRichTextPaste.markdown(fromHTML: wrappedList) == "- Wrapped A\n- Wrapped B\n- Note")

        let captionedTable = "<table><caption><b>Metrics</b></caption><tr><th>K</th><th>V</th></tr><tr><td>a</td><td>1</td></tr></table>"
        #expect(CompanionRichTextPaste.markdown(fromHTML: captionedTable) == "**Metrics**\n\n| K | V |\n| --- | --- |\n| a | 1 |")
    }

    @Test func customMonoFontsXcodeLightDocCommentsAndMonoBlankLines() {
        let geistMono = #"<div style="font-family: 'Geist Mono', monospace; white-space: pre;"><div><span style="font-style:italic">// raw_comment *stars*</span></div></div>"#
        #expect(CompanionRichTextPaste.markdown(fromHTML: geistMono, plainText: "// raw_comment *stars*") == nil)

        // Xcode Default (Light) uses HelveticaNeue for `///` doc comments mixed with SFMono code lines.
        let xcodeLightRTF = #"{\rtf1\ansi{\fonttbl\f0\fmodern SFMono-Regular;\f1\fswiss HelveticaNeue;}\pard\f1 /// Adds values.\par\pard\f0 \b func\b0  add(a: Int) -> Int \{\par\pard\f0 \par\pard\f0     return a + 1\par\pard\f0 \}}"#
        let xcodeLightPlain = "/// Adds values.\nfunc add(a: Int) -> Int {\n\n    return a + 1\n}"
        #expect(CompanionRichTextPaste.markdown(fromRTF: xcodeLightRTF, plainText: xcodeLightPlain) == nil)

        // Mixed HTML document preserves blank lines inside coalesced monospace blocks.
        let mixedHTML = #"<h2>Code</h2><div style="font-family: Menlo">let a = 1</div><div style="font-family: Menlo"><br></div><div style="font-family: Menlo">let b = 2</div>"#
        #expect(CompanionRichTextPaste.markdown(fromHTML: mixedHTML) == "## Code\n\n```\nlet a = 1\n\nlet b = 2\n```")

        // Mixed RTF document preserves blank lines inside coalesced monospace blocks.
        let mixedRTF = #"{\rtf1\ansi{\fonttbl\f0\fswiss Helvetica;\f1\fmodern Menlo;}\pard\f0\fs36\b Code\b0\par\pard\f1\fs24 let a = 1\par\pard\f1\fs24 \par\pard\f1\fs24 let b = 2\par}"#
        #expect(CompanionRichTextPaste.markdown(fromRTF: mixedRTF) == "## Code\n\n```\nlet a = 1\n\nlet b = 2\n```")
    }

    @Test func whiteSpacePreWrapPreservesIntentionalNewlines() {
        let html = "<div style=\"white-space: pre-wrap\">Line 1 <b>bold</b>\nLine 2\nLine 3</div>"
        #expect(CompanionRichTextPaste.markdown(fromHTML: html) == "Line 1 **bold**\nLine 2\nLine 3")
    }

    @Test func orderedListNestedIndentationFollowsCommonMarkMarkerWidth() {
        let oneDigit = "<ol><li>First<ul><li>Nested</li></ul></li><li>Second</li></ol>"
        #expect(CompanionRichTextPaste.markdown(fromHTML: oneDigit) == "1. First\n   - Nested\n2. Second")

        let twoDigit = "<ol start=\"10\"><li>Tenth<ul><li>Nested</li></ul></li></ol>"
        #expect(CompanionRichTextPaste.markdown(fromHTML: twoDigit) == "10. Tenth\n    - Nested")

        let unordered = "<ul><li>First<ul><li>Nested</li></ul></li></ul>"
        #expect(CompanionRichTextPaste.markdown(fromHTML: unordered) == "- First\n  - Nested")
    }

    @Test func rtfHardeningAndUnterminatedWordConditionalComment() {
        // RTF `\uN` fallback skipping must stop at group close `}`.
        let rtfGroupClose = #"{\rtf1\ansi {\b\u8217}text here}"#
        #expect(CompanionRichTextPaste.markdown(fromRTF: rtfGroupClose) == "**’**text here")

        // RTF `\v` hidden text must be skipped.
        let rtfHidden = #"{\rtf1\ansi \b Visible\b0 {\v hidden secret} end}"#
        #expect(CompanionRichTextPaste.markdown(fromRTF: rtfHidden) == "**Visible** end")

        // Unterminated Word conditional comment must not swallow the rest of the HTML document.
        let unterminatedComment = "<!--[if !supportLists]--><b>Still here</b>"
        #expect(CompanionRichTextPaste.markdown(fromHTML: unterminatedComment) == "**Still here**")
    }

    // MARK: - Delta Review Regression Tests (P2-1, P2-2, P2-3, P3)

    @Test func htmlOnlyAndRTFOnlyUnformattedAndPlainTextExtraction() {
        // HTML-only (`plainText == nil`) returns extracted text for unformatted prose & all-monospace code.
        #expect(CompanionRichTextPaste.markdown(fromHTML: "<p>Hello there</p>", plainText: nil) == "Hello there")
        #expect(CompanionRichTextPaste.markdown(fromHTML: "<p>Hello there</p>", plainText: "Hello there") == nil)
        let monoHTML = #"<div style="font-family: Menlo; white-space: pre">let x = a * b</div>"#
        #expect(CompanionRichTextPaste.markdown(fromHTML: monoHTML, plainText: nil) == "let x = a * b")
        #expect(CompanionRichTextPaste.markdown(fromHTML: monoHTML, plainText: "let x = a * b") == nil)

        // RTF-only (`plainText == nil`) returns extracted text for plain prose & all-monospace code.
        #expect(CompanionRichTextPaste.markdown(fromRTF: #"{\rtf1\ansi Hello RTF}"#, plainText: nil) == "Hello RTF")
        let monoRTF = #"{\rtf1\ansi{\fonttbl\f0\fmodern Menlo;}\f0 let x = a * b}"#
        #expect(CompanionRichTextPaste.markdown(fromRTF: monoRTF, plainText: nil) == "let x = a * b")
        #expect(CompanionRichTextPaste.markdown(fromRTF: monoRTF, plainText: "let x = a * b") == nil)

        // Pure-Swift `plainText(...)` extracts unformatted text for Paste and Match Style and rejects oversize input.
        let richHTML = Data("<p><strong>Bold</strong> and <a href=\"https://example.com\">link</a></p>".utf8)
        #expect(CompanionRichTextPaste.plainText(htmlData: richHTML, rtfData: nil, plainText: nil) == "Bold and link")
        let richRTF = Data(#"{\rtf1\ansi \b Bold\b0  and \i italic\i0}"#.utf8)
        #expect(CompanionRichTextPaste.plainText(htmlData: nil, rtfData: richRTF, plainText: nil) == "Bold and italic")
        let oversize = Data(String(repeating: "<p><b>x</b></p>", count: 20_000).utf8)
        #expect(CompanionRichTextPaste.plainText(htmlData: oversize, rtfData: nil, plainText: nil) == nil)
    }

    @Test func wordAndRTFOrderedToUnorderedListsUseCommonMarkParentMarkerWidth() {
        let wordHTML = """
        <p class="MsoListParagraph" style="mso-list:l0 level1 lfo1"><span style="mso-list:Ignore">1. </span>One</p>
        <p class="MsoListParagraph" style="mso-list:l0 level2 lfo1"><span style="mso-list:Ignore">· </span>Nested</p>
        <p class="MsoListParagraph" style="mso-list:l0 level1 lfo1"><span style="mso-list:Ignore">2. </span>Two</p>
        <p class="MsoListParagraph" style="mso-list:l0 level1 lfo1"><span style="mso-list:Ignore">10. </span>Ten</p>
        <p class="MsoListParagraph" style="mso-list:l0 level2 lfo1"><span style="mso-list:Ignore">· </span>Deep</p>
        """
        #expect(CompanionRichTextPaste.markdown(fromHTML: wordHTML) == "1. One\n   - Nested\n2. Two\n10. Ten\n    - Deep")

        let rtfList = #"""
        {\rtf1\ansi{\fonttbl\f0 Helvetica;}
        \pard\ls1\ilvl0{\listtext 1.\tab}One\par
        \pard\ls1\ilvl1{\listtext •\tab}Nested\par
        \pard\ls1\ilvl0{\listtext 2.\tab}Two\par
        \pard\ls1\ilvl0{\listtext 10.\tab}Ten\par
        \pard\ls1\ilvl1{\listtext •\tab}Deep\par
        }
        """#
        #expect(CompanionRichTextPaste.markdown(fromRTF: rtfList) == "1. One\n   - Nested\n2. Two\n10. Ten\n    - Deep")
    }

    @Test func xcodeDefaultLightTrailingAndMultilineDocCommentsStayRawCode() {
        // Case 1: trailing `/// Doc` in proportional font on the same line as monospace code.
        let trailingRTF = #"{\rtf1\ansi{\fonttbl\f0\fmodern SFMono-Regular;\f1\fswiss HelveticaNeue;}\pard\f0 case b \f1 /// Doc\par\pard\f0 case c\par}"#
        let trailingPlain = "case b /// Doc\ncase c"
        #expect(CompanionRichTextPaste.markdown(fromRTF: trailingRTF, plainText: trailingPlain) == nil)

        // Case 2: multi-line `/** ... */` doc comment where interior body lines lack leading `*`.
        let blockCommentRTF = #"{\rtf1\ansi{\fonttbl\f0\fmodern SFMono-Regular;\f1\fswiss HelveticaNeue;}\pard\f1 /**\par\pard\f1 Body line without star\par\pard\f1 */\par\pard\f0 \b func\b0  foo() \{\}\par}"#
        let blockCommentPlain = "/**\nBody line without star\n*/\nfunc foo() {}"
        #expect(CompanionRichTextPaste.markdown(fromRTF: blockCommentRTF, plainText: blockCommentPlain) == nil)
    }

    @Test func unsupportedRTFCodepageWhiteSpaceNormalResetAndEmptyListOrQuote() {
        // Unsupported RTF codepage (`\ansicpg1251`) with high-byte `\'hh` falls back to plainText (no mojibake).
        let cyrillicRTF = #"{\rtf1\ansi\ansicpg1251 \b \'cf\'f0\b0}"#
        #expect(CompanionRichTextPaste.markdown(fromRTF: cyrillicRTF, plainText: "Пр") == nil)
        // Same codepage with only `\uN` Unicode escapes still works safely.
        let unicodeRTF = #"{\rtf1\ansi\ansicpg1251 \b \u1055?\u1088?\b0}"#
        #expect(CompanionRichTextPaste.markdown(fromRTF: unicodeRTF, plainText: "Пр") == "**Пр**")

        // CSS `white-space: normal` resets newline preservation inside a `white-space: pre-wrap` parent.
        let wsReset = "<div style=\"white-space: pre-wrap\">Line 1\n<span style=\"white-space: normal\"><b>a</b>\nb</span></div>"
        #expect(CompanionRichTextPaste.markdown(fromHTML: wsReset) == "Line 1\n**a** b")

        // Empty `<li>` does not advance `<ol>` numbering.
        #expect(CompanionRichTextPaste.markdown(fromHTML: "<ol><li>a</li><li></li><li>b</li></ol>") == "1. a\n2. b")

        // Empty `<blockquote>` does not emit a stray `>`.
        #expect(CompanionRichTextPaste.markdown(fromHTML: "<blockquote><p>   </p></blockquote><p><b>After</b></p>") == "**After**")
    }
}
