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

/// Thin chrome-only view controller that hosts a prepared web view behind a
/// native placeholder until the runtime reports that content has painted.
///
/// The placeholder starts as the plain screen background — matching how native
/// screens push with real chrome and let content arrive — and only escalates to
/// the skeleton shimmer if content isn't ready within a grace period, so fast
/// loads never flash a loading state.
///
/// The web view is optional: a host vended without one renders only the skeleton
/// (used before a session's web view is attached); a host with a web view drives
/// `reveal()` once the runtime reports content has painted.
///
/// The host writes its safe area insets into the page's `--rover-safe-area-inset-*`
/// properties, and the placeholder stays opaque until the page has painted a frame
/// with them, so content never appears unpadded and then drops into place.
@MainActor
final class AppScreensPageViewController: UIViewController {
    /// How long a screen may show plain background before the skeleton shimmer
    /// appears. Warm pushes hydrate in tens of milliseconds and never reach it;
    /// only genuinely slow (cold / first-ever) loads do.
    private static let skeletonGraceInterval: TimeInterval = 0.3

    private let webView: WKWebView?
    private let screenBackground: UIColor
    /// A re-hydrated template web view already shows real (previous) content that
    /// the next hydrate morphs in place, so it skips the skeleton entirely.
    private let showsSkeleton: Bool

    private lazy var skeletonView = AppScreenSkeletonView(placeholderBackground: screenBackground)
    private var skeletonGraceWorkItem: DispatchWorkItem?

    private var didReveal = false
    /// `reveal()` arrived before the view was in a window, where the page cannot paint.
    private var revealsWhenInWindow = false
    /// The skeleton is up and waiting for the page to paint with its insets.
    private var awaitsPaint = false
    /// Bumped by each reveal attempt and each navigation start, so a wait or timeout
    /// started for a replaced document can no longer finish the reveal.
    private var paintAttempt = 0
    private var revealTimeoutWorkItem: DispatchWorkItem?
    private var loadingObservation: NSKeyValueObservation?
    /// The longest `reveal()` waits for the page to paint before fading anyway.
    var revealPaintTimeout: TimeInterval = 3
    private var failureView: UIView?

    /// Invoked every time this screen becomes visible (its `viewDidAppear`). The
    /// navigator uses it to emit the screen's "App Screen Viewed" analytics event —
    /// so a pop back to an already-loaded screen counts as a view, and a prewarmed
    /// session (which has no view controller at all) never counts as one — and to
    /// fire a *deferred* recovery: when an occluded (on-stack
    /// but not top) session's WebContent process dies, its runtime cannot boot
    /// off-screen, so recovery is postponed and run here, once the screen is on top
    /// again. Fires on the initial appear too; the recovery half no-ops unless the
    /// session is flagged for it.
    var onBecameVisible: (() -> Void)?

    /// Whether this host is currently on-screen: set `true` in `viewDidAppear`
    /// and `false` in `viewDidDisappear`. Path-independent — unlike checking
    /// `navigationController?.topViewController`, it stays correct even without
    /// an owning `UINavigationController` in the hierarchy.
    package var isVisible = false

    init(
        webView: WKWebView?,
        screenBackground: UIColor,
        showsSkeleton: Bool = true
    ) {
        self.webView = webView
        self.screenBackground = screenBackground
        self.showsSkeleton = showsSkeleton
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        // Backgrounds are set before anything loads so there is no white flash
        // before the content paints.
        view.backgroundColor = screenBackground

        // No `UINavigationBarAppearance` is pinned: the system default bar over
        // full-bleed content renders the back/close buttons as floating liquid-glass
        // capsules on iOS 26, and lets content scroll under a transparent bar.

        if let webView {
            webView.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(webView)
            // The web view is pinned to the raw view edges (not the safe-area guide)
            // so content is edge-to-edge under the bar and status/home-indicator
            // insets. Pages own their safe-area padding via `env(safe-area-inset-*)`
            // with `viewport-fit=cover` per the document contract, so the native
            // chrome must not add its own top inset.
            NSLayoutConstraint.activate([
                webView.topAnchor.constraint(equalTo: view.topAnchor),
                webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                webView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
            ])
            // A new document (a recovery, or a reload after a template-hash mismatch)
            // starts without the inset properties.
            loadingObservation = webView.observe(\.isLoading) { [weak self] webView, _ in
                let isLoading = webView.isLoading
                MainActor.assumeIsolated {
                    if isLoading {
                        self?.navigationStartedLoading()
                    } else {
                        self?.navigationStoppedLoading()
                    }
                }
            }
        }

        guard showsSkeleton else {
            return
        }

        skeletonView.translatesAutoresizingMaskIntoConstraints = false
        // Opaque from the start, so frames the page paints before it has its insets
        // are never seen; only the shimmer waits for the grace period.
        skeletonView.showsShimmer = false
        view.addSubview(skeletonView)
        NSLayoutConstraint.activate([
            skeletonView.topAnchor.constraint(equalTo: view.topAnchor),
            skeletonView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            skeletonView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            skeletonView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        scheduleSkeletonGrace()
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        guard revealsWhenInWindow else {
            return
        }
        revealsWhenInWindow = false
        reveal()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isVisible = true
        // Fires on the initial push and on every re-appear (e.g. popping back to
        // this screen). The navigator only acts on it when this session was flagged
        // for a deferred recovery while occluded.
        onBecameVisible?()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        isVisible = false
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        pushSafeAreaInsets()
    }

    /// WebKit hands the page `env(safe-area-inset-*)` only after its first layout. The
    /// `{% screen %}` root pads with `max(env(safe-area-inset-*),
    /// var(--rover-safe-area-inset-*, 0px))`, so writing the native insets into those
    /// properties puts the content in place before the first revealed paint.
    private func pushSafeAreaInsets() {
        guard let webView, isViewLoaded else {
            return
        }
        Self.writeSafeAreaInsets(view.safeAreaInsets, to: webView)
    }

    private static let safeAreaInsetsScript = """
        for (const [edge, value] of Object.entries(insets)) {
            document.documentElement.style.setProperty(`--rover-safe-area-inset-${edge}`, `${value}px`);
        }
        """

    /// Two frames, because the first callback runs before the frame it belongs to paints.
    private static let nextPaintScript =
        "await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)));"

    /// With `thenAwaitPaint`, `completion` runs once a frame with the insets has painted.
    static func writeSafeAreaInsets(
        _ insets: UIEdgeInsets,
        to webView: WKWebView,
        thenAwaitPaint: Bool = false,
        completion: (@MainActor @Sendable (Result<Any, Error>) -> Void)? = nil
    ) {
        let edges: [String: Double] = [
            "top": insets.top, "right": insets.right, "bottom": insets.bottom, "left": insets.left
        ]
        webView.callAsyncJavaScript(
            thenAwaitPaint ? safeAreaInsetsScript + "\n" + nextPaintScript : safeAreaInsetsScript,
            arguments: ["insets": edges],
            in: nil,
            in: .defaultClient,
            completionHandler: completion
        )
    }

    /// Fades the skeleton shimmer in after the grace period, unless the skeleton has
    /// started to fade (`fadeOutSkeleton()` cancels it). A reveal can wait seconds for
    /// the page to paint, and without the shimmer that wait is a blank background.
    private func scheduleSkeletonGrace() {
        skeletonGraceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else {
                return
            }
            UIView.animate(withDuration: 0.15) { self.skeletonView.showsShimmer = true }
        }
        skeletonGraceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.skeletonGraceInterval, execute: work)
    }

    /// Crossfades the placeholder away, revealing the rendered content. Idempotent.
    ///
    /// The runtime reports `loaded` before WebKit has painted the page with its insets,
    /// and the morph that follows can stall painting for over a second, so fading at
    /// once uncovers a stale frame. The fade waits until a frame with the insets has
    /// painted, with `revealPaintTimeout` for a page that never paints. A page in no
    /// window cannot paint, so the reveal waits for the view to join one.
    func reveal() {
        guard showsSkeleton, !didReveal else {
            return
        }
        guard isViewLoaded, view.window != nil else {
            revealsWhenInWindow = true
            return
        }
        didReveal = true
        awaitPaintThenFade()
    }

    /// A new document starts its own attempt, so the old one's wait or timeout cannot
    /// reveal it, and its own timeout bounds the load: `isLoading` stays true until
    /// every subresource has arrived.
    private func navigationStartedLoading() {
        guard awaitsPaint else {
            return
        }
        startPaintAttempt()
    }

    private func navigationStoppedLoading() {
        guard awaitsPaint, let webView else {
            pushSafeAreaInsets()
            return
        }
        awaitPaint(attempt: paintAttempt, in: webView)
    }

    private func awaitPaintThenFade() {
        guard let webView else {
            fadeOutSkeleton()
            return
        }
        awaitsPaint = true
        awaitPaint(attempt: startPaintAttempt(), in: webView)
    }

    /// Supersedes any earlier attempt and arms this one's timeout.
    @discardableResult
    private func startPaintAttempt() -> Int {
        paintAttempt += 1
        let attempt = paintAttempt
        revealTimeoutWorkItem?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            self?.finishReveal(attempt: attempt)
        }
        revealTimeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + revealPaintTimeout, execute: timeout)
        return attempt
    }

    private func awaitPaint(attempt: Int, in webView: WKWebView) {
        Self.writeSafeAreaInsets(view.safeAreaInsets, to: webView, thenAwaitPaint: true) { [weak self] result in
            // A failed script, as when the web content process dies, is left to the
            // timeout, which still fades the placeholder.
            guard case .success = result else {
                return
            }
            self?.finishReveal(attempt: attempt)
        }
    }

    private func finishReveal(attempt: Int) {
        guard awaitsPaint, attempt == paintAttempt else {
            return
        }
        awaitsPaint = false
        revealTimeoutWorkItem?.cancel()
        revealTimeoutWorkItem = nil
        fadeOutSkeleton()
    }

    private func fadeOutSkeleton() {
        skeletonGraceWorkItem?.cancel()
        skeletonGraceWorkItem = nil
        UIView.animate(
            withDuration: 0.12,
            animations: { self.skeletonView.alpha = 0 },
            completion: { _ in self.skeletonView.removeFromSuperview() }
        )
    }

    /// Covers the screen with a minimal error state and a Retry button, so a
    /// failed fetch never presents as an infinite skeleton shimmer. Retry
    /// dismisses the error state (the skeleton resumes underneath) and invokes
    /// the handler.
    func showLoadFailure(onRetry: @escaping () -> Void) {
        loadViewIfNeeded()
        failureView?.removeFromSuperview()

        let label = UILabel()
        label.text = NSLocalizedString(
            "Couldn't load this screen.",
            comment: "Rover App Screens load failure message"
        )
        label.textColor = screenBackground.contrastingForeground.withAlphaComponent(0.7)
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.textAlignment = .center

        var retryConfiguration = UIButton.Configuration.gray()
        retryConfiguration.title = NSLocalizedString(
            "Retry",
            comment: "Rover App Screens retry button title"
        )
        retryConfiguration.cornerStyle = .capsule
        let retry = UIButton(
            configuration: retryConfiguration,
            primaryAction: UIAction { [weak self] _ in
                self?.dismissLoadFailure()
                onRetry()
            }
        )

        let stack = UIStackView(arrangedSubviews: [label, retry])
        stack.axis = .vertical
        stack.spacing = 12
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = UIView()
        container.backgroundColor = screenBackground
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        view.addSubview(container)

        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: view.topAnchor),
            container.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])
        failureView = container
    }

    private func dismissLoadFailure() {
        failureView?.removeFromSuperview()
        failureView = nil
        // The retry restarts a load, so re-arm the placeholder grace period.
        if showsSkeleton, !didReveal {
            scheduleSkeletonGrace()
        }
    }
}

extension UIColor {
    /// Black or white, whichever contrasts with this color — placeholder chrome
    /// (skeleton blocks, error text) must read on both light and dark screen
    /// backgrounds.
    var contrastingForeground: UIColor {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        let luminance = 0.299 * red + 0.587 * green + 0.114 * blue
        return luminance > 0.5 ? .black : .white
    }
}

/// A lightweight shimmering placeholder shown while a screen loads and hydrates.
final class AppScreenSkeletonView: UIView {
    private let gradientLayer = CAGradientLayer()
    private let shimmerView = UIView()
    private var blocks: [UIView] = []
    private let blockColor: UIColor

    /// The blocks and their shimmer, which fade on their own so the background
    /// stays opaque. Set it inside `UIView.animate` to fade.
    var showsShimmer: Bool {
        get { shimmerView.alpha > 0 }
        set { shimmerView.alpha = newValue ? 1 : 0 }
    }

    init(placeholderBackground: UIColor) {
        blockColor = placeholderBackground.contrastingForeground
        super.init(frame: .zero)
        backgroundColor = placeholderBackground
        shimmerView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(shimmerView)
        NSLayoutConstraint.activate([
            shimmerView.topAnchor.constraint(equalTo: topAnchor),
            shimmerView.bottomAnchor.constraint(equalTo: bottomAnchor),
            shimmerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            shimmerView.trailingAnchor.constraint(equalTo: trailingAnchor)
        ])
        buildPlaceholderBlocks()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        gradientLayer.frame = shimmerView.bounds
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            startShimmer()
        } else {
            gradientLayer.removeAllAnimations()
        }
    }

    private func buildPlaceholderBlocks() {
        // A header block plus a stack of row-shaped blocks approximating the list layout.
        let header = makeBlock(cornerRadius: 12)
        shimmerView.addSubview(header)
        header.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 24),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            header.widthAnchor.constraint(equalToConstant: 180),
            header.heightAnchor.constraint(equalToConstant: 34)
        ])
        blocks.append(header)

        var previous: UIView = header
        for _ in 0..<6 {
            let row = makeBlock(cornerRadius: 16)
            shimmerView.addSubview(row)
            row.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                row.topAnchor.constraint(equalTo: previous.bottomAnchor, constant: 16),
                row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
                row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
                row.heightAnchor.constraint(equalToConstant: 64)
            ])
            blocks.append(row)
            previous = row
        }

        gradientLayer.colors = [
            blockColor.withAlphaComponent(0.0).cgColor,
            blockColor.withAlphaComponent(0.08).cgColor,
            blockColor.withAlphaComponent(0.0).cgColor
        ]
        gradientLayer.startPoint = CGPoint(x: 0, y: 0.5)
        gradientLayer.endPoint = CGPoint(x: 1, y: 0.5)
        shimmerView.layer.addSublayer(gradientLayer)
    }

    private func makeBlock(cornerRadius: CGFloat) -> UIView {
        let block = UIView()
        block.backgroundColor = blockColor.withAlphaComponent(0.08)
        block.layer.cornerRadius = cornerRadius
        return block
    }

    private func startShimmer() {
        gradientLayer.removeAllAnimations()
        let animation = CABasicAnimation(keyPath: "locations")
        animation.fromValue = [-1.0, -0.5, 0.0]
        animation.toValue = [1.0, 1.5, 2.0]
        animation.duration = 1.4
        animation.repeatCount = .infinity
        gradientLayer.add(animation, forKey: "shimmer")
    }
}
