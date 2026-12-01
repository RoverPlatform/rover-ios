// Copyright (c) 2020-present, Rover Labs, Inc. All rights reserved.
// You are hereby granted a non-exclusive, worldwide, royalty-free license to use,
// copy, modify, and distribute this software in source code or binary form for use
// in connection with the web services and APIs provided by Rover.
//
// This copyright notice shall be included in all copies or substantial portions of
// the software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS
// FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
// COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER
// IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
// CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

import UIKit
import WebKit
import XCTest

@testable import RoverExperiences

@MainActor
final class AppScreensSafeAreaInsetsTests: XCTestCase {
    func testRevealWithoutAWebViewRemovesTheSkeleton() async throws {
        let host = AppScreensPageViewController(webView: nil, screenBackground: .black)
        present(host)
        XCTAssertTrue(host.showsSkeletonView)

        host.reveal()

        let faded = try await waitUntil { !host.showsSkeletonView }
        XCTAssertTrue(faded, "the skeleton was not removed")
    }

    /// The page can paint before it has its insets, within the grace period, so the
    /// placeholder covers it from the start: the plain background at once, the
    /// shimmer only once the grace period has passed.
    func testThePlaceholderCoversThePageFromTheStart() async throws {
        let host = AppScreensPageViewController(webView: WKWebView(frame: .zero), screenBackground: .black)
        present(host)
        let skeleton = try XCTUnwrap(host.skeleton)

        XCTAssertEqual(skeleton.alpha, 1, "the page shows through a transparent placeholder")
        XCTAssertFalse(skeleton.isHidden)
        XCTAssertFalse(skeleton.showsShimmer)

        let shimmering = try await waitUntil { skeleton.showsShimmer }
        XCTAssertTrue(shimmering, "the shimmer never faded in")
        XCTAssertEqual(skeleton.alpha, 1)
    }

    /// A reveal inside the grace period that then waits a long time for the page to
    /// paint still gets the shimmer, rather than a plain background for the whole wait.
    func testARevealWaitingForPaintStillShowsTheShimmer() async throws {
        let webView = WKWebView(frame: .zero)
        let navigation = WebViewNavigationWaiter()
        webView.navigationDelegate = navigation
        webView.loadHTMLString("<!doctype html><html><body>busy</body></html>", baseURL: nil)
        try await navigation.waitForFinish()
        let host = AppScreensPageViewController(webView: webView, screenBackground: .black)
        present(host)
        let skeleton = try XCTUnwrap(host.skeleton)

        // Queued before the reveal's script, so the page cannot paint for two seconds.
        _ = try await webView.evaluateJavaScript(
            "setTimeout(() => { const t = Date.now(); while (Date.now() - t < 2000) {} }, 0); true"
        )
        host.reveal()

        let shimmering = try await waitUntil(timeout: .milliseconds(1_500)) { skeleton.showsShimmer }
        XCTAssertTrue(shimmering, "the reveal cancelled the shimmer while it waited for the page to paint")
        XCTAssertTrue(host.showsSkeletonView)
    }

    /// A page in no window cannot paint, so a reveal there waits for the view to join
    /// one instead of timing out unseen, and fades once it has.
    func testRevealOutsideAWindowWaitsForOneThenFades() async throws {
        let host = AppScreensPageViewController(webView: WKWebView(frame: .zero), screenBackground: .black)
        host.revealPaintTimeout = 0.3
        host.loadViewIfNeeded()

        host.reveal()
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertTrue(host.showsSkeletonView, "the reveal must wait for a window, not time out")

        present(host)

        let faded = try await waitUntil { !host.showsSkeletonView }
        XCTAssertTrue(faded, "the reveal did not fade once the view was in a window")
    }

    /// A document loaded after the reveal, as after a template-hash mismatch, starts
    /// without the properties, and nothing reveals it again.
    func testADocumentLoadedAfterTheRevealGetsTheInsets() async throws {
        let webView = WKWebView(frame: .zero)
        let navigation = WebViewNavigationWaiter()
        webView.navigationDelegate = navigation
        let host = AppScreensPageViewController(webView: webView, screenBackground: .black)
        present(host)

        webView.loadHTMLString("<!doctype html><html><body>first</body></html>", baseURL: nil)
        try await navigation.waitForFinish()
        host.reveal()
        let revealed = try await waitUntil { !host.showsSkeletonView }
        XCTAssertTrue(revealed, "the first document's reveal did not finish")

        navigation.reset()
        webView.loadHTMLString("<!doctype html><html><body>second</body></html>", baseURL: nil)
        try await navigation.waitForFinish()

        let expected = "\(Self.cssNumber(host.view.safeAreaInsets.top))px"
        let written = try await waitUntil {
            let top = try? await webView.evaluateJavaScript(
                "document.documentElement.style.getPropertyValue('--rover-safe-area-inset-top')"
            )
            return top as? String == expected
        }
        XCTAssertTrue(written, "the second document never got --rover-safe-area-inset-top: \(expected)")
    }

    /// A document that replaces the one a reveal is waiting on starts an attempt of its
    /// own. The first attempt's timeout must not reveal it, and its own timeout must,
    /// even while it is still loading: `isLoading` stays true until every subresource
    /// has arrived, and a hung one must not hold the opaque placeholder up for good.
    /// The first document blocks its main thread, so its own wait cannot finish, and the
    /// replacement starts a second after `reveal()` and is served after ten, so the two
    /// timeouts land a second apart and the second lands mid-load.
    func testAReplacementDuringTheRevealWaitGetsATimeoutOfItsOwn() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(DelayedPageSchemeHandler(delay: 10), forURLScheme: "rover-test-slow")
        let webView = WKWebView(frame: .zero, configuration: configuration)
        let navigation = WebViewNavigationWaiter()
        webView.navigationDelegate = navigation
        let host = AppScreensPageViewController(webView: webView, screenBackground: .black)
        host.revealPaintTimeout = 2
        present(host)

        let busyPage = """
            <!doctype html><html><body>first<script>
            setTimeout(() => { const t = Date.now(); while (Date.now() - t < 6000) {} }, 0);
            </script></body></html>
            """
        webView.loadHTMLString(busyPage, baseURL: nil)
        try await navigation.waitForFinish()
        host.reveal()
        try await Task.sleep(for: .seconds(1))
        webView.load(URLRequest(url: URL(string: "rover-test-slow://page")!))

        try await Task.sleep(for: .milliseconds(1_500))
        XCTAssertTrue(host.showsSkeletonView, "the first document's timeout revealed the replacement")

        let faded = try await waitUntil { !host.showsSkeletonView }
        XCTAssertTrue(faded, "the replacement's own timeout never removed the skeleton")
        XCTAssertTrue(webView.isLoading, "the replacement finished loading, so its timeout was not what revealed it")
    }

    /// The properties are written from an isolated script world; the `{% screen %}`
    /// root's `max(env(), var())` padding in the page must still read them.
    func testWrittenInsetsReachTheScreenRootPadding() async throws {
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let html = """
            <!doctype html><html><head>
            <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
            </head><body><div data-rover-screen style="\
            padding-top: max(env(safe-area-inset-top), var(--rover-safe-area-inset-top, 0px)); \
            padding-right: max(env(safe-area-inset-right), var(--rover-safe-area-inset-right, 0px)); \
            padding-bottom: max(env(safe-area-inset-bottom), var(--rover-safe-area-inset-bottom, 0px)); \
            padding-left: max(env(safe-area-inset-left), var(--rover-safe-area-inset-left, 0px));">\
            content</div></body></html>
            """
        let navigation = WebViewNavigationWaiter()
        webView.navigationDelegate = navigation
        webView.loadHTMLString(html, baseURL: nil)
        try await navigation.waitForFinish()

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            AppScreensPageViewController.writeSafeAreaInsets(
                UIEdgeInsets(top: 59.5, left: 12, bottom: 34, right: 8),
                to: webView
            ) { result in
                continuation.resume(with: result.map { _ in () })
            }
        }
        let padding =
            try await webView.evaluateJavaScript(
                """
                (() => { const s = getComputedStyle(document.querySelector('[data-rover-screen]'));
                return [s.paddingTop, s.paddingRight, s.paddingBottom, s.paddingLeft].join(' '); })()
                """
            ) as? String

        XCTAssertEqual(padding, "59.5px 8px 34px 12px")
    }

    /// Polls `condition` until it holds or `timeout` passes, so a slow machine waits
    /// longer instead of failing. Returns whether it held.
    private func waitUntil(
        timeout: Swift.Duration = .seconds(5),
        _ condition: () async -> Bool
    ) async throws -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() {
                return true
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    /// How JavaScript prints a number: no trailing `.0` on whole values.
    private static func cssNumber(_ value: CGFloat) -> String {
        value == value.rounded() ? String(Int(value)) : String(Double(value))
    }

    /// Puts `host` in a key window, hidden again when the test ends.
    private func present(_ host: UIViewController) {
        let window = makeWindow()
        window.rootViewController = host
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in window.isHidden = true }
    }

    private func makeWindow() -> UIWindow {
        let frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else {
            return UIWindow(frame: frame)
        }
        let window = UIWindow(windowScene: scene)
        window.frame = frame
        return window
    }
}

@MainActor
private final class WebViewNavigationWaiter: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?
    private var finished = false

    func reset() {
        finished = false
    }

    func waitForFinish() async throws {
        guard !finished else {
            return
        }
        try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finished = true
        continuation?.resume()
        continuation = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        fail(with: error)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        fail(with: error)
    }

    private func fail(with error: Error) {
        continuation?.resume(throwing: error)
        continuation = nil
    }
}

extension AppScreensPageViewController {
    fileprivate var showsSkeletonView: Bool {
        skeleton != nil
    }

    fileprivate var skeleton: AppScreenSkeletonView? {
        view.subviews.lazy.compactMap { $0 as? AppScreenSkeletonView }.first
    }
}

/// Serves a small page after `delay`, to hold a navigation in flight.
private final class DelayedPageSchemeHandler: NSObject, WKURLSchemeHandler {
    private let delay: TimeInterval
    private var stopped: Set<ObjectIdentifier> = []

    init(delay: TimeInterval) {
        self.delay = delay
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
            guard !stopped.contains(ObjectIdentifier(urlSchemeTask)), let url = urlSchemeTask.request.url else {
                return
            }
            let body = Data("<!doctype html><html><body>second</body></html>".utf8)
            urlSchemeTask.didReceive(
                URLResponse(
                    url: url,
                    mimeType: "text/html",
                    expectedContentLength: body.count,
                    textEncodingName: "utf-8"
                )
            )
            urlSchemeTask.didReceive(body)
            urlSchemeTask.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        stopped.insert(ObjectIdentifier(urlSchemeTask))
    }
}
