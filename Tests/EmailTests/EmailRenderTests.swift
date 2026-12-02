import XCTest
import AppKit
import WebKit
@testable import Email

/// Emails drawn the way the thread draws them (EmailWebView.wrap), measured in WebKit.
@MainActor
final class EmailRenderTests: XCTestCase {
    /// Size of the first picture after the page loads.
    func imageSize(_ body: String) async throws -> CGSize {
        let w = WKWebView(frame: NSRect(x: 0, y: 0, width: 760, height: 600))
        let loaded = expectation(description: "loaded")
        let nav = Nav { loaded.fulfill() }
        w.navigationDelegate = nav
        w.loadHTMLString(EmailWebView.wrap(body), baseURL: nil)
        await fulfillment(of: [loaded], timeout: 10)
        let r = try await w.evaluateJavaScript("var r=document.querySelector('img').getBoundingClientRect();[r.width,r.height]") as! [Double]
        return CGSize(width: r[0], height: r[1])
    }

    /// A plain 640×72 picture, inline so the test needs no network.
    var banner: String {
        let img = NSImage(size: NSSize(width: 640, height: 72), flipped: false) { r in NSColor.systemBlue.setFill(); r.fill(); return true }
        let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
        return "data:image/png;base64," + rep.representation(using: .png, properties: [:])!.base64EncodedString()
    }

    func testLogoNextToAFullWidthCellKeepsItsSize() async throws {
        // A newsletter header: the logo's cell sits beside an empty width="100%" cell.
        let html = #"<table><tr><td><img src="\#(banner)"></td><td width="100%"></td></tr></table>"#
        let s = try await imageSize(html)
        XCTAssertEqual(s.width, 640, accuracy: 1, "the logo keeps its width instead of being squeezed to nothing")
        XCTAssertEqual(s.height, 72, accuracy: 1)
    }

    /// A receipt's summary: a 100%-wide label cell beside the price. The price stayed one character wide and stacked
    /// "$ 1 9 9 . 0 0" down the page. Also checks a long link in a cell still wraps inside the window.
    func testReceiptPriceStaysOnOneLine() async throws {
        let w = WKWebView(frame: NSRect(x: 0, y: 0, width: 760, height: 600))
        let loaded = expectation(description: "loaded")
        let nav = Nav { loaded.fulfill() }
        w.navigationDelegate = nav
        let long = String(repeating: "x", count: 400)
        w.loadHTMLString(EmailWebView.wrap(#"""
        <table width="100%"><tr><td width="100%">Traveling Mailbox - Order 2228293</td><td id="p" align="right">$199.00</td></tr>
        <tr><td colspan="2" id="l">https://example.com/\#(long)</td></tr></table>
        """#), baseURL: nil)
        await fulfillment(of: [loaded], timeout: 10)
        let r = try await w.evaluateJavaScript("var p=document.getElementById('p').getBoundingClientRect(),l=document.getElementById('l').getBoundingClientRect();[p.height,l.right]") as! [Double]
        XCTAssertLessThan(r[0], 30, "the price is one line tall, not one character per line")
        XCTAssertLessThanOrEqual(r[1], 760, "a long link in a cell still wraps inside the window")
    }

    func testPicturesWiderThanTheWindowStillShrinkToFit() async throws {
        for html in [#"<img src="\#(banner)" width="2000">"#, #"<table><tr><td><img src="\#(banner)" width="2000"></td></tr></table>"#] {
            let s = try await imageSize(html)
            XCTAssertLessThanOrEqual(s.width, 760, "a picture never makes the email wider than the window: \(html.prefix(30))")
        }
    }
}

private final class Nav: NSObject, WKNavigationDelegate {
    let done: () -> Void
    init(_ done: @escaping () -> Void) { self.done = done }
    func webView(_ w: WKWebView, didFinish n: WKNavigation!) { done() }
}
