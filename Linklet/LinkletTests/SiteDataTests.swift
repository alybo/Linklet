import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import Linklet

@MainActor
final class SiteDataTests: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!
    private var store: WKWebsiteDataStore!
    private var data: SiteDataService!

    override func setUp() {
        super.setUp()
        suite = "Linklet.SiteDataTests." + UUID().uuidString
        defaults = UserDefaults(suiteName: suite)!
        store = .nonPersistent()
        data = SiteDataService(defaults: defaults, persistentStore: store)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        data = nil
        store = nil
        defaults = nil
        super.tearDown()
    }

    private func cookie(_ domain: String) -> HTTPCookie {
        HTTPCookie(properties: [.domain: domain, .path: "/", .name: "session", .value: "fixture", .expires: Date().addingTimeInterval(86400 * 365)])!
    }

    func testWelcomeModesApplyAndRestorePreferences() async {
        let blocker = AdBlockService(defaults: defaults, automaticUpdates: false)
        let model = AppModel(defaults: defaults, siteData: data, adBlockService: blocker, discoverTargets: { [] })
        XCTAssertFalse(data.hasChosenMode)
        XCTAssertEqual(model.linkLibrary.historyMode, .session)

        await model.applyWelcomeMode(.quickPreview)
        XCTAssertTrue(data.hasChosenMode)
        XCTAssertFalse(data.isEnabled)
        XCTAssertFalse(model.opensLinksInNewWindows)
        XCTAssertEqual(model.previewWindowBehavior, .hide)
        XCTAssertEqual(model.linkLibrary.historyMode, .disabled)

        let url = URL(string: "https://example.org")!
        model.linkLibrary.recordVisit(url, title: "Private page")
        let privateRevision = model.linkLibrary.historyRevision
        model.linkLibrary.recordClosing(url, title: "Private page", position: .top, revision: privateRevision)
        XCTAssertTrue(model.linkLibrary.recentLinks.isEmpty)
        XCTAssertEqual(LinkLibrary(defaults: defaults).historyMode, .disabled)

        await model.applyWelcomeMode(.browser)
        XCTAssertTrue(data.isEnabled)
        XCTAssertTrue(data.dataStore === store)
        XCTAssertTrue(model.opensLinksInNewWindows)
        XCTAssertEqual(model.previewWindowBehavior, .keepOpen)
        XCTAssertEqual(model.linkLibrary.historyMode, .saved)
        model.linkLibrary.recordClosing(url, title: "Private page", position: .top, revision: privateRevision)
        XCTAssertTrue(model.linkLibrary.recentLinks.isEmpty)
        model.linkLibrary.recordVisit(url, title: "Saved page")
        model.linkLibrary.flushHistory()

        let restoredData = SiteDataService(defaults: defaults, persistentStore: store)
        let restored = AppModel(defaults: defaults, siteData: restoredData, adBlockService: blocker, discoverTargets: { [] })
        XCTAssertTrue(restoredData.isEnabled)
        XCTAssertTrue(restored.opensLinksInNewWindows)
        XCTAssertEqual(restored.previewWindowBehavior, .keepOpen)
        XCTAssertEqual(restored.linkLibrary.historyMode, .saved)
        XCTAssertEqual(restored.linkLibrary.recentLinks.first?.title, "Saved page")
    }

    func testWelcomeQuickPreviewClearsPreviouslySavedDataAndHistory() async {
        let blocker = AdBlockService(defaults: defaults, automaticUpdates: false)
        let model = AppModel(defaults: defaults, siteData: data, adBlockService: blocker, discoverTargets: { [] })
        await model.applyWelcomeMode(.browser)
        await store.httpCookieStore.setCookie(cookie("example.org"))
        model.linkLibrary.recordVisit(URL(string: "https://example.org")!, title: "Saved page")
        model.linkLibrary.flushHistory()
        XCTAssertNotNil(defaults.data(forKey: "recentLinks"))

        await model.applyWelcomeMode(.quickPreview)
        let cookies = await store.httpCookieStore.allCookies()
        XCTAssertTrue(cookies.isEmpty)
        XCTAssertFalse(data.isEnabled)
        XCTAssertTrue(model.linkLibrary.recentLinks.isEmpty)
        XCTAssertNil(defaults.data(forKey: "recentLinks"))
    }

    func testTemporarySessionEndsOnCloseAndUsesNewStore() async throws {
        XCTAssertFalse(data.isEnabled)
        XCTAssertFalse(data.hasChosenMode)
        let session = PreviewSession(adBlockService: AdBlockService(defaults: defaults), siteData: data)
        let original = session.websiteDataStore
        await original.httpCookieStore.setCookie(cookie("example.org"))
        session.load(URL(string: "https://example.org")!)
        session.endSession()
        XCTAssertFalse(session.isActive)
        XCTAssertNil(session.currentURL)
        XCTAssertFalse(original === session.websiteDataStore)
        let cookies = await session.websiteDataStore.httpCookieStore.allCookies()
        XCTAssertTrue(cookies.isEmpty)
        XCTAssertNil(defaults.object(forKey: SiteDataService.visitsKey))
    }

    func testSavingSurvivesSessionEndAndDisablingDeletesCookiesAndDates() async throws {
        await data.setEnabled(true)
        XCTAssertTrue(data.hasChosenMode)
        await store.httpCookieStore.setCookie(cookie("example.org"))
        data.recordVisit(URL(string: "https://example.org")!)
        let session = PreviewSession(adBlockService: AdBlockService(defaults: defaults), siteData: data)
        session.endSession()
        XCTAssertTrue(session.websiteDataStore === store)
        let savedCookies = await store.httpCookieStore.allCookies()
        XCTAssertEqual(savedCookies.count, 1)
        let restored = SiteDataService(defaults: defaults, persistentStore: store)
        XCTAssertTrue(restored.isEnabled)
        XCTAssertNotNil(restored.lastVisit(for: "example.org"))
        await data.setEnabled(false)
        let clearedCookies = await store.httpCookieStore.allCookies()
        XCTAssertTrue(clearedCookies.isEmpty)
        XCTAssertFalse(data.isEnabled)
        XCTAssertNil(data.lastVisit(for: "example.org"))
    }

    func testRelatedPrivateWindowsKeepCookiesUntilTheLastWindowCloses() async throws {
        let blocker = AdBlockService(defaults: defaults, automaticUpdates: false)
        let parent = PreviewSession(adBlockService: blocker, siteData: data)
        parent.load(URL(string: "https://example.org/source")!)
        let sharedStore = parent.websiteDataStore
        await sharedStore.httpCookieStore.setCookie(cookie("example.org"))
        let configuration = WebPreview.configuration(websiteDataStore: sharedStore)
        let first = PreviewSession(adBlockService: blocker, siteData: data, windowRegistry: parent.windowRegistry)
        let second = PreviewSession(adBlockService: blocker, siteData: data, windowRegistry: parent.windowRegistry)
        let firstView = WKWebView(frame: .zero, configuration: configuration)
        let secondView = WKWebView(frame: .zero, configuration: configuration)
        first.adoptPopup(firstView, from: parent)
        second.adoptPopup(secondView, from: first)
        XCTAssertTrue(first.websiteDataStore === sharedStore)
        XCTAssertTrue(second.websiteDataStore === sharedStore)
        parent.endSession()
        XCTAssertFalse(parent.websiteDataStore === sharedStore)
        first.endSession()
        let remainingCookies = await second.websiteDataStore.httpCookieStore.allCookies()
        XCTAssertTrue(remainingCookies.contains { $0.name == "session" })
        second.endSession()
        for _ in 0..<50 {
            if await sharedStore.httpCookieStore.allCookies().isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let clearedCookies = await sharedStore.httpCookieStore.allCookies()
        XCTAssertTrue(clearedCookies.isEmpty, "Private cookies clear after the last related page closes")
    }

    func testInactivityUsesTopLevelVisitsAndDoesNotMatchSimilarDomains() async throws {
        let now = Date()
        await data.setEnabled(true)
        data.setInactiveDays(30)
        for domain in ["old.example", "recent.example", "embedded.example"] {
            await store.httpCookieStore.setCookie(cookie(domain))
        }
        data.recordVisit(URL(string: "https://account.old.example")!, now: now.addingTimeInterval(-31 * 86400))
        data.recordVisit(URL(string: "https://recent.example")!, now: now.addingTimeInterval(-2 * 86400))
        // Merely reading the stored records must not refresh last visits.
        await data.refresh()
        await data.performIdleMaintenance(now: now)
        var domains = Set(await store.httpCookieStore.allCookies().map(\.domain))
        XCTAssertFalse(domains.contains("old.example"))
        XCTAssertTrue(domains.contains("recent.example"))
        XCTAssertTrue(domains.contains("embedded.example"))
        await data.performIdleMaintenance(now: now.addingTimeInterval(31 * 86400))
        domains = Set(await store.httpCookieStore.allCookies().map(\.domain))
        XCTAssertTrue(domains.isEmpty)
        XCTAssertTrue(SiteDataService.host("accounts.example.co.uk", belongsTo: "example.co.uk"))
        XCTAssertFalse(SiteDataService.host("notexample.co.uk", belongsTo: "example.co.uk"))
        XCTAssertFalse(SiteDataService.host("example.co.uk.evil.org", belongsTo: "example.co.uk"))
    }

    func testIdleMaintenanceDefersExpiryWhileAPreviewIsActive() async throws {
        let now = Date()
        await data.setEnabled(true)
        data.setInactiveDays(7)
        await store.httpCookieStore.setCookie(cookie("old.example"))
        data.recordVisit(URL(string: "https://old.example")!, now: now.addingTimeInterval(-8 * 86400))

        let session = PreviewSession(adBlockService: AdBlockService(defaults: defaults), siteData: data)
        session.load(URL(string: "https://new.example")!)
        await data.performIdleMaintenance(now: now)
        var cookies = await store.httpCookieStore.allCookies()
        XCTAssertTrue(cookies.contains { $0.domain == "old.example" })

        session.endSession()
        await data.performIdleMaintenance(now: now)
        cookies = await store.httpCookieStore.allCookies()
        XCTAssertFalse(cookies.contains { $0.domain == "old.example" })
    }

    func testDeletingOneWebsitePreservesOtherCookies() async throws {
        await data.setEnabled(true)
        await store.httpCookieStore.setCookie(cookie("one.example"))
        await store.httpCookieStore.setCookie(cookie("two.example"))
        await data.refresh()
        let record = try XCTUnwrap(data.records.first { $0.displayName == "one.example" })
        await data.delete(record)
        let cookies = await store.httpCookieStore.allCookies()
        XCTAssertEqual(cookies.map(\.domain), ["two.example"])
    }

    func testInactivityBoundaryAndDisabledCleanup() {
        let now = Date()
        XCTAssertFalse(SiteDataService.isExpired(lastActivity: now.addingTimeInterval(-29 * 86400), days: 30, now: now))
        XCTAssertTrue(SiteDataService.isExpired(lastActivity: now.addingTimeInterval(-30 * 86400), days: 30, now: now))
        XCTAssertFalse(SiteDataService.isExpired(lastActivity: .distantPast, days: 0, now: now))
        XCTAssertFalse(SiteDataService.isExpired(lastActivity: now.addingTimeInterval(3600), days: 30, now: now))
    }

    func testManualBrowserOrderSurvivesAutoSortAndDiscovery() async {
        let browsers = ["A", "B", "C"].map { BrowserTarget.browser(name: $0, applicationURL: URL(fileURLWithPath: "/Applications/\($0).app")) }
        let model = AppModel(defaults: defaults, siteData: data, discoverTargets: { browsers })
        await model.refreshTargets()
        model.setSortTargetsByUsage(false)
        model.moveTarget(browsers[2].id, before: browsers[0].id)
        XCTAssertEqual(model.visibleTargets.map(\.displayName), ["C", "A", "B"])
        model.setSortTargetsByUsage(true)
        model.moveTarget(browsers[0].id, before: browsers[2].id)
        model.setSortTargetsByUsage(false)
        await model.refreshTargets(force: true)
        XCTAssertEqual(model.visibleTargets.map(\.displayName), ["C", "A", "B"])
        model.setTargetVisible(browsers[2], isVisible: false)
        XCTAssertEqual(model.preferredTarget?.displayName, "A")
        model.resetTargetUsage()
        model.setTargetVisible(browsers[2], isVisible: true)
        let restored = AppModel(defaults: defaults, siteData: data, discoverTargets: { browsers.reversed() })
        await restored.refreshTargets()
        XCTAssertEqual(restored.visibleTargets.map(\.displayName), ["C", "A", "B"])
    }

    func testFirstLinkOpensImmediatelyWithTemporaryData() {
        let model = AppModel(defaults: defaults, siteData: data, discoverTargets: { [] })
        let url = URL(string: "http://127.0.0.1:9/original")!
        model.showPreview(url: url)
        defer { model.closeAllWindows() }
        XCTAssertFalse(data.isEnabled)
        XCTAssertTrue(data.hasChosenMode)
        XCTAssertTrue(model.previewSession.isActive)
        XCTAssertEqual(model.previewSession.originalURL, url)
        XCTAssertFalse(model.isWelcomeVisible)
        model.showWelcomeIfNeeded()
        XCTAssertFalse(model.isWelcomeVisible, "An incoming link takes priority over first-run instructions")
    }

    func testReopeningWelcomePreservesPageAndIncomingLinkClosesWelcome() {
        let model = AppModel(defaults: defaults, siteData: data, discoverTargets: { [] })
        let original = URL(string: "http://127.0.0.1:9/original")!
        model.setPreviewWindowBehavior(.keepOpen)
        model.showPreview(url: original)
        defer { model.closeAllWindows() }
        model.showWelcome()
        XCTAssertTrue(model.isWelcomeVisible)
        XCTAssertTrue(model.previewSession.isActive)
        XCTAssertEqual(model.previewSession.originalURL, original)
        XCTAssertEqual(model.windowRegistry.activeSessions.count, 1, "Welcome must not enter the live-page registry")
        let next = URL(string: "http://127.0.0.1:9/next")!
        model.showPreview(url: next)
        XCTAssertFalse(model.isWelcomeVisible)
        XCTAssertEqual(model.previewSession.originalURL, next)
        XCTAssertFalse(data.isEnabled, "Opening a link must not enable permanent storage")
    }

    func testFirstLinkPreservesAnExistingStoragePreference() {
        defaults.set(true, forKey: SiteDataService.enabledKey)
        let savedData = SiteDataService(defaults: defaults, persistentStore: store)
        let model = AppModel(defaults: defaults, siteData: savedData, discoverTargets: { [] })
        XCTAssertFalse(savedData.hasChosenMode)
        model.showPreview(url: URL(string: "http://127.0.0.1:9/saved")!)
        defer { model.closeAllWindows() }
        XCTAssertTrue(savedData.isEnabled, "Removing the chooser must preserve an existing storage preference")
        XCTAssertTrue(savedData.hasChosenMode)
    }

    func testSettingsNavigationRestoresSplitAndExistingSections() {
        for page in [SettingsPage.sidebar, .browsers, .windows, .search, .sites] {
            defaults.set(page.rawValue, forKey: "settingsPage")
            XCTAssertEqual(AppModel(defaults: defaults, siteData: data).settingsPage, page)
        }
        XCTAssertEqual(SettingsPage.restoring("unknown"), .general)
    }

    func testSettingsSupportLinksFollowTheSystemBrowserInsteadOfThePreferredTarget() async throws {
        let arc = BrowserTarget.browser(name: "Arc", applicationURL: URL(fileURLWithPath: "/Applications/Arc.app"))
        var defaultApplicationURL = Bundle.main.bundleURL
        var systemOpened: [URL] = []
        let browserService = DefaultBrowserService(applicationForURL: { _ in defaultApplicationURL }, openURL: {
            systemOpened.append($0)
            return true
        })
        let model = AppModel(defaults: defaults, siteData: data, defaultBrowserService: browserService, discoverTargets: { [arc] })
        defer { model.closeAllWindows() }
        await model.refreshTargets()
        XCTAssertEqual(model.preferredTarget?.id, arc.id)

        let localSupport = try XCTUnwrap(URL(string: "http://127.0.0.1:9/support"))
        model.openDeveloperLink(localSupport.absoluteString)
        XCTAssertEqual(model.previewSession.originalURL, localSupport)
        XCTAssertTrue(systemOpened.isEmpty)

        defaultApplicationURL = URL(fileURLWithPath: "/Applications/Safari.app")
        let channel = try XCTUnwrap(URL(string: "https://t.me/go_bo"))
        let contact = try XCTUnwrap(URL(string: "https://t.me/go_bo?direct"))
        model.openDeveloperLink(channel.absoluteString)
        model.openDeveloperLink(contact.absoluteString)
        XCTAssertEqual(systemOpened, [channel, contact])
        XCTAssertEqual(model.previewSession.originalURL, localSupport)
    }

    func testExplicitBrowserChoiceSurvivesSortingHidingAndRestart() async {
        let browsers = ["A", "B", "C"].map { BrowserTarget.browser(name: $0, applicationURL: URL(fileURLWithPath: "/Applications/\($0).app")) }
        let model = AppModel(defaults: defaults, siteData: data, discoverTargets: { browsers })
        await model.refreshTargets()
        XCTAssertEqual(model.preferredTargetID, browsers.first?.id)
        model.setPreferredTarget(browsers[2].id)
        model.setSortTargetsByUsage(false)
        XCTAssertEqual(model.preferredTarget?.id, browsers[2].id)
        XCTAssertEqual(model.previewOpenTargets.first?.id, browsers[2].id)
        model.setSortTargetsByUsage(true)
        XCTAssertEqual(model.preferredTarget?.id, browsers[2].id)
        model.setTargetVisible(browsers[2], isVisible: false)
        XCTAssertNotEqual(model.preferredTarget?.id, browsers[2].id)
        model.setTargetVisible(browsers[2], isVisible: true)
        let restored = AppModel(defaults: defaults, siteData: data, discoverTargets: { browsers.reversed() })
        await restored.refreshTargets()
        XCTAssertEqual(restored.preferredTarget?.id, browsers[2].id)
    }

    func testHidingPreviewEndsTemporarySession() async throws {
        let model = AppModel(defaults: defaults, siteData: data, discoverTargets: { [] })
        model.showPreview(url: URL(string: "http://127.0.0.1:9/original")!)
        let oldStore = model.previewSession.websiteDataStore
        await oldStore.httpCookieStore.setCookie(cookie("example.org"))
        model.previewApplicationDidHide()
        XCTAssertFalse(model.previewSession.isActive)
        XCTAssertFalse(oldStore === model.previewSession.websiteDataStore)
        let cookies = await model.previewSession.websiteDataStore.httpCookieStore.allCookies()
        XCTAssertTrue(cookies.isEmpty)
    }

    func testSettingsControllerPreservesUsableSizeAcrossPagesAndReopening() async throws {
        let model = AppModel(defaults: defaults, siteData: data, discoverTargets: { [] })
        let controller = SettingsWindowController(model: model)
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }
        XCTAssertTrue(window.styleMask.contains(.resizable))
        controller.showWindow(nil)
        try await Task.sleep(for: .milliseconds(150))
        window.setContentSize(NSSize(width: 920, height: 720))
        let chosenSize = window.contentLayoutRect.size
        func assertSize(file: StaticString = #filePath, line: UInt = #line) {
            let size = window.contentLayoutRect.size
            XCTAssertEqual(size.width, chosenSize.width, accuracy: 1, file: file, line: line)
            XCTAssertEqual(size.height, chosenSize.height, accuracy: 1, file: file, line: line)
        }
        assertSize()
        for page in SettingsPage.allCases {
            model.settingsPage = page
            controller.showWindow(nil)
            try await Task.sleep(for: .milliseconds(150))
            assertSize()
            XCTAssertGreaterThanOrEqual(window.contentView?.bounds.height ?? 0, chosenSize.height)
        }
        window.close()
        controller.showWindow(nil)
        try await Task.sleep(for: .milliseconds(150))
        assertSize()
        try snapshot(window, name: "settings-real-window")
    }

    func testNativeSettingsToolbarTracksSidebarWithoutSearchOrHistory() async throws {
        let model = AppModel(defaults: defaults, siteData: data, discoverTargets: { [] })
        let controller = SettingsWindowController(model: model)
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }
        controller.showWindow(nil)
        try await Task.sleep(for: .milliseconds(200))
        let split = try XCTUnwrap(window.contentViewController as? SettingsSplitViewController)
        XCTAssertFalse(split.splitViewItems[0].canCollapse)
        let sidebarView = split.splitViewItems[0].viewController.view
        XCTAssertEqual(sidebarView.frame.width, SettingsDesignMetrics.sidebarWidth, accuracy: 1)
        let toolbar = try XCTUnwrap(window.toolbar)
        let divider = try XCTUnwrap(toolbar.items.compactMap { $0 as? NSTrackingSeparatorToolbarItem }.first)
        XCTAssertTrue(divider.splitView === split.splitView)
        XCTAssertFalse(toolbar.items.contains { $0.itemIdentifier == .toggleSidebar })
        XCTAssertFalse(toolbar.items.contains { $0.itemIdentifier.rawValue == "Linklet.Settings.Heading" })
        XCTAssertFalse(toolbar.items.contains { $0.itemIdentifier.rawValue == "Linklet.Settings.Navigation" })
        func hasSearch(_ view: NSView) -> Bool {
            view is NSSearchField || view.subviews.contains(where: hasSearch)
        }
        XCTAssertFalse(hasSearch(sidebarView))
        for page in SettingsPage.allCases {
            model.settingsPage = page
            XCTAssertEqual(window.title, page.title)
        }
    }

    func testMenuRefreshesClipboardOnlyOnOpenAndKeepsHelpGrouped() throws {
        let model = AppModel(defaults: defaults, siteData: data, discoverTargets: { [] })
        model.linkLibrary.setEnabled(true)
        defer { model.hideSidebar(); model.linkLibrary.setEnabled(false) }
        var clipboard = "https://example.org/checkout"
        var reads = 0
        let controller = LinkletMenuBarController(model: model, attachesToStatusBar: false) {
            reads += 1
            return clipboard
        }
        XCTAssertEqual(reads, 0)
        controller.refreshMenu()
        XCTAssertEqual(reads, 1)
        func item(_ name: String) throws -> NSMenuItem {
            try XCTUnwrap(controller.menu.items.first { $0.identifier?.rawValue == "Linklet.Menu." + name })
        }
        XCTAssertTrue(try item("clipboard").isEnabled)
        XCTAssertEqual(try item("clipboard").representedObject as? URL, URL(string: clipboard))
        XCTAssertFalse(try item("windows").isEnabled)
        XCTAssertEqual(try item("search").keyEquivalent, " ")
        let help = try XCTUnwrap(try item("help").submenu)
        XCTAssertEqual(help.items.map { $0.identifier?.rawValue }, ["Linklet.Menu.welcome", "Linklet.Menu.about", "Linklet.Menu.updates"])
        clipboard = "javascript:alert(1)"
        controller.refreshMenu()
        XCTAssertEqual(reads, 2)
        XCTAssertFalse(try item("clipboard").isEnabled)
        XCTAssertNil(try item("clipboard").representedObject)
        for value in ["file:///tmp/private", "text to search", "https:", "linklet://search?q=test"] {
            XCTAssertNil(LinkletMenuBarController.clipboardURL(value))
        }
    }

    func testSettingsStatusDoesNotCreateAWindowAndCloseReleasesItsContent() async throws {
        let model = AppModel(defaults: defaults, siteData: data, discoverTargets: { [] })
        XCTAssertNil(model.settingsWindow)
        XCTAssertFalse(model.hasOpenWindows)
        model.setLanguage(AppLanguage.shared.selection)
        XCTAssertNil(model.settingsWindow, "Status and language reads must not instantiate settings")
        weak var previousContent: NSViewController?
        var savedFrame = NSRect.zero
        autoreleasepool {
            model.showSettings()
            model.settingsWindow?.setContentSize(NSSize(width: 920, height: 720))
            savedFrame = model.settingsWindow?.frame ?? .zero
            previousContent = model.settingsWindow?.contentViewController
            model.settingsWindow?.close()
        }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(model.settingsWindow)
        XCTAssertNil(previousContent, "Closing settings must release the SwiftUI tree and its model subscriptions")
        model.showSettings()
        XCTAssertNotNil(model.settingsWindow)
        XCTAssertEqual(model.settingsWindow?.frame, savedFrame, "Recreating settings must restore the user's chosen size and position")
        model.closeAllWindows()
        XCTAssertNil(model.settingsWindow)
    }

    func testPrivacyOverviewDoesNotFetchWebsiteData() async throws {
        var reads = 0
        let service = SiteDataService(defaults: defaults, persistentStore: store, readRecords: {
            reads += 1
            try? await Task.sleep(for: .milliseconds(80))
            return []
        })
        var discoveries = 0
        let model = AppModel(defaults: defaults, siteData: service, discoverTargets: { discoveries += 1; return [] })
        let controller = SettingsWindowController(model: model)
        defer { controller.close() }
        controller.showWindow(nil)
        for page: SettingsPage in [.sites, .general, .windows, .sites] {
            model.settingsPage = page
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertEqual(reads, 0, "Privacy must not fetch WebKit records or mount their list")
        XCTAssertEqual(discoveries, 0, "Opening unrelated settings must not scan browsers")
        let content = NSHostingController(rootView: WebsiteDataSettingsView(model: model, data: service, close: {}))
        content.sizingOptions = []
        content.view.setFrameSize(NSSize(width: 640, height: 650))
        let child = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 650), styleMask: [.titled], backing: .buffered, defer: false)
        child.isReleasedWhenClosed = false
        child.contentViewController = content
        child.setContentSize(NSSize(width: 640, height: 650))
        child.orderFront(nil)
        defer { child.close() }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(reads, 1, "Only the separate website-data screen should load records")
        try snapshot(child, name: "settings-website-data")
    }

    func testOverlappingWebsiteRefreshesAreCoalescedAndVisitsUseDomainIndex() async throws {
        var reads = 0
        let service = SiteDataService(defaults: defaults, persistentStore: store, readRecords: {
            reads += 1
            try? await Task.sleep(for: .milliseconds(80))
            return []
        })
        async let first: Void = service.refresh()
        async let second: Void = service.refresh()
        async let third: Void = service.refresh()
        _ = await (first, second, third)
        XCTAssertEqual(reads, 1)
        XCTAssertFalse(service.isBusy)
        service.selectModeForPreview(true)
        let now = Date()
        service.recordVisit(URL(string: "https://a.example.org")!, now: now)
        service.recordVisit(URL(string: "https://b.example.org")!, now: now.addingTimeInterval(10))
        XCTAssertEqual(service.lastVisit(for: "EXAMPLE.ORG"), now.addingTimeInterval(10))
        XCTAssertNil(service.lastVisit(for: "notexample.org"))
        service.recordVisit(URL(string: "https://b.example.org")!, now: now.addingTimeInterval(-10))
        XCTAssertEqual(service.lastVisit(for: "example.org"), now, "The cache must invalidate after visits, including a clock rollback")
    }

    func testBrowserDiscoveryForSettingsDoesNotBlockTheMainActor() async throws {
        let probe = SettingsDiscoveryProbe()
        let model = AppModel(defaults: defaults, siteData: data, discoverTargets: { [] },
                             discoverTargetsAsync: { await probe.load() })
        async let first: Void = model.refreshTargets()
        async let second: Void = model.refreshTargets()
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(model.isRefreshingTargets, "MainActor must remain responsive while discovery is pending")
        _ = await (first, second)
        let calls = await probe.calls
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(model.isRefreshingTargets)
        XCTAssertEqual(model.targets.first?.displayName, "Fixture browser")
        await model.refreshTargets()
        let cachedCalls = await probe.calls
        XCTAssertEqual(cachedCalls, 1)
        await model.refreshTargets(force: true)
        let refreshedCalls = await probe.calls
        XCTAssertEqual(refreshedCalls, 2)
    }

    func testStatusIconUsesRequestedMenuBarDimensions() throws {
        let image = try XCTUnwrap(LinkletMenuBarController.statusImage())
        XCTAssertEqual(image.size, NSSize(width: 16, height: 16))
        XCTAssertTrue(image.isTemplate)
    }

    func testMenuActivatesExistingWindowWithoutChangingItsOriginalLink() throws {
        let model = AppModel(defaults: defaults, siteData: data, discoverTargets: { [] })
        let session = model.previewSession
        let original = URL(string: "https://example.org/original")!
        session.load(original)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 440),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close(); session.endSession() }
        model.windowRegistry.register(window, session: session)
        let controller = LinkletMenuBarController(model: model, attachesToStatusBar: false, readClipboard: { nil })
        controller.refreshMenu()
        let root = try XCTUnwrap(controller.menu.items.first { $0.identifier?.rawValue == "Linklet.Menu.windows" })
        XCTAssertTrue(root.isEnabled)
        let submenu = try XCTUnwrap(root.submenu)
        XCTAssertEqual(submenu.items.count, 1)
        XCTAssertEqual(submenu.items[0].representedObject as? UUID, session.windowID)
        model.searchSettings.setPanelDesign(.floating)
        model.openQuickSearch()
        defer { model.closeAllWindows() }
        let search = try XCTUnwrap(model.quickSearchWindow)
        XCTAssertTrue(search.isVisible)
        submenu.performActionForItem(at: 0)
        XCTAssertFalse(search.isVisible)
        XCTAssertEqual(model.windowRegistry.lastActiveWindowID, session.windowID)
        XCTAssertEqual(session.originalURL, original)
        XCTAssertNil(session.webView, "Activating a menu item must not create or reload a WebKit page")
        controller.refreshMenu()
        XCTAssertEqual(controller.menu.items.first { $0.identifier?.rawValue == "Linklet.Menu.windows" }?.submenu?.items.first?.state, .on)
        window.close()
        controller.refreshMenu()
        XCTAssertFalse(try XCTUnwrap(controller.menu.items.first { $0.identifier?.rawValue == "Linklet.Menu.windows" }).isEnabled)
    }

    func testWelcomeModeSetupAppearance() async throws {
        let previousLanguage = AppLanguage.shared.selection
        defer { AppLanguage.shared.set(previousLanguage) }
        let blocker = AdBlockService(defaults: defaults, automaticUpdates: false)
        let model = AppModel(defaults: defaults, siteData: data, adBlockService: blocker, discoverTargets: { [] })
        let size = NSSize(width: 680, height: 590)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for (code, appearance) in [("ru", NSAppearance.Name.aqua), ("en", .darkAqua)] {
            AppLanguage.shared.set(code)
            window.title = L("Welcome to Linklet")
            window.appearance = NSAppearance(named: appearance)
            let host = NSHostingView(rootView: WelcomeView(model: model, initialStep: .setup))
            host.sizingOptions = []
            window.contentView = host
            window.setContentSize(size)
            try await Task.sleep(for: .milliseconds(150))
            try snapshot(window, name: "welcome-mode-\(code)")
        }
        XCTAssertFalse(data.hasChosenMode)
        XCTAssertEqual(model.linkLibrary.historyMode, .session)
    }

    func testSettingsAndOnboardingSnapshots() async throws {
        let previousLanguage = AppLanguage.shared.selection
        defer { AppLanguage.shared.set(previousLanguage) }
        AppLanguage.shared.set("ru")
        let model = AppModel(defaults: defaults, siteData: data)
        await model.refreshTargets()
        await data.setEnabled(true)
        await store.httpCookieStore.setCookie(cookie("example.org"))
        data.recordVisit(URL(string: "https://example.org")!)
        await data.refresh()
        let settingsController = SettingsWindowController(model: model)
        let settingsWindow = try XCTUnwrap(settingsController.window)
        defer { settingsWindow.close() }
        for code in ["ru", "en"] {
            AppLanguage.shared.set(code)
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                settingsWindow.appearance = NSAppearance(named: appearance)
                for page in SettingsPage.allCases {
                    model.settingsPage = page
                    settingsWindow.setContentSize(code == "ru" ? NSSize(width: 900, height: 720) : settingsWindow.contentMinSize)
                    settingsController.showWindow(nil)
                    NSApp.activate(ignoringOtherApps: true)
                    settingsWindow.makeKeyAndOrderFront(nil)
                    settingsWindow.makeFirstResponder(nil)
                    try await Task.sleep(for: .milliseconds(250))
                    try snapshot(settingsWindow, name: "settings-\(page.rawValue)-\(code)-\(appearance.rawValue)")
                }
            }
        }
        settingsWindow.close()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 650), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: .aqua)
        for code in ["ru", "en"] {
            AppLanguage.shared.set(code)
            for step in WelcomeStep.allCases {
                let welcomeHost = NSHostingView(rootView: WelcomeView(model: model, initialStep: step))
                welcomeHost.sizingOptions = []
                window.contentView = welcomeHost
                window.setContentSize(NSSize(width: 760, height: 650))
                try await Task.sleep(for: .milliseconds(150))
                try snapshot(window, name: "welcome-\(step.rawValue)-\(code)")
            }
        }
        AppLanguage.shared.set("ru")
        window.appearance = NSAppearance(named: .darkAqua)
        let darkWelcome = NSHostingView(rootView: WelcomeView(model: model))
        darkWelcome.sizingOptions = []
        window.contentView = darkWelcome
        window.setContentSize(NSSize(width: 680, height: 590))
        try await Task.sleep(for: .milliseconds(150))
        try snapshot(window, name: "welcome-0-ru-dark")
        window.appearance = NSAppearance(named: .aqua)
        let supportHost = NSHostingView(rootView: SupportDevelopmentView()
            .frame(width: 480, height: 410)
            .background(Color(nsColor: .windowBackgroundColor)))
        supportHost.sizingOptions = []
        window.contentView = supportHost
        window.setContentSize(NSSize(width: 480, height: 410))
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(250))
        try snapshot(window, name: "support")
    }

    private func snapshot(_ window: NSWindow, name: String) throws {
        let view = try XCTUnwrap(window.contentView?.superview ?? window.contentView)
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: "/tmp/linklet-\(name).png"))
    }
}

private actor SettingsDiscoveryProbe {
    private(set) var calls = 0
    func load() async -> [BrowserTarget] {
        calls += 1
        try? await Task.sleep(for: .milliseconds(100))
        return [.browser(name: "Fixture browser", applicationURL: URL(fileURLWithPath: "/Applications/Fixture.app"))]
    }
}
