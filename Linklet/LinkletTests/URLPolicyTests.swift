import XCTest
import SwiftUI
import AppKit
import WebKit
import Sparkle
@testable import Linklet

final class URLPolicyTests: XCTestCase {
    func testAllowsHTTPAndHTTPS() {
        XCTAssertTrue(URLPolicy.canPreview(URL(string: "https://example.com")!))
        XCTAssertTrue(URLPolicy.canPreview(URL(string: "http://example.com")!))
    }

    func testRejectsDangerousAndLocalSchemes() {
        XCTAssertFalse(URLPolicy.canPreview(URL(string: "javascript:alert(1)")!))
        XCTAssertFalse(URLPolicy.canPreview(URL(fileURLWithPath: "/tmp/example.html")))
        XCTAssertFalse(URLPolicy.canPreview(URL(string: "data:text/html,hello")!))
    }

    func testAddsHTTPSToBareHostname() {
        XCTAssertEqual(
            URLPolicy.normalizedURL(from: "example.com")?.absoluteString,
            "https://example.com"
        )
    }

    func testHistoryKeepsOrdinaryParametersAndAnchors() throws {
        let original = try XCTUnwrap(URL(string: "https://reader:fixture@example.com/article?keep=a%2Fb&ACCESS%5FToken=fixture#note"))
        XCTAssertEqual(URLPolicy.historyURL(original)?.absoluteString, "https://example.com/article?keep=a%2Fb#note")
        let callback = try XCTUnwrap(URL(string: "https://example.com/callback?code=fixture&state=fixture#/done?refresh_token=fixture"))
        XCTAssertEqual(URLPolicy.historyURL(callback)?.absoluteString, "https://example.com/callback")
        let normal = try XCTUnwrap(URL(string: "https://example.com/article?value=a%2Fb#note"))
        XCTAssertEqual(URLPolicy.historyURL(normal), normal)
    }

    @MainActor
    func testExternalAppRequestRequiresUserGestureAndMainFrameLink() {
        let mail = URL(string: "mailto:fixture@example.invalid")!
        let allows = WebPreview.Coordinator.allowsExternalAppRequest
        XCTAssertTrue(allows(mail, .linkActivated, true, true, true))
        XCTAssertTrue(allows(mail, .linkActivated, true, nil, true))
        XCTAssertFalse(allows(mail, .linkActivated, true, true, false))
        XCTAssertFalse(allows(mail, .other, true, true, true))
        XCTAssertFalse(allows(mail, .linkActivated, false, true, true))
        XCTAssertFalse(allows(mail, .linkActivated, true, false, true))
        XCTAssertFalse(allows(URL(string: "linklet-welcome://settings")!, .linkActivated, true, nil, true))
        XCTAssertFalse(allows(URL(fileURLWithPath: "/tmp/example.html"), .linkActivated, true, true, true))
    }
}

@MainActor
final class AppModelPreferencesTests: XCTestCase {
    func testWindowCascadeReusesFreePositionsAndFitsWithinEachDisplay() {
        let display = NSRect(x: -1440, y: -120, width: 1440, height: 900)
        let base = NSRect(x: -1100, y: 160, width: 720, height: 500)
        let second = base.offsetBy(dx: 24, dy: -24)
        let third = base.offsetBy(dx: 48, dy: -48)

        XCTAssertEqual(WindowGeometryService.cascadedFrame(from: base, avoiding: [], in: display), base)
        XCTAssertEqual(WindowGeometryService.cascadedFrame(from: base, avoiding: [base], in: display), second)
        XCTAssertEqual(WindowGeometryService.cascadedFrame(from: base, avoiding: [base, second], in: display), third)
        XCTAssertEqual(WindowGeometryService.cascadedFrame(from: base, avoiding: [base, third], in: display), second)

        let bottomRight = NSRect(x: display.maxX - base.width, y: display.minY, width: base.width, height: base.height)
        let reversed = WindowGeometryService.cascadedFrame(from: bottomRight, avoiding: [bottomRight], in: display)
        XCTAssertEqual(reversed, bottomRight.offsetBy(dx: -24, dy: 24))
        XCTAssertTrue(display.contains(reversed))

        let fullHeight = NSRect(x: display.minX, y: display.minY, width: 900, height: display.height)
        XCTAssertEqual(WindowGeometryService.cascadedFrame(from: fullHeight, avoiding: [fullHeight], in: display),
                       fullHeight.offsetBy(dx: 24, dy: 0))
        XCTAssertEqual(WindowGeometryService.cascadedFrame(from: display, avoiding: [display], in: display), display)
    }

    func testWindowGeometryPersistsPerSiteAndStaysWithinVisibleFrame() throws {
        let suiteName = "app.peekroute.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let service = WindowGeometryService(defaults: defaults)
        let frame = NSRect(x: 120, y: 160, width: 980, height: 710)

        service.save(frame, for: try XCTUnwrap(URL(string: "https://example.com/a")))

        XCTAssertEqual(service.frame(for: try XCTUnwrap(URL(string: "https://example.com/b"))), frame)
        XCTAssertEqual(service.frame(for: try XCTUnwrap(URL(string: "https://other.example.com"))), frame)
        XCTAssertNil(service.frame(for: try XCTUnwrap(URL(string: "https://another.com"))))
        XCTAssertEqual(
            WindowGeometryService.clamped(
                NSRect(x: -100, y: 900, width: 1_200, height: 900),
                to: NSRect(x: 0, y: 0, width: 800, height: 600)
            ),
            NSRect(x: 0, y: 0, width: 800, height: 600)
        )
    }

    func testGeometrySiteKeysRespectPublicPrivateAndWildcardSuffixes() throws {
        for (host, expected) in [
            ("www.youtube.com", "youtube.com"), ("studio.youtube.com", "youtube.com"),
            ("music.youtube.com.", "youtube.com"), ("studio.example.co.uk", "example.co.uk"),
            ("www.other.co.uk", "other.co.uk"), ("a.first.github.io", "first.github.io"),
            ("a.second.github.io", "second.github.io"), ("a.b.ck", "a.b.ck"),
            ("a.www.ck", "www.ck"), ("127.0.0.1", "127.0.0.1"), ("localhost", "localhost")
        ] {
            XCTAssertEqual(WindowGeometryService.siteKey(for: try XCTUnwrap(URL(string: "https://" + host))), expected, host)
        }
    }

    func testLegacySubdomainFramesPreferRootAndMigrateOnSaveWithoutMovingOpenWindow() throws {
        let suite = "GeometrySiteMigration.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let screen = try XCTUnwrap(NSScreen.main)
        let root = WindowGeometryService.clamped(NSRect(x: screen.visibleFrame.minX + 20,
            y: screen.visibleFrame.minY + 20, width: 750, height: 500), to: screen.visibleFrame)
        let studio = NSRect(x: root.minX + 40, y: root.minY + 20, width: 690, height: 460)
        func stored(_ frame: NSRect) -> [String: CGFloat] {
            ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height]
        }
        defaults.set(try JSONEncoder().encode(["www.youtube.com": stored(root), "studio.youtube.com": stored(studio)]),
                     forKey: "websiteWindowFrames")
        let service = WindowGeometryService(defaults: defaults)
        let youtube = URL(string: "https://youtube.com")!
        let destination = URL(string: "https://studio.youtube.com")!
        XCTAssertEqual(service.frame(for: destination), root)
        let window = NSWindow(contentRect: root, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        PreviewWindowAppearance.apply(to: window)
        defer { window.close() }
        let geometry = WebsiteWindowGeometry(window: window, service: service)
        XCTAssertTrue(geometry.begin(at: youtube))
        window.makeKeyAndOrderFront(nil)
        // A user's unsaved current frame must survive a same-site navigation.
        window.setFrame(studio, display: false)
        geometry.committed(destination)
        XCTAssertEqual(window.frame, studio)
        geometry.save()
        XCTAssertEqual(WindowGeometryService(defaults: defaults).frame(for: youtube), studio)
        XCTAssertEqual(service.frame(for: URL(string: "https://music.youtube.com")!), studio)
        let migrated = try JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: "websiteWindowFrames"))) as? [String: Any]
        XCTAssertEqual(Set(migrated?.keys.map { $0 } ?? []), ["youtube.com"])
    }

    func testWindowBehaviorRestoresLegacySettingsAndUpdatesTheOpenPanel() throws {
        let suiteName = "app.peekroute.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        for visible in [false, true] {
            for above in [false, true] {
                defaults.set(visible, forKey: "keepsPreviewVisibleWhenInactive")
                defaults.set(above, forKey: "keepsPreviewAboveOtherWindows")
                let model = AppModel(defaults: defaults)
                XCTAssertEqual(model.previewWindowBehavior, !visible ? .hide : (above ? .stayOnTop : .keepOpen))
            }
        }

        let model = AppModel(defaults: defaults)
        let controller = PreviewWindowController(model: model)
        let panel = try XCTUnwrap(controller.window)
        defer { panel.close() }

        for behavior in [PreviewWindowBehavior.hide, .stayOnTop, .keepOpen, .hide] {
            model.setPreviewWindowBehavior(behavior)
            XCTAssertEqual(panel.hidesOnDeactivate, behavior == .hide)
            XCTAssertEqual(panel.level, behavior == .stayOnTop ? .floating : .normal)
            XCTAssertEqual(AppModel(defaults: defaults).previewWindowBehavior, behavior)
        }
    }

    func testPreviewStartsAtComfortableSizeAndPreservesManualResize() throws {
        let model = AppModel()
        let controller = PreviewWindowController(model: model)
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }

        controller.prepare()
        let initialSize = window.contentRect(forFrameRect: window.frame).size
        XCTAssertEqual(initialSize.width, 900, accuracy: 1)
        XCTAssertEqual(initialSize.height, 650, accuracy: 1)

        window.setContentSize(NSSize(width: 1000, height: 700))
        controller.prepare()
        let resizedSize = window.contentRect(forFrameRect: window.frame).size
        XCTAssertEqual(resizedSize.width, 1000, accuracy: 1)
        XCTAssertEqual(resizedSize.height, 700, accuracy: 1)
    }

    func testNewURLImmediatelyReplacesAddressAndCoversPreviousPage() throws {
        let session = PreviewSession()
        let url = try XCTUnwrap(URL(string: "https://example.com/new-page"))

        session.load(url)

        XCTAssertEqual(session.originalURL, url)
        XCTAssertEqual(session.currentURL, url)
        XCTAssertEqual(session.addressText, url.absoluteString)
        XCTAssertTrue(session.isPreparingNewPage)

        session.stopLoading()
        XCTAssertFalse(session.isPreparingNewPage)
    }

    func testPreviewPreferencesHaveExpectedDefaultsAndPersist() throws {
        let suiteName = "app.peekroute.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        XCTAssertFalse(model.showsFullURL)
        XCTAssertFalse(model.showsOpenInButton)
        XCTAssertFalse(model.opensBrowserMenuOnHover)
        XCTAssertTrue(model.sortsTargetsByUsage)
        XCTAssertFalse(model.keepsPreviewVisibleWhenInactive)
        XCTAssertEqual(model.previewWindowBehavior, .hide)
        XCTAssertFalse(model.keepsPreviewAboveOtherWindows)
        XCTAssertFalse(model.opensLinksInNewWindows)

        let target = BrowserTarget.browser(
            name: "Test Browser",
            applicationURL: URL(fileURLWithPath: "/Applications/Test Browser.app")
        )
        XCTAssertTrue(model.isTargetVisible(target))

        model.setShowsFullURL(true)
        model.setShowsOpenInButton(true)
        model.setOpensBrowserMenuOnHover(true)
        model.setSortTargetsByUsage(false)
        model.setKeepsPreviewVisibleWhenInactive(false)
        model.setKeepsPreviewAboveOtherWindows(true)
        model.setOpensLinksInNewWindows(true)
        model.setTargetVisible(target, isVisible: false)

        let restoredModel = AppModel(defaults: defaults)
        XCTAssertTrue(restoredModel.showsFullURL)
        XCTAssertTrue(restoredModel.showsOpenInButton)
        XCTAssertTrue(restoredModel.opensBrowserMenuOnHover)
        XCTAssertFalse(restoredModel.sortsTargetsByUsage)
        XCTAssertFalse(restoredModel.keepsPreviewVisibleWhenInactive)
        XCTAssertTrue(restoredModel.keepsPreviewAboveOtherWindows)
        XCTAssertTrue(restoredModel.opensLinksInNewWindows)
        XCTAssertFalse(restoredModel.isTargetVisible(target))
    }
}

@MainActor
final class PreviewHistoryTests: XCTestCase {
    func testBackForwardBranchingAndNewExternalLinkHistory() async throws {
        let session = PreviewSession()
        let originalURL = URL(string: "https://example.com/shared-link?section=2&access_token=fixture#note")!
        var expectedOriginalURL = originalURL
        session.load(originalURL)
        session.stopLoading() // Preserve the incoming link while navigating offline fixtures.
        let fixture = HistoryPageFixture()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = session.websiteDataStore
        configuration.setURLSchemeHandler(fixture, forURLScheme: "history-test")
        let webView = WKWebView(frame: .zero, configuration: configuration)
        let observer = HistoryNavigationObserver(session: session)
        webView.navigationDelegate = observer
        session.attach(webView)

        func navigate(_ action: () -> Void) async {
            let finished = expectation(description: "History navigation finishes")
            observer.finished = finished
            action()
            await fulfillment(of: [finished], timeout: 10)
            XCTAssertEqual(session.originalURL, expectedOriginalURL)
        }

        await navigate { webView.load(URLRequest(url: URL(string: "history-test://pages/a")!)) }
        XCTAssertFalse(session.canGoBack)
        XCTAssertFalse(session.canGoForward)

        // Follow an actual page link, rather than inserting synthetic history entries.
        await navigate { webView.evaluateJavaScript("document.querySelector('a').click()") }
        XCTAssertEqual(session.currentURL?.path, "/b")
        XCTAssertTrue(session.canGoBack)
        XCTAssertFalse(session.canGoForward)

        await navigate { session.goBack() }
        XCTAssertEqual(session.currentURL?.path, "/a")
        XCTAssertFalse(session.canGoBack)
        XCTAssertTrue(session.canGoForward)

        await navigate { session.goForward() }
        XCTAssertEqual(session.currentURL?.path, "/b")
        XCTAssertTrue(session.canGoBack)
        XCTAssertFalse(session.canGoForward)

        await navigate { session.goBack() }
        await navigate { webView.load(URLRequest(url: URL(string: "history-test://pages/c")!)) }
        XCTAssertEqual(session.currentURL?.path, "/c")
        XCTAssertFalse(session.canGoForward, "A new branch must discard forward history")

        let previousNavigationID = session.navigationID
        let dataStore = session.websiteDataStore
        let externalURL = URL(string: "https://example.com/new-preview")!
        session.load(externalURL)
        expectedOriginalURL = externalURL
        XCTAssertEqual(session.originalURL, externalURL)
        XCTAssertNotEqual(session.navigationID, previousNavigationID)
        XCTAssertNil(session.webView)
        XCTAssertFalse(session.canGoBack)
        XCTAssertFalse(session.canGoForward)
        XCTAssertEqual(session.pageTitle, "")
        XCTAssertTrue(session.websiteDataStore === dataStore)

        // Late events from the discarded page must not restore old history or URLs.
        session.synchronize(from: webView)
        session.navigationDidCommit(in: webView)
        session.navigationDidFail(in: webView)
        XCTAssertEqual(session.currentURL, externalURL)
        XCTAssertTrue(session.isPreparingNewPage)
        XCTAssertFalse(session.canGoBack)

        session.stopLoading() // Cancel the external request; this test stays entirely offline.
        let newWebView = WKWebView(frame: .zero, configuration: configuration)
        newWebView.navigationDelegate = observer
        session.attach(newWebView)
        await navigate { newWebView.load(URLRequest(url: URL(string: "history-test://pages/new")!)) }
        XCTAssertFalse(session.canGoBack)
        XCTAssertFalse(session.canGoForward)
        XCTAssertTrue(newWebView.backForwardList.backList.isEmpty)
    }
}

private final class HistoryPageFixture: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let url = urlSchemeTask.request.url!
        let html = "<html><head><title>\(url.path)</title></head><body><a href='history-test://pages/b'>Next</a></body></html>"
        let data = Data(html.utf8)
        urlSchemeTask.didReceive(URLResponse(url: url, mimeType: "text/html", expectedContentLength: data.count, textEncodingName: "utf-8"))
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

@MainActor
private final class HistoryNavigationObserver: NSObject, WKNavigationDelegate {
    let session: PreviewSession
    var finished: XCTestExpectation?

    init(session: PreviewSession) { self.session = session }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        session.navigationDidCommit(in: webView)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        session.synchronize(from: webView)
        finished?.fulfill()
        finished = nil
    }
}

@MainActor
final class WelcomePageTests: XCTestCase {
    func testWelcomeLoadsOfflineUpdatesStatusAndSeparatesExternalNavigation() async throws {
        let previousLanguage = AppLanguage.shared.selection
        AppLanguage.shared.set("ru")
        defer { AppLanguage.shared.set(previousLanguage) }
        let session = PreviewSession()
        session.showWelcome(isDefault: false)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = session.websiteDataStore
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 888, height: 608), configuration: configuration)
        let coordinator = WebPreview.Coordinator(session: session)
        webView.navigationDelegate = coordinator
        session.attach(webView)
        for _ in 0..<100 {
            if (try? await webView.evaluateJavaScript("typeof window.updateStatus")) as? String == "function" { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        session.updateWelcomeStatus(isDefault: false)
        let pending = try await webView.evaluateJavaScript("document.getElementById('status').textContent") as? String
        XCTAssertEqual(pending, "Настройте открытие ссылок")
        session.updateWelcomeStatus(isDefault: true)
        let ready = try await webView.evaluateJavaScript("document.getElementById('status').textContent") as? String
        XCTAssertEqual(ready, "Всё готово к просмотру")
        XCTAssertNil(session.currentURL)
        XCTAssertTrue(session.canOpenWelcomeSettings(from: webView, isMainFrame: true))
        XCTAssertFalse(session.canOpenWelcomeSettings(from: webView, isMainFrame: false))
        let image = try await webView.takeSnapshot(configuration: nil)
        if let data = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: data), let png = bitmap.representation(using: .png, properties: [:]) {
            try png.write(to: URL(fileURLWithPath: "/tmp/linklet-welcome-qa.png"))
        }
        session.load(URL(string: "https://example.com")!)
        XCTAssertFalse(session.isWelcome)
        XCTAssertFalse(session.canOpenWelcomeSettings(from: webView, isMainFrame: true))
        session.synchronize(from: webView)
        XCTAssertEqual(session.currentURL?.absoluteString, "https://example.com")
        XCTAssertFalse(session.canGoBack)
    }
}

@MainActor
final class LocalizationTests: XCTestCase {
    func testLanguageChoiceAndFormattedLabels() {
        let previous = AppLanguage.shared.selection
        defer { AppLanguage.shared.set(previous) }
        XCTAssertEqual(AppLanguage.resolve("system", preferredLanguages: ["ru-RU"]), "ru")
        XCTAssertEqual(AppLanguage.resolve("system", preferredLanguages: ["de-DE"]), "en")
        AppLanguage.shared.set("ru")
        XCTAssertEqual(L("Back"), "Назад")
        XCTAssertEqual(L("Skip"), "Пропустить")
        XCTAssertEqual(L("Open in %@", "Safari"), "Открыть в Safari")
        XCTAssertEqual(PreviewWindowBehavior.stayOnTop.title, "Поверх других окон")
        XCTAssertEqual(L("Favorite websites"), "Избранные сайты")
        XCTAssertEqual(L("Show favorites in Quick Search"), "Показывать избранное в быстром поиске")
        XCTAssertEqual(L("Add favorite website"), "Добавить избранный сайт")
        XCTAssertEqual(L("Load favicon"), "Загрузить favicon")
        XCTAssertEqual(L("Enter a valid HTTP or HTTPS address."), "Введите корректный адрес HTTP или HTTPS.")
        XCTAssertEqual(L("Open links in new windows"), "Открывать ссылки в новых окнах")
        XCTAssertEqual(L("Close All Windows"), "Закрыть все окна")
        AppLanguage.shared.set("en")
        XCTAssertEqual(L("Open in %@", "Safari"), "Open in Safari")
        XCTAssertEqual(PreviewWindowBehavior.stayOnTop.title, "Keep on top")
        XCTAssertEqual(L("Favorite websites"), "Favorite websites")
        XCTAssertEqual(L("Open links in new windows"), "Open links in new windows")
        XCTAssertEqual(L("Close All Windows"), "Close All Windows")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "interfaceLanguage"), "en")
    }

    func testEnglishWelcomeLoadsAndUpdatesWithoutRussianText() async throws {
        let previous = AppLanguage.shared.selection
        AppLanguage.shared.set("en")
        defer { AppLanguage.shared.set(previous) }
        let session = PreviewSession()
        session.showWelcome(isDefault: false)
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 628, height: 520))
        let coordinator = WebPreview.Coordinator(session: session)
        view.navigationDelegate = coordinator
        session.attach(view)
        for _ in 0..<100 {
            if (try? await view.evaluateJavaScript("typeof window.updateStatus")) as? String == "function" { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        session.updateWelcomeStatus(isDefault: false)
        let pending = try await view.evaluateJavaScript("document.getElementById('status').textContent") as? String
        XCTAssertEqual(pending, "Set up link previews")
        session.updateWelcomeStatus(isDefault: true)
        let body = try await view.evaluateJavaScript("document.body.innerText") as? String ?? ""
        XCTAssertTrue(body.contains("Ready to preview"))
        XCTAssertNil(body.range(of: "[А-Яа-яЁё]", options: .regularExpression))
        let image = try await view.takeSnapshot(configuration: nil)
        if let data = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: data), let png = bitmap.representation(using: .png, properties: [:]) {
            try png.write(to: URL(fileURLWithPath: "/tmp/linklet-welcome-en.png"))
        }
    }
}

@MainActor
final class AdBlockTests: XCTestCase {
    func testDailyDeadlineIncludingClockRollback() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(AdBlockService.isUpdateDue(lastAttempt: nil, now: now))
        XCTAssertFalse(AdBlockService.isUpdateDue(lastAttempt: now.addingTimeInterval(-86_399), now: now))
        XCTAssertTrue(AdBlockService.isUpdateDue(lastAttempt: now.addingTimeInterval(-86_400), now: now))
        XCTAssertTrue(AdBlockService.isUpdateDue(lastAttempt: now.addingTimeInterval(60), now: now))
    }

    func testRejectsErrorPagesAndEmptyFilters() {
        XCTAssertThrowsError(try AdBlockService.validateFilter("<html>Service unavailable</html>"))
        XCTAssertThrowsError(try AdBlockService.validateFilter("! Title: AdGuard\n! Version: 1\n"))
    }

    func testCacheCleanupKeepsTheInstalledListSourceAndOtherIdentifiers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "LinkletAdBlockCleanup." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        defaults.set(true, forKey: AdBlockService.enabledKey)
        defaults.set(Date(), forKey: "adGuardLastUpdateAttempt")
        let json = #"[{"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":".test-ad"}}]"#
        let source = directory.appendingPathComponent("rules-v1.json")
        try Data(json.utf8).write(to: source)
        let store = try XCTUnwrap(WKContentRuleListStore(url: directory))
        let first = "linklet-adguard-v1-" + String(repeating: "a", count: 64)
        let second = "linklet-adguard-v1-" + String(repeating: "b", count: 64)
        for identifier in [first, second, "unrelated-rule-list"] {
            _ = try await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json)
        }
        let blocker = AdBlockService(defaults: defaults, cacheDirectory: directory, automaticUpdates: true,
                                     fetchFilters: { throw URLError(.notConnectedToInternet) })
        await blocker.prepareIfEnabled()
        await blocker.waitForCacheCleanup()
        let remaining = await store.availableIdentifiers() ?? []
        XCTAssertEqual(remaining.count, 2)
        XCTAssertTrue(remaining.contains("unrelated-rule-list"))
        XCTAssertFalse(remaining.contains(first))
        XCTAssertFalse(remaining.contains(second))
        let active = try XCTUnwrap(remaining.first { $0.hasPrefix("linklet-adguard-v1-") })
        let compiled = try await store.contentRuleList(forIdentifier: active)
        XCTAssertNotNil(compiled)
        XCTAssertEqual(try Data(contentsOf: source), Data(json.utf8))

        blocker.setSiteEnabled(false, host: "example.org")
        await blocker.waitForPolicyUpdate()
        await blocker.waitForCacheCleanup()
        let afterPolicyChange = await store.availableIdentifiers() ?? []
        XCTAssertEqual(afterPolicyChange.count, 2)
        XCTAssertFalse(afterPolicyChange.contains(active))
        XCTAssertTrue(afterPolicyChange.contains("unrelated-rule-list"))
    }

    func testBundledFiltersCompileAndFailedUpdatePreservesWorkingCache() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "LinkletAdBlockTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        defaults.set(true, forKey: AdBlockService.enabledKey)
        let blocker = AdBlockService(defaults: defaults, cacheDirectory: directory,
                                     automaticUpdates: false, fetchFilters: { throw URLError(.notConnectedToInternet) })
        await blocker.prepareIfEnabled()
        // The real bundled filters must produce a usable compiled list offline.
        let store = WKContentRuleListStore(url: directory)!
        let identifiers = await store.availableIdentifiers() ?? []
        XCTAssertEqual(identifiers.count, 1)
        let cachedJSON = try Data(contentsOf: directory.appendingPathComponent("rules-v1.json"))
        blocker.checkForUpdates()
        await blocker.waitForUpdate()
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("rules-v1.json")), cachedJSON)
        let afterFailure = await store.availableIdentifiers() ?? []
        XCTAssertEqual(afterFailure, identifiers)
        XCTAssertNotNil(defaults.object(forKey: "adGuardLastUpdateAttempt"))
        blocker.setEnabled(false)
        XCTAssertFalse(defaults.bool(forKey: AdBlockService.enabledKey))
        XCTAssertFalse(blocker.isEnabled)
    }

    func testStartupWhileDisabledRemovesUnusedCompiledRulesAndKeepsSource() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "LinkletAdBlockDisabledCleanup." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let json = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]"#
        let source = directory.appendingPathComponent("rules-v1.json")
        try Data(json.utf8).write(to: source)
        let store = try XCTUnwrap(WKContentRuleListStore(url: directory))
        let obsolete = "linklet-adguard-v1-" + String(repeating: "a", count: 64)
        _ = try await store.compileContentRuleList(forIdentifier: obsolete, encodedContentRuleList: json)
        let blocker = AdBlockService(defaults: defaults, cacheDirectory: directory, automaticUpdates: true)
        await blocker.waitForCacheCleanup()
        let remaining = await store.availableIdentifiers()
        XCTAssertEqual(remaining, [])
        XCTAssertEqual(try Data(contentsOf: source), Data(json.utf8))
        XCTAssertNil(defaults.object(forKey: "adGuardLastUpdateAttempt"))
    }
}

@MainActor
final class AdBlockWebKitTests: XCTestCase {
    func testHostExceptionsWorkInSharedControllerAndWithDefaultOff() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "AdGuardExceptions.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        defaults.set(true, forKey: AdBlockService.enabledKey)
        let fixture = "! Title: AdGuard test fixture\n! Version: 1\n##.linklet-test-ad\n" +
            (1...120).map { "||ad\($0).example.org^" }.joined(separator: "\n")
        let blocker = AdBlockService(defaults: defaults, cacheDirectory: directory, automaticUpdates: false, fetchFilters: { [fixture] })
        blocker.checkForUpdates(); await blocker.waitForUpdate()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        blocker.attach(to: configuration.userContentController)
        let first = WKWebView(frame: .zero, configuration: configuration)
        let second = WKWebView(frame: .zero, configuration: configuration)
        XCTAssertTrue(first.configuration.userContentController === second.configuration.userContentController)
        let firstDelegate = AdBlockPageDelegate(); let secondDelegate = AdBlockPageDelegate()
        first.navigationDelegate = firstDelegate; second.navigationDelegate = secondDelegate
        let html = "<div class='linklet-test-ad'>Ad</div>"
        func display(_ view: WKWebView, _ delegate: AdBlockPageDelegate, host: String) async throws -> String? {
            delegate.finished = expectation(description: "Page loaded: " + host)
            view.loadHTMLString(html, baseURL: URL(string: "https://" + host + "/"))
            await fulfillment(of: [delegate.finished!], timeout: 10)
            return try await view.evaluateJavaScript("getComputedStyle(document.querySelector('.linklet-test-ad')).display") as? String
        }
        XCTAssertTrue(blocker.setSiteEnabled(false, host: "https://EXAMPLE.org/path"))
        await blocker.waitForPolicyUpdate()
        XCTAssertNil(blocker.errorMessage)
        let exempt = try await display(first, firstDelegate, host: "example.org")
        let protected = try await display(second, secondDelegate, host: "other.example.org")
        XCTAssertEqual(exempt, "block")
        XCTAssertEqual(protected, "none", "An exception must not disable the shared popup controller or a different hostname")
        blocker.setEnabled(false)
        blocker.setSiteEnabled(true, host: "other.example.org")
        await blocker.waitForPolicyUpdate()
        XCTAssertNil(blocker.errorMessage)
        let defaultOff = try await display(first, firstDelegate, host: "example.org")
        let enabledSite = try await display(second, secondDelegate, host: "other.example.org")
        XCTAssertEqual(defaultOff, "block")
        XCTAssertEqual(enabledSite, "none", "A site can enable AdGuard without enabling it globally")
        let restored = AdBlockService(defaults: defaults, cacheDirectory: directory, automaticUpdates: false)
        XCTAssertEqual(restored.siteOverrides, ["example.org": false, "other.example.org": true])
        blocker.setSiteEnabled(false, host: "other.example.org")
        blocker.setSiteEnabled(true, host: "other.example.org")
        await blocker.waitForPolicyUpdate()
        XCTAssertNil(blocker.errorMessage)
        let rapidToggle = try await display(second, secondDelegate, host: "other.example.org")
        XCTAssertEqual(rapidToggle, "none", "Fast toggles must install the last policy before refreshing")
        XCTAssertNil(AdBlockService.siteHost("file:///tmp/test"))
        XCTAssertNil(AdBlockService.siteHost("https://name:secret@example.org"))
        XCTAssertNil(AdBlockService.siteHost("*.example.org"))
        XCTAssertEqual(AdBlockService.siteHost("https://пример.рф/path"), "xn--e1afmkfd.xn--p1ai")
    }

    func testUpdateBlocksElementAndToggleRestoresIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "LinkletAdBlockWebKitTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        defaults.set(true, forKey: AdBlockService.enabledKey)
        let fixture = "! Title: AdGuard test fixture\n! Version: 1\n##.linklet-test-ad\n" +
            (1...120).map { "||ad\($0).example.org^" }.joined(separator: "\n")
        let blocker = AdBlockService(defaults: defaults, cacheDirectory: directory,
                                     automaticUpdates: false, fetchFilters: { [fixture] in [fixture] })
        blocker.checkForUpdates()
        await blocker.waitForUpdate()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        blocker.attach(to: configuration.userContentController)
        let view = WKWebView(frame: .zero, configuration: configuration)
        let delegate = AdBlockPageDelegate()
        view.navigationDelegate = delegate
        let html = "<html><body><div class='linklet-test-ad'>Ad</div></body></html>"
        delegate.finished = expectation(description: "Blocked page loaded")
        view.loadHTMLString(html, baseURL: URL(string: "https://example.org"))
        await fulfillment(of: [delegate.finished!], timeout: 10)
        let blocked = try await view.evaluateJavaScript("getComputedStyle(document.querySelector('.linklet-test-ad')).display") as? String
        XCTAssertEqual(blocked, "none")
        blocker.setEnabled(false)
        delegate.finished = expectation(description: "Unblocked page loaded")
        view.loadHTMLString(html, baseURL: URL(string: "https://example.org"))
        await fulfillment(of: [delegate.finished!], timeout: 10)
        let restored = try await view.evaluateJavaScript("getComputedStyle(document.querySelector('.linklet-test-ad')).display") as? String
        XCTAssertEqual(restored, "block")
    }
}

@MainActor
private final class AdBlockPageDelegate: NSObject, WKNavigationDelegate {
    var finished: XCTestExpectation?
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finished?.fulfill()
    }
}


@MainActor
final class SettingsLanguageTests: XCTestCase {
    func testAutomaticChecksDefaultToEnabledButDownloadsRequireConfirmation() {
        // Existing users may have opted out of checks, so verify the install default
        // without overwriting their saved preference. Automatic downloads are forbidden.
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "SUEnableAutomaticChecks") as? Bool, true)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "SUAutomaticallyUpdate") as? Bool, false)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "SUAllowsAutomaticUpdates") as? Bool, false)
        XCTAssertFalse(AppUpdateService().automaticallyDownloadsUpdates)
    }

    func testUpdateFromPublished011KeepsIdentityAndUsesHigherBuild() throws {
        let bundle = Bundle.main
        let build = try XCTUnwrap(bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        let version = try XCTUnwrap(bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        XCTAssertEqual(SUStandardVersionComparator().compareVersion("2", toVersion: build), .orderedAscending)
        XCTAssertGreaterThanOrEqual(version.split(separator: ".").count, 2)
        XCTAssertEqual(bundle.bundleIdentifier, "Linklet")
        XCTAssertEqual(bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
                       "se2KhBLlhCaMRw3PEox9XshU29f+wlHRQTXQsvgVAF8=")
        XCTAssertEqual(bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String,
                       "https://alybo.github.io/Linklet/appcast.xml")
    }

    func testWindowBehaviorSegmentsChangeLanguageWithoutReopeningSettings() async throws {
        let suite = "LinkletSettingsLanguageTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let previousLanguage = AppLanguage.shared.selection
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 800),
                              styleMask: [.titled], backing: .buffered, defer: false)
        defer {
            window.orderOut(nil)
            AppLanguage.shared.set(previousLanguage)
            defaults.removePersistentDomain(forName: suite)
        }
        AppLanguage.shared.set("ru")
        let model = AppModel(defaults: defaults)
        model.setPreviewWindowBehavior(.stayOnTop)
        model.settingsPage = .windows
        window.contentView = NSHostingView(rootView: SettingsView(model: model))
        window.orderFront(nil)
        func segments(in view: NSView) -> NSSegmentedControl? {
            if let control = view as? NSSegmentedControl, control.segmentCount == 3 { return control }
            return view.subviews.lazy.compactMap { segments(in: $0) }.first
        }
        func labels() -> [String] {
            guard let content = window.contentView, let control = segments(in: content) else { return [] }
            return (0..<control.segmentCount).map { control.label(forSegment: $0) ?? "" }
        }
        for _ in 0..<30 {
            if labels() == ["Закрывать окна", "Оставлять открытым", "Поверх других окон"] { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(labels(), ["Закрывать окна", "Оставлять открытым", "Поверх других окон"])
        AppLanguage.shared.set("en")
        for _ in 0..<30 {
            if labels() == ["Close previews", "Keep open", "Keep on top"] { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(labels(), ["Close previews", "Keep open", "Keep on top"])
        XCTAssertEqual(model.previewWindowBehavior, .stayOnTop)
    }
}
