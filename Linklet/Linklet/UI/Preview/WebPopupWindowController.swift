import AppKit
import Combine
import WebKit
import SwiftUI

/// WebKit must create the child with its supplied configuration to preserve opener,
/// cookies, POST requests and window.close(). Never load the request a second time.
@MainActor
final class WebPopupWindowController: NSWindowController, NSWindowDelegate {
    let session: PreviewSession
    let webView: WKWebView
    let coordinator: WebPreview.Coordinator
    private var observations = Set<AnyCancellable>()
    private var geometry: WebsiteWindowGeometry!
    private var defaultFrame: NSRect = .zero
    private var showedBeforeResponse = false
    private(set) var isWaitingForFirstPage = false
    private let openerURL: URL?
    let openerID: UUID

    init(configuration: WKWebViewConfiguration, parent: PreviewSession, features: WKWindowFeatures, model: AppModel? = nil) {
        openerURL = parent.currentURL
        openerID = parent.windowID
        session = PreviewSession(adBlockService: parent.adBlockService, siteData: parent.siteData,
                                 windowRegistry: parent.windowRegistry, translationPreferences: parent.pageTranslation.preferences)
        if let model {
            session.onContinueInBrowser = { [weak model, weak session] in
                guard let model, let session, let target = model.preferredTarget else { return }
                model.openOriginalURL(in: target, session: session)
            }
        } else {
            session.onContinueInBrowser = parent.onContinueInBrowser
        }
        session.makePopup = parent.makePopup
        session.siteIconSettings = parent.siteIconSettings
        session.history = parent.history
        webView = PreviewWebView(frame: .zero, configuration: configuration)
        coordinator = WebPreview.Coordinator(session: session)
        let panel = PreviewWindow(contentRect: NSRect(origin: .zero, size: PreviewWindowAppearance.initialContentSize),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.previewSession = session
        PreviewWindowAppearance.apply(to: panel)
        panel.level = parent.webView?.window?.level ?? .normal
        panel.hidesOnDeactivate = parent.webView?.window?.hidesOnDeactivate ?? false
        super.init(window: panel)
        panel.delegate = self
        geometry = WebsiteWindowGeometry(window: panel, service: model?.windowGeometry ?? WindowGeometryService(),
                                         registry: session.windowRegistry)
        session.onWindowDocumentFinished = { [weak self] url in
            // A completed redirect document may instead be an engine error page.
            self?.showPreparedWindow(for: url, allowsRedirectDocument: true)
        }
        session.onWindowURLResolved = { [weak self] url in self?.showPreparedWindow(for: url) }
        session.onWindowURLCommitted = { [weak self] url in
            guard let self else { return }
            self.geometry.committed(url)
            // Also covers documents restored without a navigation response.
            if URLPolicy.canPreview(url) {
                self.showedBeforeResponse = false
                self.showPreparedWindow(for: url)
            }
        }
        session.$pageFailure.compactMap { $0 }.sink { [weak self] failure in
            // Published emits before assignment; let the failure UI update first.
            DispatchQueue.main.async {
                guard let self, self.session.pageFailure == failure else { return }
                self.showedBeforeResponse = false
                self.showPreparedWindow(for: failure.url, allowsRedirectDocument: true)
            }
        }.store(in: &observations)
        coordinator.onWebViewClose = { [weak self] in self?.close() }
        coordinator.onNavigationBecameDownload = { [weak self] in
            guard let self, self.showedBeforeResponse, self.session.lastCommittedURL == nil else { return }
            self.close()
        }
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        session.adoptPopup(webView, from: parent)
        coordinator.startObserving(webView)

        if let model {
            let host = NSHostingController(rootView: PreviewRootView(model: model, session: session, existingWebView: webView))
            host.sizingOptions = []
            panel.contentViewController = host
        } else {
            let host = NSHostingController(rootView: PreviewPageView(session: session, existingWebView: webView))
            host.sizingOptions = []
            panel.contentViewController = host
        }
        panel.contentViewController?.view.setAccessibilityIdentifier("Linklet.PreviewChrome")
        Publishers.CombineLatest(session.$pageTitle, session.$currentURL)
            .map { title, url in title.isEmpty ? (url?.host ?? L("Website window")) : title }
            .removeDuplicates()
            .sink { [weak panel] title in panel?.title = title }.store(in: &observations)
        // Assigning the hosting controller can shrink an initially empty WebView.
        // AppKit owns the size, just as in PreviewWindowController.prepare().
        panel.setContentSize(PreviewWindowAppearance.initialContentSize)
        // An AppKit child window moves and orders with its parent. OAuth needs
        // only WebKit's opener/configuration, not a native window attachment.
        let openerWindow = parent.webView?.window
        PreviewWindowAppearance.place(panel, on: openerWindow?.screen ?? PreviewWindowAppearance.screenAtPointer,
                                      after: openerWindow.map(PreviewWindowAppearance.placementFrame))
        defaultFrame = panel.frame
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func present(initialURL: URL? = nil, opensDirectLink: Bool = false) {
        guard let window, session.isActive else { return }
        // Seed a familiar direct link immediately, while the window is hidden.
        // The response below can still resolve it to a different final host.
        let restored = geometry.begin(at: initialURL)
        if !restored { window.setFrame(defaultFrame, display: false) }
        isWaitingForFirstPage = true
        session.windowRegistry.register(window, session: session, parentID: openerID, geometry: geometry)
        if restored, let destination = initialURL.flatMap({ WindowGeometryService.searchResultDestination(in: $0, from: openerURL) }) {
            // A familiar search result is explicit in the link. Show its saved
            // frame without a network wait, keeping the actual request untouched.
            showedBeforeResponse = true
            showPreparedWindow(for: destination)
        } else if opensDirectLink, let initialURL, URLPolicy.canPreview(initialURL),
                  !WindowGeometryService.isSearchRedirect(initialURL) {
            // WebKit starts the original request after the UI delegate returns.
            showedBeforeResponse = true
            showPreparedWindow(for: initialURL)
        } else if let url = session.lastCommittedURL, URLPolicy.canPreview(url) { showPreparedWindow(for: url) }
        else if let failure = session.pageFailure { showPreparedWindow(for: failure.url) }
    }

    private func showPreparedWindow(for url: URL?, allowsRedirectDocument: Bool = false) {
        guard isWaitingForFirstPage, session.isActive, let window = window as? PreviewWindow else { return }
        if !allowsRedirectDocument, let url, WindowGeometryService.isSearchRedirect(url) { return }
        // Choose the destination frame before ordering the native window.
        let restored = geometry.begin(at: url)
        if !restored { window.setFrame(defaultFrame, display: false) }
        geometry.placeForPresentation(restored: restored)
        isWaitingForFirstPage = false
        window.contentView?.layoutSubtreeIfNeeded()
        window.prepareWebContentForFocus()
        window.showOpening()
    }

    func windowDidMove(_ notification: Notification) { geometry.save() }
    func windowDidResize(_ notification: Notification) { geometry.save() }
    func windowWillStartLiveResize(_ notification: Notification) {
        (window as? PreviewWindow)?.finishOpening()
    }
    func windowWillMove(_ notification: Notification) {
        (window as? PreviewWindow)?.finishOpening()
    }

    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? PreviewWindow else { return }
        isWaitingForFirstPage = false
        panel.finishOpening()
        geometry.save()
        session.windowRegistry.unregister(session.windowID)
        session.endSession()
        panel.discardAfterClosing(controller: self)
    }
}
