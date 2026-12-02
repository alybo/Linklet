import AppKit
import Combine
import ServiceManagement
import WebKit

enum PreviewWindowBehavior: String, CaseIterable, Identifiable {
    case hide
    case keepOpen
    case stayOnTop

    var id: Self { self }

    var title: String {
        switch self {
        case .hide: return L("Close previews")
        case .keepOpen: return L("Keep open")
        case .stayOnTop: return L("Keep on top")
        }
    }

    var detail: String {
        switch self {
        case .hide: return L("Preview windows close when you switch to another app.")
        case .keepOpen: return L("Preview windows stay open. Other windows can appear in front of them.")
        case .stayOnTop: return L("Preview windows stay visible above other apps.")
        }
    }
}

enum WelcomeMode: CaseIterable, Identifiable {
    case quickPreview, browser

    var id: Self { self }
    var title: String { L(self == .browser ? "Browser Mode" : "Quick Preview") }
}

@MainActor
final class AppModel: ObservableObject {
    private enum PreferenceKey {
        static let showsFullURL = "showsFullURL"
        static let showsOpenInButton = "showsOpenInButton"
        static let opensBrowserMenuOnHover = "opensBrowserMenuOnHover"
        static let sortsTargetsByUsage = "sortsTargetsByUsage"
        static let hiddenTargetIDs = "hiddenTargetIDs"
        static let targetUsageCounts = "targetUsageCounts"
        static let keepsPreviewVisibleWhenInactive = "keepsPreviewVisibleWhenInactive"
        static let keepsPreviewAboveOtherWindows = "keepsPreviewAboveOtherWindows"
        static let opensLinksInNewWindows = "opensLinksInNewWindows"
        static let preferredTargetID = "preferredTargetID"
    }

    @Published var settingsPage: SettingsPage {
        didSet { defaults.set(settingsPage.rawValue, forKey: "settingsPage") }
    }
    @Published private(set) var isWelcomeVisible = false
    @Published private var manualTargetOrder: [String]
    @Published private(set) var preferredTargetID: String?
    let searchSettings: SearchSettings
    let linkLibrary: LinkLibrary
    let siteData: SiteDataService
    let windowGeometry: WindowGeometryService
    let windowRegistry: BrowserWindowRegistry

    @Published private(set) var targets: [BrowserTarget] = []
    @Published private(set) var isRefreshingTargets = false
    @Published private(set) var isDefaultBrowser = false
    @Published private(set) var isMakingDefaultBrowser = false
    @Published private(set) var isLaunchAtLoginEnabled = false
    @Published private(set) var showsFullURL: Bool
    @Published private(set) var showsOpenInButton: Bool
    @Published private(set) var opensBrowserMenuOnHover: Bool
    @Published private(set) var sortsTargetsByUsage: Bool
    @Published private(set) var keepsPreviewVisibleWhenInactive: Bool
    @Published private(set) var keepsPreviewAboveOtherWindows: Bool
    @Published private(set) var opensLinksInNewWindows: Bool
    @Published var statusMessage: String?

    @Published private var hiddenTargetIDs: Set<String>
    @Published private var targetUsageCounts: [String: Int]

    let previewSession: PreviewSession
    let appUpdates = AppUpdateService()
    let adBlockService: AdBlockService
    @Published private(set) var isAdBlockingEnabled: Bool

    private let defaults: UserDefaults
    private let discoverTargets: @MainActor () async -> [BrowserTarget]
    private var discoveryTask: Task<Void, Never>?
    private var didDiscoverTargets = false
    private let launchService = BrowserLaunchService()
    private let defaultBrowserService: DefaultBrowserService
    private(set) lazy var panelFullscreenPolicy = PanelFullscreenPolicy(library: linkLibrary)
    private var ownedPreviewWindowController: PreviewWindowController?
    private var previewWindowController: PreviewWindowController {
        if let ownedPreviewWindowController { return ownedPreviewWindowController }
        let controller = PreviewWindowController(model: self)
        ownedPreviewWindowController = controller
        return controller
    }
    private weak var searchOwner: AppModel?
    private var ownedSearchWindowController: SearchWindowController?
    private var searchWindowController: SearchWindowController {
        if let searchOwner { return searchOwner.searchWindowController }
        if let ownedSearchWindowController { return ownedSearchWindowController }
        let controller = SearchWindowController(settings: searchSettings, fullscreenPolicy: panelFullscreenPolicy) { [weak self] url in
            self?.showPreview(url: url)
        }
        ownedSearchWindowController = controller
        return controller
    }
    var quickSearchWindow: NSWindow? { (searchOwner ?? self).ownedSearchWindowController?.window }
    private var ownedSidebarWindowController: SidebarWindowController?
    private var sidebarWindowController: SidebarWindowController {
        if let ownedSidebarWindowController { return ownedSidebarWindowController }
        let controller = SidebarWindowController(model: self)
        ownedSidebarWindowController = controller
        return controller
    }
    private var settingsWindowController: SettingsWindowController?
    var settingsWindow: NSWindow? { settingsWindowController?.window }
    private lazy var welcomeWindowController = WelcomeWindowController(model: self)
    private var childPreviewModels: [AppModel] = []
    private var onPreviewClosed: (() -> Void)?
    // Child preview models report Dock state to the coordinator that owns all windows.
    private var dockVisibilityHandler: (() -> Void)?
    private var sidebarActionHandler: (() -> Void)?
    private var windowObservations = Set<AnyCancellable>()
    var downloads: DownloadManager { windowRegistry.downloads }

    init(
        defaults: UserDefaults = .standard,
        siteData: SiteDataService? = nil,
        windowGeometry: WindowGeometryService? = nil,
        searchSettings: SearchSettings? = nil,
        linkLibrary: LinkLibrary? = nil,
        windowRegistry: BrowserWindowRegistry? = nil,
        adBlockService: AdBlockService? = nil,
        pageTranslation: PageTranslationController? = nil,
        defaultBrowserService: DefaultBrowserService = DefaultBrowserService(),
        discoverTargets: (() -> [BrowserTarget])? = nil,
        discoverTargetsAsync: (@Sendable () async -> [BrowserTarget])? = nil
    ) {
        self.defaults = defaults
        self.defaultBrowserService = defaultBrowserService
        self.searchSettings = searchSettings ?? SearchSettings(defaults: defaults)
        self.linkLibrary = linkLibrary ?? LinkLibrary(defaults: defaults)
        if let discoverTargetsAsync {
            self.discoverTargets = discoverTargetsAsync
        } else if let discoverTargets {
            self.discoverTargets = { discoverTargets() }
        } else {
            self.discoverTargets = {
                await Task.detached(priority: .utility) { BrowserDiscoveryService().discoverTargets() }.value
            }
        }
        settingsPage = SettingsPage.restoring(defaults.string(forKey: "settingsPage"))
        manualTargetOrder = defaults.stringArray(forKey: "manualTargetOrder") ?? []
        preferredTargetID = defaults.string(forKey: PreferenceKey.preferredTargetID)
        let data = siteData ?? SiteDataService(defaults: defaults)
        self.siteData = data
        self.windowGeometry = windowGeometry ?? WindowGeometryService(defaults: defaults)
        let registry = windowRegistry ?? BrowserWindowRegistry(downloads: DownloadManager(defaults: defaults))
        self.windowRegistry = registry
        let blocker = adBlockService ?? AdBlockService(defaults: defaults)
        self.adBlockService = blocker
        previewSession = PreviewSession(adBlockService: blocker, siteData: data, windowRegistry: registry,
                                        translationPreferences: PageTranslationPreferences(defaults: defaults), pageTranslation: pageTranslation)
        isAdBlockingEnabled = blocker.isEnabled
        showsFullURL = defaults.bool(forKey: PreferenceKey.showsFullURL)
        showsOpenInButton = defaults.bool(forKey: PreferenceKey.showsOpenInButton)
        opensBrowserMenuOnHover = defaults.bool(forKey: PreferenceKey.opensBrowserMenuOnHover)
        sortsTargetsByUsage = Self.bool(
            in: defaults,
            forKey: PreferenceKey.sortsTargetsByUsage,
            defaultValue: true
        )
        keepsPreviewVisibleWhenInactive = Self.bool(
            in: defaults,
            forKey: PreferenceKey.keepsPreviewVisibleWhenInactive,
            defaultValue: false
        )
        keepsPreviewAboveOtherWindows = Self.bool(
            in: defaults,
            forKey: PreferenceKey.keepsPreviewAboveOtherWindows,
            defaultValue: false
        )
        opensLinksInNewWindows = defaults.bool(forKey: PreferenceKey.opensLinksInNewWindows)
        hiddenTargetIDs = Set(defaults.stringArray(forKey: PreferenceKey.hiddenTargetIDs) ?? [])
        targetUsageCounts = (defaults.dictionary(forKey: PreferenceKey.targetUsageCounts) ?? [:])
            .reduce(into: [:]) { result, item in
                if let count = item.value as? NSNumber {
                    result[item.key] = count.intValue
                }
            }
        self.linkLibrary.bind(to: self.searchSettings)
        previewSession.onContinueInBrowser = { [weak self] in
            guard let self, let target = self.preferredTarget else { return }
            self.openOriginalURL(in: target)
        }
        previewSession.siteIconSettings = self.searchSettings
        previewSession.history = self.linkLibrary
        previewSession.makePopup = { [weak self] configuration, parent, features in
            WebPopupWindowController(configuration: configuration, parent: parent, features: features, model: self)
        }
        registry.$windows.map { !$0.isEmpty }.removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.updateDockVisibilitySoon() }.store(in: &windowObservations)
        registry.downloads.$activeCount.removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.updateDockVisibilitySoon() }.store(in: &windowObservations)
    }

    var manuallyOrderedTargets: [BrowserTarget] {
        targets.sorted { lhs, rhs in
            let left = manualTargetOrder.firstIndex(of: lhs.id) ?? Int.max
            let right = manualTargetOrder.firstIndex(of: rhs.id) ?? Int.max
            if left != right { return left < right }
            return (targets.firstIndex(of: lhs) ?? 0) < (targets.firstIndex(of: rhs) ?? 0)
        }
    }

    var orderedTargets: [BrowserTarget] {
        let manual = manuallyOrderedTargets
        guard sortsTargetsByUsage else { return manual }
        return manual.enumerated().sorted {
            let left = targetUsageCount($0.element), right = targetUsageCount($1.element)
            return left == right ? $0.offset < $1.offset : left > right
        }.map(\.element)
    }

    var visibleTargets: [BrowserTarget] { orderedTargets.filter { isTargetVisible($0) } }

    func moveTarget(_ id: String, before destination: String?) {
        guard !sortsTargetsByUsage, id != destination else { return }
        var ids = manuallyOrderedTargets.map(\.id)
        guard ids.contains(id) else { return }
        ids.removeAll { $0 == id }
        let position = destination.flatMap { ids.firstIndex(of: $0) } ?? ids.endIndex
        ids.insert(id, at: position)
        manualTargetOrder = ids
        defaults.set(ids, forKey: "manualTargetOrder")
    }

    func moveTarget(_ id: String, offset: Int) {
        var ids = manuallyOrderedTargets.map(\.id)
        guard !sortsTargetsByUsage, let index = ids.firstIndex(of: id),
              ids.indices.contains(index + offset) else { return }
        ids.swapAt(index, index + offset)
        manualTargetOrder = ids
        defaults.set(ids, forKey: "manualTargetOrder")
    }

    var preferredTarget: BrowserTarget? {
        visibleTargets.first { $0.id == preferredTargetID } ?? visibleTargets.first
    }

    func setPreferredTarget(_ id: String) {
        guard visibleTargets.contains(where: { $0.id == id }) else { return }
        allPreviewModels.forEach { $0.preferredTargetID = id }
        defaults.set(id, forKey: PreferenceKey.preferredTargetID)
    }

    var previewWindowBehavior: PreviewWindowBehavior {
        if !keepsPreviewVisibleWhenInactive { return .hide }
        return keepsPreviewAboveOtherWindows ? .stayOnTop : .keepOpen
    }

    func setPreviewWindowBehavior(_ behavior: PreviewWindowBehavior) {
        // Retain the existing preference keys so previous settings migrate naturally.
        setKeepsPreviewAboveOtherWindows(behavior == .stayOnTop)
        setKeepsPreviewVisibleWhenInactive(behavior != .hide)
    }

    var previewOpenTargets: [BrowserTarget] {
        guard let preferredTarget else { return [] }
        return [preferredTarget] + visibleTargets.filter { $0.id != preferredTarget.id }
    }

    func refreshTargets(force: Bool = false) async {
        if let searchOwner { await searchOwner.refreshTargets(force: force); return }
        if let discoveryTask { await discoveryTask.value; return }
        guard force || !didDiscoverTargets else { return }
        for preview in allPreviewModels { preview.isRefreshingTargets = true }
        let task = Task { [weak self, discoverTargets] in
            let found = await discoverTargets()
            guard let self else { return }
            self.applyDiscoveredTargets(found)
            self.didDiscoverTargets = true
            self.discoveryTask = nil
            for preview in self.allPreviewModels { preview.isRefreshingTargets = false }
        }
        discoveryTask = task
        await task.value
    }

    private func applyDiscoveredTargets(_ found: [BrowserTarget]) {
        for preview in allPreviewModels where preview.targets != found { preview.targets = found }
        let newIDs = targets.map(\.id).filter { !manualTargetOrder.contains($0) }
        if !newIDs.isEmpty {
            manualTargetOrder.append(contentsOf: newIDs)
            childPreviewModels.forEach { $0.manualTargetOrder = manualTargetOrder }
            defaults.set(manualTargetOrder, forKey: "manualTargetOrder")
        }
        // Preserve the effective browser when migrating from usage-based ordering.
        // Future menu sorting must not silently change the primary action.
        if preferredTargetID == nil, let target = visibleTargets.first {
            setPreferredTarget(target.id)
        }
        refreshDefaultBrowserStatus()
        isLaunchAtLoginEnabled = SMAppService.mainApp.status == .enabled
    }

    func startSearchShortcut() {
        // Prepare the panel and the notch's pointer monitoring once.
        searchWindowController.startNotchHover()
        searchSettings.start { [weak self] in self?.toggleSearch() }
    }

    func startSidebar() { _ = sidebarWindowController }
    var isSidebarPresented: Bool { sidebarWindowController.isPresented }
    func showSidebar() { sidebarWindowController.show() }
    func hideSidebar() { sidebarWindowController.hide() }
    func toggleSidebar() {
        if let sidebarActionHandler { sidebarActionHandler() }
        else { sidebarWindowController.toggle() }
    }

    func showDownloads() { sidebarWindowController.showDownloads() }

    func toggleSearch() {
        guard searchSettings.isEnabled else { return }
        searchWindowController.toggle()
    }

    func openQuickSearch() {
        guard searchSettings.isEnabled else { return }
        closeWelcome()
        searchWindowController.present()
    }

    func handleIncoming(urls: [URL], returnFocusTo source: NSRunningApplication? = nil) {
        let destinations = urls.lazy.compactMap { url -> URL? in
            if let query = SearchRequest.query(from: url) { return self.searchSettings.engine.searchURL(for: query) }
            return URLPolicy.canPreview(url) ? url : nil
        }
        guard let first = destinations.first else {
            statusMessage = L("Linklet received no previewable web links.")
            return
        }
        showPreview(url: first, returnFocusTo: source)
        if opensLinksInNewWindows {
            for url in destinations.dropFirst() { showPreviewInNewWindow(url: url, returnFocusTo: source) }
        }
    }

    func showPreview(url: URL, restoring position: PagePosition? = nil, returnFocusTo source: NSRunningApplication? = nil) {
        guard URLPolicy.canPreview(url) else { return }
        prepareForWebPreview()
        // A first link opens immediately with temporary data; persistence remains opt-in.
        if !siteData.hasChosenMode { siteData.markModeChosen() }
        if opensLinksInNewWindows, hasVisiblePreviewWindow {
            showPreviewInNewWindow(url: url, restoring: position, returnFocusTo: source)
            return
        }
        previewSession.endSession(resetTemporaryData: false)
        previewWindowController.show(url: url, restoring: position, returnFocusTo: source)
    }

    func showRecentLink(_ link: RecentLink) {
        guard let url = link.url else { return }
        showPreview(url: url, restoring: link.position)
    }

    func restoreClosedWindow() {
        guard let closed = windowRegistry.takeLastClosedWindow() else { return }
        prepareForWebPreview()
        if !siteData.hasChosenMode { siteData.markModeChosen() }
        showPreviewInNewWindow(url: closed.url, restoring: closed.position)
    }

    private func prepareForWebPreview() {
        closeWelcome()
        dismissTransientPanels()
    }

    private func dismissTransientPanels(from sidebar: SidebarWindowController? = nil) {
        let owner = searchOwner ?? self
        owner.ownedSearchWindowController?.dismissForWebPreview()
        (sidebar ?? owner.ownedSidebarWindowController)?.dismissForWebPreview()
    }

    func activatePreviewWindow(_ id: UUID, from sidebar: SidebarWindowController? = nil) {
        dismissTransientPanels(from: sidebar)
        windowRegistry.activate(id)
    }

    func previewDidEnd() {
        previewSession.endSession()
        onPreviewClosed?()
        updateDockVisibilitySoon()
        if onPreviewClosed == nil { focusRemainingPreviewWindowSoon() }
    }

    func previewWindowDidClose(_ controller: PreviewWindowController) {
        guard ownedPreviewWindowController === controller else { return }
        ownedPreviewWindowController = nil
        previewDidEnd()
    }

    func startSiteDataMaintenance() {
        siteData.startBackgroundMaintenance()
    }

    func previewApplicationDidHide() {
        if !keepsPreviewVisibleWhenInactive || NSApp.isHidden {
            closeAllPreviewWindows()
        }
    }

    func setSavesSiteData(_ enabled: Bool) async {
        closeAllPreviewWindows()
        await siteData.setEnabled(enabled)
    }

    func applyWelcomeMode(_ mode: WelcomeMode) async {
        let isBrowserMode = mode == .browser
        linkLibrary.setHistoryMode(isBrowserMode ? .saved : .disabled)
        setOpensLinksInNewWindows(isBrowserMode)
        setPreviewWindowBehavior(isBrowserMode ? .keepOpen : .hide)
        if siteData.isEnabled == isBrowserMode {
            siteData.markModeChosen()
        } else {
            await setSavesSiteData(isBrowserMode)
        }
    }

    var currentWelcomeMode: WelcomeMode? {
        switch (linkLibrary.historyMode, siteData.isEnabled, opensLinksInNewWindows, previewWindowBehavior) {
        case (.disabled, false, false, .hide): return .quickPreview
        case (.saved, true, true, .keepOpen): return .browser
        default: return nil
        }
    }

    func deleteSiteData(_ record: WKWebsiteDataRecord?) async {
        closeAllPreviewWindows()
        await siteData.delete(record)
    }

    func openOriginalURL(in target: BrowserTarget, session: PreviewSession? = nil) {
        let source = session ?? previewSession
        guard let url = source.originalURL else { return }
        let navigationID = source.navigationID

        launchService.open(url, in: target) { [weak self, weak source] error in
            guard let self, let source, source.isActive, source.navigationID == navigationID else { return }
            if let error {
                self.statusMessage = error.localizedDescription
                source.errorMessage = error.localizedDescription
            } else {
                self.recordUsage(of: target)
                self.windowRegistry.close(source.windowID)
            }
        }
    }

    func makeDefaultBrowser() {
        guard !isMakingDefaultBrowser else { return }
        isMakingDefaultBrowser = true
        Task {
            defer { isMakingDefaultBrowser = false }
            do {
                try await defaultBrowserService.makeLinkletDefault()
                refreshDefaultBrowserStatus()
                statusMessage = isDefaultBrowser
                    ? L("Linklet is now your default link handler.")
                    : L("macOS has not confirmed the default browser change yet.")
            } catch {
                statusMessage = error.localizedDescription
            }
        }
    }

    func setLaunchAtLogin(_ isEnabled: Bool) {
        do {
            if isEnabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            isLaunchAtLoginEnabled = SMAppService.mainApp.status == .enabled
            statusMessage = isLaunchAtLoginEnabled
                ? L("Linklet will stay ready after you sign in.")
                : L("Launch at login is turned off.")
        } catch {
            isLaunchAtLoginEnabled = SMAppService.mainApp.status == .enabled
            statusMessage = error.localizedDescription
        }
    }

    func setAdBlockingEnabled(_ enabled: Bool) {
        isAdBlockingEnabled = enabled
        adBlockService.setEnabled(enabled)
        Task { @MainActor [weak self] in
            guard let self else { return }
            await adBlockService.waitForPolicyUpdate()
            if let error = adBlockService.errorMessage { statusMessage = error; return }
            // Keep the WKWebView, back/forward list, popup opener and original URL.
            windowRegistry.activeSessions.forEach { $0.reload() }
        }
    }

    func setShowsFullURL(_ enabled: Bool) {
        showsFullURL = enabled
        defaults.set(enabled, forKey: PreferenceKey.showsFullURL)
    }

    func setShowsOpenInButton(_ enabled: Bool) {
        allPreviewModels.forEach { $0.showsOpenInButton = enabled }
        defaults.set(enabled, forKey: PreferenceKey.showsOpenInButton)
    }

    func setOpensBrowserMenuOnHover(_ enabled: Bool) {
        allPreviewModels.forEach { $0.opensBrowserMenuOnHover = enabled }
        defaults.set(enabled, forKey: PreferenceKey.opensBrowserMenuOnHover)
    }

    func setOpensLinksInNewWindows(_ enabled: Bool) {
        opensLinksInNewWindows = enabled
        defaults.set(enabled, forKey: PreferenceKey.opensLinksInNewWindows)
    }

    func setSortTargetsByUsage(_ enabled: Bool) {
        sortsTargetsByUsage = enabled
        defaults.set(enabled, forKey: PreferenceKey.sortsTargetsByUsage)
    }

    func isTargetVisible(_ target: BrowserTarget) -> Bool {
        !hiddenTargetIDs.contains(target.id)
    }

    func setTargetVisible(_ target: BrowserTarget, isVisible: Bool) {
        if isVisible {
            hiddenTargetIDs.remove(target.id)
        } else {
            hiddenTargetIDs.insert(target.id)
        }
        defaults.set(hiddenTargetIDs.sorted(), forKey: PreferenceKey.hiddenTargetIDs)
    }

    func targetUsageCount(_ target: BrowserTarget) -> Int {
        targetUsageCounts[target.id, default: 0]
    }

    func resetTargetUsage() {
        targetUsageCounts = [:]
        defaults.removeObject(forKey: PreferenceKey.targetUsageCounts)
    }

    func setKeepsPreviewVisibleWhenInactive(_ enabled: Bool) {
        allPreviewModels.forEach { $0.keepsPreviewVisibleWhenInactive = enabled }
        defaults.set(enabled, forKey: PreferenceKey.keepsPreviewVisibleWhenInactive)
    }

    func setKeepsPreviewAboveOtherWindows(_ enabled: Bool) {
        allPreviewModels.forEach { $0.keepsPreviewAboveOtherWindows = enabled }
        defaults.set(enabled, forKey: PreferenceKey.keepsPreviewAboveOtherWindows)
    }

    func showWelcomeIfNeeded() {
        guard !defaults.bool(forKey: "hasShownWelcome"), !windowRegistry.hasWindows,
              previewSession.currentURL == nil else { return }
        showWelcome()
    }

    func showWelcome() {
        refreshDefaultBrowserStatus()
        isWelcomeVisible = true
        welcomeWindowController.present()
        defaults.set(true, forKey: "hasShownWelcome")
        updateDockVisibilitySoon()
    }

    func closeWelcome() {
        guard isWelcomeVisible else { return }
        welcomeWindowController.close()
        welcomeDidClose()
    }

    func welcomeDidClose() {
        isWelcomeVisible = false
        updateDockVisibilitySoon()
    }

    func refreshDefaultBrowserStatus() {
        isDefaultBrowser = defaultBrowserService.isLinkletDefault()
        allPreviewModels.forEach { $0.previewSession.updateWelcomeStatus(isDefault: isDefaultBrowser) }
    }

    func setLanguage(_ selection: String) {
        AppLanguage.shared.set(selection)
        statusMessage = nil
        allPreviewModels.forEach { $0.previewSession.errorMessage = nil }
        settingsWindowController?.window?.title = settingsPage.title
        if isWelcomeVisible { welcomeWindowController.window?.title = L("Welcome to Linklet") }
        for preview in allPreviewModels where preview.previewSession.isWelcome {
            preview.previewSession.showWelcome(isDefault: isDefaultBrowser)
        }
        objectWillChange.send()
    }

    func showSettings(page: SettingsPage? = nil) {
        closeWelcome()
        searchWindowController.close()
        if let page { settingsPage = page }
        makeAppVisibleInDock()
        let controller: SettingsWindowController
        if let existing = settingsWindowController { controller = existing }
        else {
            controller = SettingsWindowController(model: self)
            settingsWindowController = controller
        }
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        controller.window?.makeKeyAndOrderFront(nil)
        updateDockVisibilitySoon()
    }

    func settingsDidClose(_ controller: SettingsWindowController) {
        if settingsWindowController === controller { settingsWindowController = nil }
        updateDockVisibilitySoon()
    }

    func openDeveloperLink(_ address: String) {
        guard let url = URL(string: address), URLPolicy.canPreview(url) else { return }
        if defaultBrowserService.isLinkletDefault(for: url) {
            showPreview(url: url)
        } else if !defaultBrowserService.open(url) {
            statusMessage = L("Couldn't open the page")
        }
    }

    func savedWindowFrame(for url: URL) -> NSRect? {
        windowGeometry.frame(for: url)
    }

    func saveWindowFrame(_ frame: NSRect) {
        guard let url = previewSession.currentURL else { return }
        windowGeometry.save(frame, for: url)
    }

    func closeAllWindows() {
        dismissTransientPanels()
        closeWelcome()
        closeAllPreviewWindows()
        settingsWindowController?.close()
        updateDockVisibilitySoon()
    }

    var hasOpenWindows: Bool {
        windowRegistry.hasWindows || isWelcomeVisible || settingsWindowController?.window?.isVisible == true
    }

    private func recordUsage(of target: BrowserTarget) {
        targetUsageCounts[target.id, default: 0] += 1
        defaults.set(targetUsageCounts, forKey: PreferenceKey.targetUsageCounts)
    }

    private var allPreviewModels: [AppModel] { [self] + childPreviewModels }

    private var hasVisiblePreviewWindow: Bool {
        windowRegistry.hasVisibleWindows
    }

    private func showPreviewInNewWindow(url: URL, restoring position: PagePosition? = nil,
                                        returnFocusTo source: NSRunningApplication? = nil) {
        let referenceFrame = windowRegistry.lastVisibleFrame(on: PreviewWindowAppearance.screenAtPointer)
        let child = AppModel(
            defaults: defaults,
            siteData: siteData,
            windowGeometry: windowGeometry,
            searchSettings: searchSettings,
            linkLibrary: linkLibrary,
            windowRegistry: windowRegistry,
            adBlockService: adBlockService
        )
        child.searchOwner = self
        child.targets = targets
        child.isDefaultBrowser = isDefaultBrowser
        child.isRefreshingTargets = isRefreshingTargets
        if let referenceFrame {
            child.previewWindowController.positionInitially(after: referenceFrame)
        }
        child.sidebarActionHandler = { [weak self] in self?.toggleSidebar() }
        child.dockVisibilityHandler = { [weak self] in self?.updateDockVisibilitySoon() }
        child.onPreviewClosed = { [weak self, weak child] in
            guard let self, let child else { return }
            self.childPreviewModels.removeAll { $0 === child }
            self.updateDockVisibilitySoon()
            self.focusRemainingPreviewWindowSoon()
        }
        childPreviewModels.append(child)
        // This destination shares the registry with already visible pages. Present
        // it directly instead of routing it through the new-window decision again.
        child.previewWindowController.show(url: url, restoring: position, returnFocusTo: source)
    }

    private func closeAllPreviewWindows() {
        windowRegistry.closeAll()
    }

    func updateDockVisibilitySoon() {
        if let dockVisibilityHandler {
            dockVisibilityHandler()
            return
        }
        DispatchQueue.main.async { [weak self] in self?.updateDockVisibility() }
    }

    func makeAppVisibleInDock() {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
    }

    private func focusRemainingPreviewWindowSoon() {
        guard !windowRegistry.isClosingFromSidebar else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, NSApp.isActive, NSApp.keyWindow == nil else { return }
            self.windowRegistry.activateLastWindow()
        }
    }

    private func updateDockVisibility() {
        let policy: NSApplication.ActivationPolicy = hasOpenWindows || downloads.hasActiveDownloads ? .regular : .accessory
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    private static func bool(
        in defaults: UserDefaults,
        forKey key: String,
        defaultValue: Bool
    ) -> Bool {
        defaults.object(forKey: key) == nil ? defaultValue : defaults.bool(forKey: key)
    }
}
