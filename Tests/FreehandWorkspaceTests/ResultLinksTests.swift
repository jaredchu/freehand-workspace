import AppKit
import SwiftUI
import XCTest
@testable import FreehandWorkspace

/// Synthetic text only. Nothing is opened, and only a private, disposable pasteboard is written.
final class ResultLinksTests: XCTestCase {
    private func found(_ text: String) -> [String] { ResultLinks.links(in: text).map(\.text) }

    func testFindsWebLinksWithPunctuationParenthesesAndMarkdown() {
        XCTAssertEqual(found("See https://example.com/a."), ["https://example.com/a"])
        XCTAssertEqual(found("(see https://example.com/a), then"), ["https://example.com/a"])
        XCTAssertEqual(found("[docs](https://example.com/docs) and [x](http://example.org/y?q=1#z)"),
                       ["https://example.com/docs", "http://example.org/y?q=1#z"])
        XCTAssertEqual(found("https://en.example.org/wiki/Foo_(bar) and https://e.example/a_(b))."),
                       ["https://en.example.org/wiki/Foo_(bar)", "https://e.example/a_(b)"])
        XCTAssertEqual(found("<https://example.com/x> `https://example.com/y` \"https://example.com/z\" **https://example.com/w**"),
                       ["https://example.com/x", "https://example.com/y", "https://example.com/z", "https://example.com/w"])
        XCTAssertEqual(found("Is it https://example.com/q?a=1&b=2! Yes; HTTPS://EXAMPLE.COM/UP"),
                       ["https://example.com/q?a=1&b=2", "HTTPS://EXAMPLE.COM/UP"])
        XCTAssertEqual(found("line one https://example.com/1\nline two\thttps://example.com/2\r\n"),
                       ["https://example.com/1", "https://example.com/2"])
        XCTAssertEqual(found("café: https://example.com/café。 見て https://example.com/パス、"),
                       ["https://example.com/café", "https://example.com/パス"])
    }

    func testMarkdownURLLabelIsNotPartOfTheCopiedDestination() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let target = "https://example.com/docs_(v1)?q=two#here"
        for label in [target, "https://other.example/old"] {
            let text = "[\(label)](\(target))."
            let links = ResultLinks.links(in: text)
            XCTAssertEqual(links.map(\.text), [target])
            let link = try XCTUnwrap(links.first)
            XCTAssertEqual(String(text[link.range]), target)
            XCTAssertTrue(ResultLinks.copy(link.text, to: board))
            XCTAssertEqual(board.string(forType: .string), target)
        }
    }

    /// Edge cases of Markdown labels: only the destination is linked, the visible text is unchanged, a bracketed URL
    /// without a destination is still a link, and a label never stands in for a destination cut off by the preview.
    func testMarkdownLabelEdgeCases() throws {
        XCTAssertEqual(found("[https://label.example](https://dest.example/a_(b))"), ["https://dest.example/a_(b)"])
        XCTAssertEqual(found("[see https://label.example/x](https://dest.example/y) and https://plain.example/z"),
                       ["https://dest.example/y", "https://plain.example/z"])
        XCTAssertEqual(found("[https://only.example/x] and (https://paren.example/y)"),
                       ["https://only.example/x", "https://paren.example/y"])
        XCTAssertEqual(ResultLinks.links(in: "[https://a.example](https://b.example/c", truncated: true).map(\.text), [])
        XCTAssertEqual(ResultLinks.links(in: "[https://a.example](https://b.example/c) ", truncated: true).map(\.text),
                       ["https://b.example/c"])

        let text = "Docs: [https://label.example/old](https://dest.example/new_(v2))."
        let links = ResultLinks.links(in: text)
        let attributed = ResultLinks.attributed(text, links: links)
        XCTAssertEqual(String(attributed.characters), text, "the label stays visible as written")
        let linked = attributed.runs.compactMap { run -> String? in
            run.link == nil ? nil : String(attributed[run.range].characters)
        }
        XCTAssertEqual(linked, ["https://dest.example/new_(v2)"])
        XCTAssertEqual(links.map(\.url.absoluteString), ["https://dest.example/new_(v2)"])
    }

    func testUnicodeLinkStillOpensAfterPercentEncoding() throws {
        let text = "https://example.com/" + String(repeating: "é", count: 400)
        let links = ResultLinks.links(in: text)
        let link = try XCTUnwrap(links.first)
        XCTAssertEqual(link.text, text)
        XCTAssertGreaterThan(link.url.absoluteString.utf8.count, ResultLinks.maxLinkLength)
        XCTAssertTrue(ResultLinks.allowsOpening(link.url))
    }

    /// The length limit applies to the source text, not its percent-encoded form, and history opens only the
    /// destinations detected in that message.
    func testHistoryOpensOnlyDetectedDestinationsWithSourceLengthLimit() throws {
        let prefix = "https://example.com/"  // 20 bytes; each é is 2 bytes
        let fits = prefix + String(repeating: "é", count: (ResultLinks.maxLinkLength - prefix.utf8.count) / 2)
        XCTAssertEqual(fits.utf8.count, ResultLinks.maxLinkLength)
        let links = ResultLinks.links(in: fits)
        let link = try XCTUnwrap(links.first)
        XCTAssertEqual(link.text, fits)
        XCTAssertTrue(ResultLinks.allowsOpening(link.url, in: links))
        XCTAssertEqual(found(fits + "x"), [], "one byte over the limit in the source is refused")

        XCTAssertFalse(ResultLinks.allowsOpening(URL(string: "https://example.com/other")!, in: links),
                       "a web URL not detected in this message is not opened")
        XCTAssertFalse(ResultLinks.allowsOpening(link.url, in: []))
        let forged = ResultLinks.Match(range: fits.startIndex..<fits.endIndex, text: "file:///etc/hosts",
                                       url: URL(string: "file:///etc/hosts")!)
        XCTAssertFalse(ResultLinks.allowsOpening(forged.url, in: [forged]), "the structural checks still apply")
        let credentials = ResultLinks.Match(range: fits.startIndex..<fits.endIndex, text: "https://u:p@example.com/",
                                            url: URL(string: "https://u:p@example.com/")!)
        XCTAssertFalse(ResultLinks.allowsOpening(credentials.url, in: [credentials]))

        // Encoded delimiters are kept as written, not decoded.
        let encoded = ResultLinks.links(in: "see https://example.com/a%2Fb%3Fc?x=%26 now")
        XCTAssertEqual(encoded.map(\.url.absoluteString), ["https://example.com/a%2Fb%3Fc?x=%26"])
        XCTAssertTrue(ResultLinks.allowsOpening(try XCTUnwrap(encoded.first).url, in: encoded))
    }

    func testTruncatedPreviewNeverLinksAnIncompleteDestination() {
        let text = "https://example.org/ok and https://example.org/part"
        XCTAssertEqual(ResultLinks.links(in: text, truncated: true).map(\.text), ["https://example.org/ok"])
        XCTAssertEqual(ResultLinks.links(in: text, truncated: false).count, 2)
        XCTAssertEqual(ResultLinks.links(in: text + " ", truncated: true).count, 2)
    }

    func testRefusesNonWebCredentialsAndMalformedLinks() {
        for text in ["file:///etc/hosts", "javascript:alert(1)", "ftp://example.com/x", "mailto:a@example.com",
                     "https://user:secret@example.com/", "https://user@example.com/", "https://@example.com",
                     "https://", "https:///path", "https:example.com", "xhttps://example.com", "http//example.com",
                     "https://example.com\\evil", "https://exa\u{202E}mple.com", "text without links"] {
            XCTAssertEqual(found(text), [], text)
        }
        XCTAssertNil(ResultLinks.webURL("https://example.com/a b"))
        XCTAssertNil(ResultLinks.webURL("https://example.com/\n"))
        XCTAssertNil(ResultLinks.webURL("https://example.com/" + String(repeating: "a", count: ResultLinks.maxLinkLength)))
        XCTAssertEqual(found("https://example.com/" + String(repeating: "a", count: ResultLinks.maxLinkLength)), [])
        XCTAssertNotNil(ResultLinks.webURL("http://127.0.0.1:8080/x"))
    }

    func testAttributedTextKeepsEveryCharacterAndMarksOnlyLinks() throws {
        let text = "Code:\n```\nlet url = \"https://example.com/a\"\n```\n# Title **bold** [t](https://example.org/b)\n"
        let links = ResultLinks.links(in: text)
        XCTAssertEqual(links.map(\.text), ["https://example.com/a", "https://example.org/b"])
        let attributed = ResultLinks.attributed(text, links: links)
        XCTAssertEqual(String(attributed.characters), text, "the visible text is unchanged, Markdown included")
        let linked = attributed.runs.compactMap { run -> String? in
            guard run.link != nil else { return nil }
            return String(attributed[run.range].characters)
        }
        XCTAssertEqual(linked, ["https://example.com/a", "https://example.org/b"])
        XCTAssertTrue(attributed.runs.filter { $0.link != nil }
            .allSatisfy { $0[AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self] != nil }, "links are underlined")
        XCTAssertTrue(attributed.runs.filter { $0.link == nil }
            .allSatisfy { $0[AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self] == nil })
        XCTAssertEqual(String(ResultLinks.attributed("no links", links: []).characters), "no links")

        let many = (1...3).map { "https://example.com/\($0)" }.joined(separator: " ") + " https://example.com/1"
        let distinct = ResultLinks.distinct(ResultLinks.links(in: many))
        XCTAssertEqual(distinct.map(\.text), ["https://example.com/1", "https://example.com/2", "https://example.com/3"])
        let labels = distinct.enumerated().map { ResultLinks.label($1, number: $0 + 1) }
        XCTAssertEqual(Set(labels).count, 3, "each link is named distinctly")
        XCTAssertEqual(labels[0], "1. https://example.com/1")
    }

    func testOpenAndCopyDecisions() {
        let web = "https://example.com/a", file = "file:///etc/hosts"
        XCTAssertEqual(ResultLinks.terminalAction(link: web, modifiers: []), .ignore)
        XCTAssertEqual(ResultLinks.terminalAction(link: file, modifiers: []), .ignore)
        XCTAssertEqual(ResultLinks.terminalAction(link: "https://u:p@example.com", modifiers: []), .ignore)
        XCTAssertEqual(ResultLinks.terminalAction(link: file, modifiers: .command),
                       .reveal(URL(filePath: "/etc/hosts", directoryHint: .notDirectory)))
        XCTAssertEqual(ResultLinks.terminalAction(link: web, modifiers: .option), .copy(web))
        XCTAssertEqual(ResultLinks.terminalAction(link: file, modifiers: [.option, .command]), .copy(file), "⌥ copies, never opens")
        XCTAssertEqual(ResultLinks.terminalAction(link: "https://example.com/\nrm -rf x", modifiers: .option), .ignore)
        XCTAssertEqual(ResultLinks.terminalAction(link: web, modifiers: .shift), .ignore)
        XCTAssertEqual(ResultLinks.terminalAction(link: web, modifiers: .control), .ignore)
        XCTAssertEqual(ResultLinks.terminalAction(link: web, modifiers: [.capsLock, .numericPad]), .ignore)

        XCTAssertTrue(ResultLinks.allowsOpening(URL(string: web)!))
        for refused in ["file:///etc/hosts", "javascript:alert(1)", "https://u:p@example.com/", "x-app://open"] {
            XCTAssertFalse(ResultLinks.allowsOpening(URL(string: refused)!), refused)
        }
    }

    func testCopyWritesOnlyTheGivenPrivatePasteboard() {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("freehand-result-links-tests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let link = "https://example.com/a_(b)?q=ü"
        XCTAssertTrue(ResultLinks.copy(link, to: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), link)
        XCTAssertFalse(ResultLinks.copy("https://example.com/\nrm -rf x", to: pasteboard))
        XCTAssertFalse(ResultLinks.copy("", to: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), link, "a refused copy leaves the pasteboard alone")
    }

    /// A disposable view with no process: the link handler copies or calls the (stubbed) open action, never both,
    /// and with no click in progress a link request does nothing.
    @MainActor func testTerminalViewRoutesLinkClicks() {
        _ = NSApplication.shared
        let view = FreehandTerminalView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        view.applyAdwaitaDark()
        var copied: [String] = []
        var opened = 0
        view.copyLink = { copied.append($0) }
        XCTAssertNil(view.clickModifiers, "no click in progress")

        XCTAssertEqual(view.handleLink("https://example.com/a", modifiers: []) { opened += 1 }, .ignore)
        XCTAssertEqual(view.handleLink("file:///etc/hosts", modifiers: []) { opened += 1 }, .ignore)
        XCTAssertEqual(opened, 0)
        XCTAssertEqual(view.handleLink("osc8://explicit/target", modifiers: .option) { opened += 1 }, .copy("osc8://explicit/target"))
        XCTAssertEqual(view.handleLink("https://example.com/a", modifiers: .command) { opened += 1 }, .open)
        XCTAssertEqual(opened, 1)
        XCTAssertEqual(copied, ["osc8://explicit/target"])
    }
}

extension ResultLinksTests {
    func testOnlyCommandClickOpensWebOrRevealsLocalFile() {
        let cwd = "/Project A", web = "https://example.org/p", file = "Sources/File.swift:84:2"
        for flags: NSEvent.ModifierFlags in [[], .shift, .control, [.command, .shift], [.command, .control]] {
            for link in [file, web] {
                XCTAssertEqual(ResultLinks.terminalAction(link: link, modifiers: flags, cwd: cwd), .ignore)
            }
        }
        XCTAssertEqual(ResultLinks.terminalAction(link: web, modifiers: [.command, .capsLock]), .open)
        XCTAssertEqual(ResultLinks.terminalAction(link: file, modifiers: .command, cwd: cwd),
                       .reveal(URL(filePath: "/Project A/Sources/File.swift", directoryHint: .notDirectory)))
        XCTAssertEqual(ResultLinks.terminalAction(link: file, modifiers: .option, cwd: cwd), .copy(file))
        XCTAssertEqual(ResultLinks.terminalAction(link: file, modifiers: .command), .ignore)
        for link in ["file://remote.example/private", "file://user@localhost/file", "//host/share", "file:///bad%00x",
                     "file:///a%0Ab", "file:////host/share", "ssh://host/a", "javascript:alert(1)", "https://a:b@x/y",
                     "https://example.org/a b", "./bad\npath", "http:///broken", "$HOME/path"] {
            XCTAssertEqual(ResultLinks.terminalAction(link: link, modifiers: .command, cwd: cwd), .ignore, link)
        }
    }

    func testFileLocationsResolveAgainstOriginalSessionWithoutChangingSourceText() {
        let text = "See `Sources/Hello World.swift:45:7`, [here](./docs/guide.md#L6), /tmp/Test.txt. Also file:///tmp/A%20B.txt and ~/Downloads/"
        let links = ResultLinks.links(in: text, cwd: "/Workspace A")
        XCTAssertEqual(links.map(\.text), ["Sources/Hello World.swift:45:7", "./docs/guide.md#L6", "/tmp/Test.txt",
                                          "file:///tmp/A%20B.txt", "~/Downloads/"])
        XCTAssertEqual(links.map(\.url.path), ["/Workspace A/Sources/Hello World.swift", "/Workspace A/docs/guide.md",
                                               "/tmp/Test.txt", "/tmp/A B.txt", NSHomeDirectory()+"/Downloads"])
        XCTAssertEqual(String(ResultLinks.attributed(text, links: links).characters), text)
        XCTAssertEqual(ResultLinks.links(in: text, cwd: "/Workspace B").first?.url.path, "/Workspace B/Sources/Hello World.swift")
    }

    func testHistoryCombinesWebAndLocalReferencesWithOneLimit() {
        XCTAssertTrue(ResultLinks.links(in: "1/2 and/or plain.example or file://remote.local/path", cwd: "/project").isEmpty)
        let text = "[https://x.test/label](https://x.test/a). ./file.swift:23 `README.md` https://site.test/dir/test.md /tmp/partial"
        let links = ResultLinks.links(in: text, truncated: true, cwd: "/project")
        XCTAssertEqual(links.map(\.text), ["https://x.test/a", "./file.swift:23", "README.md", "https://site.test/dir/test.md"])
        XCTAssertEqual(links.map(\.url.isFileURL), [false, true, true, false])
        XCTAssertEqual(String(ResultLinks.attributed(text, links: links).characters), text)
        let many = String(repeating: "docs/guide.md https://example.org/test ", count: 240)
        let results = ResultLinks.links(in: many, cwd: "/project")
        XCTAssertEqual(results.count, ResultLinks.maxLinksPerMessage)
        XCTAssertEqual(results.filter { $0.url.isFileURL }.count, 100)
    }
}

extension ResultLinksTests {
    func testCodeCommandsHostPortsAndMarkdownLabelsAreNotFiles() {
        for label in ["`FileManager.default`", "`web_projects.added`", "`git diff Sources/App.swift`",
                      "\"Freehand 0.1.5\"", "\"Use Cmd+C/Cmd+V\"", "127.0.0.1:8080", "local.test:1234",
                      "`process.start()`", "./photo.png[1]", "/tmp/file.swift(old)"] {
            XCTAssertTrue(ResultLinks.links(in: label, cwd: "/work").isEmpty, label)
        }
        let markdown = "[`docs/guide.md`](https://example.com)"
        XCTAssertEqual(ResultLinks.links(in: markdown, cwd: "/work").map(\.text), ["https://example.com"])
        let valid = "`MySources/Hello World.swift:12` `README.md` ./odd.ext? /tmp/Docs。"
        XCTAssertEqual(ResultLinks.links(in: valid, cwd: "/work").map(\.text),
                       ["MySources/Hello World.swift:12", "README.md", "./odd.ext", "/tmp/Docs"])
    }
}
