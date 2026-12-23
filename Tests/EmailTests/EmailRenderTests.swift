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

    // MARK: Dark mode pictures and buttons

    /// A 40×40 see-through picture with the given rectangles painted on it.
    private func picture(_ shapes: [(NSRect, NSColor)], as type: NSBitmapImageRep.FileType = .png) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 40, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        for (r, c) in shapes { c.setFill(); r.fill(using: .copy) }
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: type, properties: [:])!
    }
    private func src(_ d: Data, _ type: String = "png") -> String { "data:image/\(type);base64," + d.base64EncodedString() }

    /// The email in dark mode, run through the app's own page-load steps, once every picture has been looked at.
    private func darkEmail(_ html: String, blockRemote: Bool = false) async throws -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(ImageFetcher.shared, forURLScheme: "kmimg-http")
        let w = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: config)
        let c = EmailWebView.Coordinator()
        w.navigationDelegate = c
        w.loadHTMLString(EmailWebView.wrap(html, padding: "0", dark: true, blockRemote: blockRemote), baseURL: nil)
        let ready = "document.readyState==='complete'&&document.documentElement.classList.contains('lm-dark')&&!document.querySelector('img:not([data-lm-ink]):not(.skip)')"
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(100))
            if (try? await w.evaluateJavaScript(ready)) as? Bool == true { break }
        }
        try await Task.sleep(for: .milliseconds(300))   // the redrawn picture reaches the screen
        withExtendedLifetime(c) {}
        return w
    }
    /// Brightness (0 to 1) and color on screen at a point.
    private func color(_ w: WKWebView, _ x: CGFloat, _ y: CGFloat) async throws -> NSColor {
        let img = try await w.takeSnapshot(configuration: nil)
        let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!, scale = CGFloat(rep.pixelsWide) / w.frame.width
        return rep.colorAt(x: Int(x * scale), y: Int(y * scale))!.usingColorSpace(.sRGB)!
    }
    private func plated(_ w: WKWebView, _ id: String) async throws -> Bool {
        try await w.evaluateJavaScript("document.getElementById('\(id)').classList.contains('lm-plate')") as! Bool
    }

    /// An order email's logo and icons sat in white boxes on the dark page.
    func testDarkModeRedrawsDarkLogosInsteadOfBoxingThem() async throws {
        let ink = NSRect(x: 2, y: 2, width: 14, height: 36), other = NSRect(x: 22, y: 2, width: 14, height: 36)
        let logo = src(picture([(ink, .black), (other, .orange)]))
        let icon = src(picture([(ink, NSColor(deviceRed: 118/255, green: 118/255, blue: 118/255, alpha: 0.55))]))   // the real icons' grey, half see-through
        let w = try await darkEmail(#"<div style="background:#fff"><img id="logo" src="\#(logo)" style="position:absolute;left:0;top:0"><img id="icon" src="\#(icon)" style="position:absolute;left:100px;top:0"></div>"#, blockRemote: true)
        for id in ["logo", "icon"] { let p = try await plated(w, id); XCTAssertFalse(p, "no white box behind the \(id)") }
        let gap = try await color(w, 19, 20), letters = try await color(w, 9, 20), carrot = try await color(w, 29, 20), line = try await color(w, 109, 20)
        XCTAssertLessThan(gap.brightnessComponent, 0.2, "the page shows through the logo")
        XCTAssertGreaterThan(letters.brightnessComponent, 0.7, "black letters turn light")
        XCTAssertGreaterThan(carrot.redComponent - carrot.blueComponent, 0.6, "the orange part keeps its color")
        let redrawn = try await w.evaluateJavaScript("document.getElementById('icon').style.content!==''") as! Bool
        XCTAssertTrue(redrawn, "a faint grey icon is redrawn lighter")
        XCTAssertGreaterThan(line.brightnessComponent, 0.38, "a faint grey icon is still visible")
    }

    /// Lightening a black badge would hide the white words on it.
    func testDarkModeLeavesBadgesAndSendersDarkSectionsAlone() async throws {
        let badge = src(picture([(NSRect(x: 2, y: 2, width: 36, height: 36), .black), (NSRect(x: 12, y: 12, width: 14, height: 14), .white)]))
        let ink = src(picture([(NSRect(x: 2, y: 2, width: 14, height: 36), .black)]))
        let w = try await darkEmail(#"<img id="badge" src="\#(badge)" style="position:absolute;left:0;top:0"><div style="background:#0a3d91;position:absolute;left:100px;top:0"><img class="skip" id="own" src="\#(ink)"></div>"#)
        let p = try await plated(w, "badge"), black = try await color(w, 6, 20), white = try await color(w, 19, 20), own = try await color(w, 109, 20)
        XCTAssertFalse(p)
        XCTAssertLessThan(black.brightnessComponent, 0.1, "the badge stays black")
        XCTAssertGreaterThan(white.brightnessComponent, 0.9, "with its white words")
        XCTAssertLessThan(own.brightnessComponent, 0.1, "a picture on the sender's own dark color isn't touched")
    }

    /// Pictures come through Keymail's fetcher, which has to let the page read them. Plain http can't be read, and a GIF
    /// would stop moving if redrawn: both keep the white backing, so dark ink never disappears.
    func testDarkModeRedrawsFetchedPicturesAndBacksTheRest() async throws {
        let shape = [(NSRect(x: 2, y: 2, width: 14, height: 36), NSColor.black)]
        let server = try HardeningFlowsTests.Server()
        server.body = picture(shape)
        let port = await server.start()
        let w = try await darkEmail(#"<img id="fetched" crossorigin="anonymous" src="kmimg-http://127.0.0.1:\#(port)/a.png" style="position:absolute;left:0;top:0"><img id="http" src="http://127.0.0.1:\#(port)/b.png" style="position:absolute;left:100px;top:0"><img id="gif" src="\#(src(picture(shape, as: .gif), "gif"))" style="position:absolute;left:200px;top:0">"#)
        let fetched = try await plated(w, "fetched"), http = try await plated(w, "http"), gif = try await plated(w, "gif"), ink = try await color(w, 9, 20)
        XCTAssertFalse(fetched)
        XCTAssertGreaterThan(ink.brightnessComponent, 0.7, "a fetched logo is redrawn light")
        XCTAssertTrue(http, "a picture that can't be read keeps its white backing")
        XCTAssertTrue(gif, "a GIF keeps its white backing")
    }

    func testDarkModeKeepsBlackButtonsVisible() async throws {
        let w = try await darkEmail(##"""
        <div style="background:#fff"><a id="black" style="display:block;background:#000;color:#fff" href="https://x.com">Shop now</a>
        <table id="table" style="background:#111"><tr><td><a style="color:#fff" href="https://x.com">Track order</a></td></tr></table>
        <a id="green" style="display:block;background:#43B02A;color:#fff" href="https://x.com">View order</a></div>
        <div id="footer" style="background:#000;color:#fff">Help <a id="inFooter" style="display:block;background:#000;color:#fff" href="https://x.com">Privacy</a></div>
        """##)
        func bg(_ id: String) async throws -> String { try await w.evaluateJavaScript("getComputedStyle(document.getElementById('\(id)')).backgroundColor") as! String }
        let black = try await bg("black"), table = try await bg("table"), green = try await bg("green"), footer = try await bg("footer"), inFooter = try await bg("inFooter")
        XCTAssertEqual(black, "rgb(77, 77, 77)", "a black button stands out from the dark page")
        XCTAssertEqual(table, "rgb(77, 77, 77)", "also when the color is on the table around the link")
        XCTAssertEqual(green, "rgb(67, 176, 42)", "a colored button keeps its color")
        XCTAssertEqual(footer, "rgb(0, 0, 0)", "a black section isn't a button")
        XCTAssertEqual(inFooter, "rgb(0, 0, 0)", "a link in a black section stays part of it")
    }
}

private final class Nav: NSObject, WKNavigationDelegate {
    let done: () -> Void
    init(_ done: @escaping () -> Void) { self.done = done }
    func webView(_ w: WKWebView, didFinish n: WKNavigation!) { done() }
}
