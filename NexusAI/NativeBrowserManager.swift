// NativeBrowserManager.swift
// Desire — local multi-tab WKWebView browser (Batch C).
//
// This is the on-device browser behind `browser-use`: real
// WKWebView tabs the agent drives directly and the user can take
// over at any time via NativeBrowserViewController. It complements (does
// not replace) the existing Kitesurf/Cloudflare remote browsing.
//
// Design:
// - All state is main-queue confined. The direct handler blocks its
//   tool thread and hops here; every wait is bounded by the caller.
// - Tabs cap at 5 (jetsam guard: model + WebContent processes share
//   the iPhone 12's 4 GB). Opening a 6th tab fails honestly.
// - WKWebsiteDataStore.default() is persistent: cookies/localStorage
//   survive app restarts, so a site the user logs into by hand stays
//   logged in for the agent. That is the Minis behaviour and the
//   point of a local browser; `get_cookies`/`set_cookies` operate on
//   the same store.
// - WebViews live in an offscreen container attached to the key
//   window (alpha 0, interaction off) when the browser UI is not
//   presented, so JS timers, layout and takeSnapshot keep working
//   while the agent drives headlessly. Presenting moves the active
//   tab's web view into the takeover UI; dismissing moves it back.
//
// Original code; CLI conventions mirror Open Minis. No Minis source
// is reproduced.

import Foundation
import UIKit
import WebKit

extension Notification.Name {
    static let nexusBrowserStateChanged =
        Notification.Name("nexus.browser.stateChanged")
}

final class NativeBrowserTab: NSObject, WKNavigationDelegate, WKUIDelegate {
    let id: Int
    let webView: WKWebView
    /// Fired once when the in-flight navigation finishes or fails.
    var navigationWaiters: [(Result<Void, Error>) -> Void] = []
    var isLoadingPage = false
    var lastError: String?

    init(id: Int, configuration: WKWebViewConfiguration) {
        self.id = id
        self.webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
    }

    var title: String { webView.title ?? "" }
    var urlString: String { webView.url?.absoluteString ?? "about:blank" }

    func finishNavigation(_ result: Result<Void, Error>) {
        isLoadingPage = false
        let waiters = navigationWaiters
        navigationWaiters = []
        waiters.forEach { $0(result) }
        NotificationCenter.default.post(
            name: .nexusBrowserStateChanged, object: nil)
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView,
                 didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoadingPage = true
        NotificationCenter.default.post(
            name: .nexusBrowserStateChanged, object: nil)
    }

    func webView(_ webView: WKWebView,
                 didFinish navigation: WKNavigation!) {
        lastError = nil
        finishNavigation(.success(()))
    }

    func webView(_ webView: WKWebView,
                 didFail navigation: WKNavigation!,
                 withError error: Error) {
        lastError = error.localizedDescription
        finishNavigation(.failure(error))
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        // A cancelled provisional load (user/agent navigated again)
        // is not a failure of the newest navigation; only surface
        // real errors, and only if someone is waiting on this load.
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
            return
        }
        lastError = error.localizedDescription
        finishNavigation(.failure(error))
    }

    // MARK: WKUIDelegate

    /// target=_blank / window.open: route into a new tab when the cap
    /// allows, else load in place. Returning nil after handling is
    /// the documented pattern.
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            NativeBrowserManager.shared.openInNewTabOrCurrent(url: url)
        }
        return nil
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        // Agent-driven pages must never wedge on a modal alert.
        lastError = "页面弹窗（已自动关闭）: \(message)"
        completionHandler()
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        completionHandler(false)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        completionHandler(nil)
    }
}

final class NativeBrowserManager {
    static let shared = NativeBrowserManager()
    static let maxTabs = 5

    private(set) var tabs: [NativeBrowserTab] = []
    private(set) var activeTabId: Int = 0
    private var nextTabId = 1
    /// Viewport override (set_viewport); nil = device size.
    private var viewportOverride: CGSize?
    /// Offscreen host keeping web views in a window hierarchy.
    private let offscreenContainer = UIView()
    weak var presentedController: NativeBrowserViewController?

    private init() {
        offscreenContainer.alpha = 0
        offscreenContainer.isUserInteractionEnabled = false
        offscreenContainer.backgroundColor = .clear
    }

    // MARK: - Tab lifecycle (main queue only)

    var activeTab: NativeBrowserTab? {
        tabs.first { $0.id == activeTabId } ?? tabs.first
    }

    func tab(id: Int?) -> NativeBrowserTab? {
        guard let id else { return activeTab }
        return tabs.first { $0.id == id }
    }

    /// Create a tab (respecting the cap) and make it active.
    /// Returns nil when the cap is hit — caller reports honestly.
    @discardableResult
    func newTab(url: URL?) -> NativeBrowserTab? {
        guard tabs.count < Self.maxTabs else { return nil }
        let config = WKWebViewConfiguration()
        // Persistent store: logins survive restarts (see header).
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = [.all]
        let tab = NativeBrowserTab(id: nextTabId, configuration: config)
        nextTabId += 1
        tabs.append(tab)
        activeTabId = tab.id
        attachOffscreen(tab)
        if let url {
            tab.webView.load(URLRequest(url: url))
        }
        notify()
        return tab
    }

    /// Ensure at least one tab exists; returns it.
    func ensureTab() -> NativeBrowserTab {
        if let tab = activeTab { return tab }
        // tabs empty => cap cannot be hit.
        return newTab(url: nil)!
    }

    @discardableResult
    func closeTab(id: Int?) -> Bool {
        guard let tab = tab(id: id) else { return false }
        tab.webView.stopLoading()
        tab.webView.removeFromSuperview()
        tab.finishNavigation(.failure(NSError(
            domain: "nexus.browser", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "标签页已关闭"])))
        tabs.removeAll { $0.id == tab.id }
        if activeTabId == tab.id {
            activeTabId = tabs.last?.id ?? 0
        }
        notify()
        return true
    }

    @discardableResult
    func switchTab(id: Int) -> Bool {
        guard tabs.contains(where: { $0.id == id }) else { return false }
        activeTabId = id
        notify()
        return true
    }

    func openInNewTabOrCurrent(url: URL) {
        if newTab(url: url) == nil {
            activeTab?.webView.load(URLRequest(url: url))
        }
        presentedController?.refresh()
    }

    // MARK: - Layout / presentation plumbing

    private func deviceViewport() -> CGSize {
        if let viewportOverride { return viewportOverride }
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first
        return window?.bounds.size ?? CGSize(width: 390, height: 844)
    }

    func setViewportOverride(_ size: CGSize?) {
        viewportOverride = size
        for tab in tabs where tab.webView.superview === offscreenContainer {
            tab.webView.frame = CGRect(origin: .zero, size: deviceViewport())
        }
        notify()
    }

    var currentViewport: CGSize { deviceViewport() }

    /// Park a tab's web view in the offscreen container (headless
    /// driving + snapshots keep working; nothing is visible).
    func attachOffscreen(_ tab: NativeBrowserTab) {
        ensureContainerInWindow()
        if tab.webView.superview !== offscreenContainer {
            tab.webView.removeFromSuperview()
            offscreenContainer.addSubview(tab.webView)
        }
        tab.webView.frame = CGRect(origin: .zero, size: deviceViewport())
        tab.webView.autoresizingMask = []
    }

    private func ensureContainerInWindow() {
        guard offscreenContainer.superview == nil else { return }
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        guard let window = scenes.flatMap(\.windows)
            .first(where: \.isKeyWindow) ?? scenes.flatMap(\.windows).first
        else { return }
        offscreenContainer.frame = window.bounds
        window.addSubview(offscreenContainer)
        window.sendSubviewToBack(offscreenContainer)
    }

    /// Present the takeover UI (user can browse/log in by hand;
    /// agent actions keep reflecting live in the same web views).
    func present() -> Bool {
        if presentedController != nil { return true }
        _ = ensureTab()
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        guard let presenter = top else { return false }
        let controller = NativeBrowserViewController(manager: self)
        controller.modalPresentationStyle = .fullScreen
        presentedController = controller
        presenter.present(controller, animated: true)
        return true
    }

    func dismiss() {
        presentedController?.dismiss(animated: true)
        presentedController = nil
        // Web views return to the offscreen container in the
        // controller's viewWillDisappear.
    }

    var isPresented: Bool { presentedController != nil }

    func notify() {
        NotificationCenter.default.post(
            name: .nexusBrowserStateChanged, object: nil)
        presentedController?.refresh()
    }

    // MARK: - Snapshots of state for JSON output

    func tabInfo(_ tab: NativeBrowserTab) -> [String: Any] {
        [
            "tab_id": tab.id,
            "title": tab.title,
            "url": tab.urlString,
            "active": tab.id == activeTabId,
            "loading": tab.isLoadingPage,
            "can_go_back": tab.webView.canGoBack,
            "can_go_forward": tab.webView.canGoForward,
        ]
    }

    func stateInfo() -> [String: Any] {
        [
            "tabs": tabs.map { tabInfo($0) },
            "active_tab_id": activeTab?.id ?? 0,
            "tab_count": tabs.count,
            "max_tabs": Self.maxTabs,
            "presented": isPresented,
            "viewport": [
                "width": Int(deviceViewport().width),
                "height": Int(deviceViewport().height),
            ],
        ]
    }
}
