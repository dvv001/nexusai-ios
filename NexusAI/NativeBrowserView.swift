// NativeBrowserView.swift
// Desire — takeover UI for the local browser (Batch C).
//
// Full-screen sheet over the chat: address bar, back/forward/reload,
// tab list + new tab, and a close button that hands control back to
// the agent (web views return to the manager's offscreen container;
// nothing is torn down). The same WKWebView instances are driven by
// `browser-use`, so agent actions appear live here and manual
// logins persist in the shared persistent data store.
//
// Programmatic UIKit only (no storyboard); layout via anchors.

import UIKit
import WebKit

final class NativeBrowserViewController: UIViewController,
                                      UITextFieldDelegate {
    private let manager: NativeBrowserManager
    private let addressField = UITextField()
    private let backButton = UIButton(type: .system)
    private let forwardButton = UIButton(type: .system)
    private let reloadButton = UIButton(type: .system)
    private let tabsButton = UIButton(type: .system)
    private let progressView = UIProgressView(progressViewStyle: .bar)
    private let webContainer = UIView()
    private var progressObservation: NSKeyValueObservation?
    private var urlObservation: NSKeyValueObservation?
    private var shownTabId: Int = 0

    init(manager: NativeBrowserManager) {
        self.manager = manager
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unused") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let closeButton = UIButton(type: .system)
        closeButton.setTitle("完成", for: .normal)
        closeButton.titleLabel?.font = .boldSystemFont(ofSize: 16)
        closeButton.addTarget(self, action: #selector(closeTapped),
                              for: .touchUpInside)

        backButton.setImage(UIImage(systemName: "chevron.left"),
                            for: .normal)
        backButton.addTarget(self, action: #selector(backTapped),
                             for: .touchUpInside)
        forwardButton.setImage(UIImage(systemName: "chevron.right"),
                               for: .normal)
        forwardButton.addTarget(self, action: #selector(forwardTapped),
                                for: .touchUpInside)
        reloadButton.setImage(UIImage(systemName: "arrow.clockwise"),
                              for: .normal)
        reloadButton.addTarget(self, action: #selector(reloadTapped),
                               for: .touchUpInside)
        tabsButton.setImage(UIImage(systemName: "square.on.square"),
                            for: .normal)
        tabsButton.addTarget(self, action: #selector(tabsTapped),
                             for: .touchUpInside)

        addressField.placeholder = "输入网址或搜索"
        addressField.borderStyle = .roundedRect
        addressField.keyboardType = .webSearch
        addressField.autocapitalizationType = .none
        addressField.autocorrectionType = .no
        addressField.returnKeyType = .go
        addressField.delegate = self
        addressField.font = .systemFont(ofSize: 14)

        let bar = UIStackView(arrangedSubviews: [
            closeButton, backButton, forwardButton, addressField,
            reloadButton, tabsButton,
        ])
        bar.axis = .horizontal
        bar.spacing = 10
        bar.alignment = .center
        bar.translatesAutoresizingMaskIntoConstraints = false

        progressView.translatesAutoresizingMaskIntoConstraints = false
        webContainer.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(bar)
        view.addSubview(progressView)
        view.addSubview(webContainer)
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: guide.topAnchor,
                                     constant: 6),
            bar.leadingAnchor.constraint(equalTo: guide.leadingAnchor,
                                         constant: 12),
            bar.trailingAnchor.constraint(equalTo: guide.trailingAnchor,
                                          constant: -12),
            bar.heightAnchor.constraint(equalToConstant: 40),
            progressView.topAnchor.constraint(equalTo: bar.bottomAnchor,
                                              constant: 4),
            progressView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            progressView.trailingAnchor.constraint(
                equalTo: view.trailingAnchor),
            webContainer.topAnchor.constraint(
                equalTo: progressView.bottomAnchor),
            webContainer.leadingAnchor.constraint(
                equalTo: view.leadingAnchor),
            webContainer.trailingAnchor.constraint(
                equalTo: view.trailingAnchor),
            webContainer.bottomAnchor.constraint(
                equalTo: guide.bottomAnchor),
        ])

        NotificationCenter.default.addObserver(
            self, selector: #selector(stateChanged),
            name: .nexusBrowserStateChanged, object: nil)
        refresh()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Only on real dismissal (not when the tab sheet covers us):
        // hand every web view back to the offscreen container so the
        // agent keeps driving the same tabs headlessly.
        guard isBeingDismissed else { return }
        for tab in manager.tabs {
            manager.attachOffscreen(tab)
        }
        if manager.presentedController === self {
            manager.presentedController = nil
        }
    }

    @objc private func stateChanged() { refresh() }

    /// Sync chrome + hosted web view with manager state. Safe to
    /// call from any main-queue context; no-ops before view load.
    func refresh() {
        guard isViewLoaded, !isBeingDismissed else { return }
        let tab = manager.ensureTab()
        if shownTabId != tab.id
            || tab.webView.superview !== webContainer {
            shownTabId = tab.id
            for sub in webContainer.subviews {
                sub.removeFromSuperview()
            }
            tab.webView.translatesAutoresizingMaskIntoConstraints = false
            webContainer.addSubview(tab.webView)
            NSLayoutConstraint.activate([
                tab.webView.topAnchor.constraint(
                    equalTo: webContainer.topAnchor),
                tab.webView.leadingAnchor.constraint(
                    equalTo: webContainer.leadingAnchor),
                tab.webView.trailingAnchor.constraint(
                    equalTo: webContainer.trailingAnchor),
                tab.webView.bottomAnchor.constraint(
                    equalTo: webContainer.bottomAnchor),
            ])
            progressObservation = tab.webView.observe(
                \.estimatedProgress, options: [.initial, .new]
            ) { [weak self] webView, _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    let p = Float(webView.estimatedProgress)
                    self.progressView.progress = p
                    self.progressView.isHidden = p <= 0 || p >= 1
                }
            }
            urlObservation = tab.webView.observe(
                \.url, options: [.initial, .new]
            ) { [weak self] webView, _ in
                DispatchQueue.main.async {
                    guard let self, !self.addressField.isFirstResponder
                    else { return }
                    self.addressField.text =
                        webView.url?.absoluteString ?? ""
                    self.backButton.isEnabled = webView.canGoBack
                    self.forwardButton.isEnabled = webView.canGoForward
                }
            }
        }
        backButton.isEnabled = tab.webView.canGoBack
        forwardButton.isEnabled = tab.webView.canGoForward
        if !addressField.isFirstResponder {
            addressField.text = tab.webView.url?.absoluteString ?? ""
        }
        tabsButton.setTitle(" \(manager.tabs.count)", for: .normal)
    }

    // MARK: - Actions

    @objc private func closeTapped() {
        manager.dismiss()
    }

    @objc private func backTapped() {
        manager.activeTab?.webView.goBack()
    }

    @objc private func forwardTapped() {
        manager.activeTab?.webView.goForward()
    }

    @objc private func reloadTapped() {
        let tab = manager.ensureTab()
        if tab.webView.isLoading {
            tab.webView.stopLoading()
        } else {
            tab.webView.reload()
        }
    }

    @objc private func tabsTapped() {
        let sheet = UIAlertController(title: "标签页",
                                      message: nil,
                                      preferredStyle: .actionSheet)
        for tab in manager.tabs {
            let mark = tab.id == manager.activeTabId ? "● " : ""
            let title = tab.title.isEmpty ? tab.urlString : tab.title
            sheet.addAction(UIAlertAction(
                title: "\(mark)\(title)", style: .default
            ) { [weak self] _ in
                guard let self else { return }
                _ = self.manager.switchTab(id: tab.id)
                self.refresh()
            })
        }
        sheet.addAction(UIAlertAction(
            title: "新建标签页", style: .default
        ) { [weak self] _ in
            guard let self else { return }
            if self.manager.newTab(url: nil) == nil {
                self.showMessage(
                    "标签页已达上限（\(NativeBrowserManager.maxTabs) 个），"
                    + "先关闭一个再新建。")
            }
            self.refresh()
        })
        sheet.addAction(UIAlertAction(
            title: "关闭当前标签页", style: .destructive
        ) { [weak self] _ in
            guard let self else { return }
            _ = self.manager.closeTab(id: nil)
            _ = self.manager.ensureTab()
            self.refresh()
        })
        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = tabsButton
            pop.sourceRect = tabsButton.bounds
        }
        present(sheet, animated: true)
    }

    private func showMessage(_ message: String) {
        let alert = UIAlertController(title: nil, message: message,
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        present(alert, animated: true)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        guard let raw = textField.text?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty else { return true }
        let url: URL
        if raw.contains("://") || raw.hasPrefix("about:") {
            guard let parsed = URL(string: raw) else { return true }
            url = parsed
        } else if raw.contains(".") && !raw.contains(" ") {
            guard let parsed = URL(string: "https://" + raw)
            else { return true }
            url = parsed
        } else {
            let query = raw.addingPercentEncoding(
                withAllowedCharacters: .urlQueryAllowed) ?? raw
            guard let parsed = URL(
                string: "https://www.bing.com/search?q=" + query)
            else { return true }
            url = parsed
        }
        manager.ensureTab().webView.load(URLRequest(url: url))
        return true
    }
}
