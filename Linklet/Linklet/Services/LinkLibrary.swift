import Foundation

struct BookmarkFolder: Codable, Equatable, Identifiable {
    let id: UUID
    var name: String
}

struct PagePosition: Codable, Equatable {
    let x: Double
    let y: Double
    static let top = PagePosition(x: 0, y: 0)
    var isValid: Bool { x.isFinite && y.isFinite && abs(x) < 100_000_000 && y >= 0 && y < 100_000_000 }
}

struct RecentLink: Codable, Equatable, Identifiable {
    let id: UUID
    let address: String
    var title: String
    var openedAt: Date
    var position: PagePosition? = nil
    var url: URL? { URL(string: address).flatMap { URLPolicy.canPreview($0) ? $0 : nil } }
}

enum SidebarSection: String, Codable, CaseIterable, Identifiable {
    case open, bookmarks, recent, downloads
    var id: String { rawValue }
    var title: String {
        switch self {
        case .open: return L("Open windows")
        case .bookmarks: return L("Favorites")
        case .recent: return L("Recent links")
        case .downloads: return L("Downloads")
        }
    }
    var symbol: String {
        switch self {
        case .open: return "rectangle.on.rectangle"
        case .bookmarks: return "star"
        case .recent: return "clock.arrow.circlepath"
        case .downloads: return "arrow.down.circle"
        }
    }
}

enum SidebarAppearance: String, CaseIterable, Identifiable {
    case glass, black
    var id: String { rawValue }
    var title: String { self == .glass ? L("Glass") : L("Black") }
    static var supportsGlass: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }
}

enum BrowsingHistoryMode: CaseIterable, Identifiable {
    case disabled, session, saved

    var id: Self { self }

    var title: String {
        switch self {
        case .disabled: L("Don't record")
        case .session: L("Until quitting Linklet")
        case .saved: L("Keep on this Mac")
        }
    }

    var detail: String {
        switch self {
        case .disabled: L("Linklet does not record visited pages.")
        case .session: L("History is kept until you quit Linklet. This setting does not affect website sign-ins.")
        case .saved: L("History is kept on this Mac after you quit Linklet. Turning this off deletes saved history.")
        }
    }
}

/// Bookmarks are independent of how browsing history is recorded.
@MainActor
final class LinkLibrary: ObservableObject {
    static let recentLimit = 200
    @Published private(set) var isEnabled: Bool
    @Published private(set) var historyMode: BrowsingHistoryMode
    var savesHistory: Bool { historyMode == .saved }
    @Published private(set) var showsRevealIndicator: Bool
    @Published private(set) var hidesInFullScreen: Bool
    @Published private(set) var showsSidebarSearch: Bool
    @Published private(set) var sidebarWidth: Double
    @Published private(set) var edgeOpenDelay: TimeInterval
    @Published private(set) var sidebarAppearance: SidebarAppearance
    @Published private(set) var isHistoryClearPending = false
    @Published private(set) var pendingHistoryMode: BrowsingHistoryMode?
    @Published private(set) var folders: [BookmarkFolder]
    @Published private(set) var folderAssignments: [String: UUID]
    @Published private(set) var recentLinks: [RecentLink]
    @Published private(set) var expandedFolderIDs: Set<UUID> {
        didSet {
            guard expandedFolderIDs != oldValue else { return }
            defaults.set(expandedFolderIDs.map(\.uuidString).sorted(), forKey: "bookmarkExpandedFolderIDs")
        }
    }
    @Published private(set) var sectionOrder: [SidebarSection]
    @Published private(set) var expandedSections: Set<SidebarSection>
    @Published private(set) var recentDisplayLimit = 10
    var visibleRecentLinks: [RecentLink] { Array(recentLinks.prefix(recentDisplayLimit)) }
    var hasMoreRecentLinks: Bool { recentLinks.count > recentDisplayLimit }
    @Published var shortcutError: String?
    @Published private(set) var rootOrder: [UUID]
    private weak var settings: SearchSettings?
    private let defaults: UserDefaults
    private var historySave: Task<Void, Never>?
    private var historyNeedsSave = false
    private(set) var historyRevision = 0

    init(defaults: UserDefaults) {
        self.defaults = defaults
        var savedOrder = Self.read([SidebarSection].self, key: "sidebarSectionOrder", defaults: defaults) ?? SidebarSection.allCases
        // Add the live section above existing sections without resetting their order.
        if !savedOrder.contains(.open) { savedOrder.insert(.open, at: 0) }
        var seen = Set<SidebarSection>()
        sectionOrder = (savedOrder + SidebarSection.allCases).filter { seen.insert($0).inserted }
        expandedSections = Set(SidebarSection.allCases.filter { defaults.object(forKey: "sidebarExpanded.\($0.rawValue)") as? Bool ?? true })
        let savedWidth = defaults.object(forKey: "sidebarWidth") as? Double ?? 300
        sidebarWidth = savedWidth.isFinite && savedWidth > 0 ? savedWidth : 300
        showsSidebarSearch = defaults.bool(forKey: "sidebarShowsSearch")
        isEnabled = defaults.object(forKey: "sidebarEnabled") as? Bool ?? true
        sidebarAppearance = defaults.string(forKey: "sidebarAppearance").flatMap(SidebarAppearance.init(rawValue:))
            ?? (SidebarAppearance.supportsGlass ? .glass : .black)
        showsRevealIndicator = defaults.object(forKey: "sidebarShowsRevealIndicator") as? Bool ?? false
        hidesInFullScreen = defaults.bool(forKey: "sidebarHidesInFullScreen")
        let delay = defaults.object(forKey: "sidebarEdgeOpenDelay") as? Double ?? 0.4
        edgeOpenDelay = Self.clampedEdgeDelay(delay)
        let historyMode: BrowsingHistoryMode = if defaults.bool(forKey: "sidebarHistoryDisabled") {
            .disabled
        } else {
            defaults.bool(forKey: "sidebarSavesHistory") ? .saved : .session
        }
        self.historyMode = historyMode
        let savedFolders = Self.read([BookmarkFolder].self, key: "bookmarkFolders", defaults: defaults) ?? []
        rootOrder = Self.read([UUID].self, key: "bookmarkRootOrder", defaults: defaults) ?? []
        folders = savedFolders
        folderAssignments = Self.read([String: UUID].self, key: "bookmarkFolderAssignments", defaults: defaults) ?? [:]
        let folderIDs = Set(savedFolders.map(\.id))
        if let saved = defaults.stringArray(forKey: "bookmarkExpandedFolderIDs") {
            expandedFolderIDs = Set(saved.compactMap(UUID.init(uuidString:))).intersection(folderIDs)
        } else {
            // Older profiles had no saved disclosure state and showed every folder.
            expandedFolderIDs = folderIDs
        }
        if historyMode == .saved {
            let saved = Self.read([RecentLink].self, key: "recentLinks", defaults: defaults) ?? []
            recentLinks = Array(saved.lazy.compactMap { link -> RecentLink? in
                guard let original = link.url, let url = URLPolicy.historyURL(original) else { return nil }
                guard link.address != url.absoluteString else { return link }
                return RecentLink(id: link.id, address: url.absoluteString,
                                  title: link.title.replacingOccurrences(of: link.address, with: url.absoluteString),
                                  openedAt: link.openedAt, position: link.position)
            }.prefix(Self.recentLimit))
            if recentLinks != saved {
                historyNeedsSave = true
                flushHistory()
            }
        } else {
            recentLinks = []
            defaults.removeObject(forKey: "recentLinks")
        }
    }

    func toggleSection(_ section: SidebarSection) {
        if expandedSections.contains(section) { expandedSections.remove(section) }
        else { expandedSections.insert(section) }
        defaults.set(expandedSections.contains(section), forKey: "sidebarExpanded.\(section.rawValue)")
    }

    func toggleFolder(_ id: UUID) {
        guard folders.contains(where: { $0.id == id }) else { return }
        if expandedFolderIDs.contains(id) { expandedFolderIDs.remove(id) }
        else { expandedFolderIDs.insert(id) }
    }

    func moveSection(_ section: SidebarSection, before destination: SidebarSection?) {
        guard section != destination else { return }
        sectionOrder.removeAll { $0 == section }
        let index = destination.flatMap { sectionOrder.firstIndex(of: $0) } ?? sectionOrder.endIndex
        sectionOrder.insert(section, at: index)
        defaults.set(try? JSONEncoder().encode(sectionOrder), forKey: "sidebarSectionOrder")
    }

    func showMoreRecentLinks() { recentDisplayLimit = min(Self.recentLimit, recentDisplayLimit + 10) }
    func resetRecentDisplayLimit() { recentDisplayLimit = 10 }

    static func clampedEdgeDelay(_ delay: TimeInterval) -> TimeInterval {
        delay.isFinite ? min(2, max(0.1, delay)) : 0.4
    }

    func setShowsSidebarSearch(_ enabled: Bool) {
        showsSidebarSearch = enabled
        defaults.set(enabled, forKey: "sidebarShowsSearch")
    }

    static func matches(_ query: String, in values: String...) -> Bool {
        let terms = query.split(whereSeparator: { $0.isWhitespace })
        return terms.allSatisfy { term in values.contains { $0.localizedStandardContains(String(term)) } }
    }

    func setSidebarWidth(_ width: Double) {
        guard width.isFinite, width > 0 else { return }
        sidebarWidth = width
        defaults.set(width, forKey: "sidebarWidth")
    }

    func setSidebarAppearance(_ appearance: SidebarAppearance) {
        sidebarAppearance = appearance
        defaults.set(appearance.rawValue, forKey: "sidebarAppearance")
    }

    func setShowsRevealIndicator(_ enabled: Bool) {
        showsRevealIndicator = enabled
        defaults.set(enabled, forKey: "sidebarShowsRevealIndicator")
    }

    func setHidesInFullScreen(_ enabled: Bool) {
        hidesInFullScreen = enabled
        defaults.set(enabled, forKey: "sidebarHidesInFullScreen")
    }

    func setEdgeOpenDelay(_ delay: TimeInterval) {
        edgeOpenDelay = Self.clampedEdgeDelay(delay)
        defaults.set(edgeOpenDelay, forKey: "sidebarEdgeOpenDelay")
    }

    func requestHistoryClear() { isHistoryClearPending = !recentLinks.isEmpty }
    func cancelHistoryClear() { isHistoryClearPending = false }
    func confirmHistoryClear() {
        guard isHistoryClearPending else { return }
        clearHistory()
    }

    func reorderSection(_ source: SidebarSection, onto destination: SidebarSection) {
        guard source != destination,
              let sourceIndex = sectionOrder.firstIndex(of: source),
              let targetIndex = sectionOrder.firstIndex(of: destination) else { return }
        sectionOrder.swapAt(sourceIndex, targetIndex)
        defaults.set(try? JSONEncoder().encode(sectionOrder), forKey: "sidebarSectionOrder")
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        defaults.set(enabled, forKey: "sidebarEnabled")
    }

    func setSavesHistory(_ enabled: Bool) {
        setHistoryMode(enabled ? .saved : .session)
    }

    func requestHistoryMode(_ mode: BrowsingHistoryMode) {
        guard mode != historyMode else { cancelHistoryModeChange(); return }
        if !recentLinks.isEmpty, historyMode == .saved || mode == .disabled {
            cancelHistoryClear()
            pendingHistoryMode = mode
        } else {
            setHistoryMode(mode)
        }
    }

    func cancelHistoryModeChange() { pendingHistoryMode = nil }

    func confirmHistoryModeChange() {
        guard let pendingHistoryMode else { return }
        setHistoryMode(pendingHistoryMode)
    }

    func setHistoryMode(_ mode: BrowsingHistoryMode) {
        cancelHistoryModeChange()
        guard historyMode != mode else { return }
        cancelHistorySave()
        // A page visited while history was disabled cannot be added just by closing it later.
        if historyMode == .disabled { historyRevision += 1 }
        historyMode = mode
        defaults.set(savesHistory, forKey: "sidebarSavesHistory")
        defaults.set(mode == .disabled, forKey: "sidebarHistoryDisabled")
        switch mode {
        case .disabled: clearHistory()
        case .session: defaults.removeObject(forKey: "recentLinks")
        case .saved:
            historyNeedsSave = true
            flushHistory()
        }
    }

    func recordOpening(_ url: URL, now: Date = Date()) {
        recordVisit(url, title: "", now: now)
    }

    func recordVisit(_ url: URL, title: String, now: Date = Date()) {
        guard historyMode != .disabled, let address = URLPolicy.historyURL(url) else { return }
        saveVisit(address, title: historyTitle(title, original: url, address: address), at: now, position: nil)
    }

    private func saveVisit(_ url: URL, title: String, at date: Date, position: PagePosition?) {
        let address = url.absoluteString
        let previous = recentLinks.first { $0.address == address }
        let entry = RecentLink(id: previous?.id ?? UUID(), address: address,
            title: title.isEmpty ? (previous?.title ?? url.host ?? address) : title,
            openedAt: date, position: position ?? previous?.position)
        let others = recentLinks.lazy.filter { $0.address != address }.prefix(Self.recentLimit - 1)
        recentLinks = [entry] + Array(others)
        scheduleHistorySave()
    }

    func updatePosition(_ position: PagePosition, for url: URL) {
        guard position.isValid, let address = URLPolicy.historyURL(url)?.absoluteString,
              let index = recentLinks.firstIndex(where: { $0.address == address }),
              recentLinks[index].position != position else { return }
        recentLinks[index].position = position
        scheduleHistorySave()
    }

    func recordClosing(_ url: URL, title: String, position: PagePosition?, revision: Int? = nil) {
        guard historyMode != .disabled, let address = URLPolicy.historyURL(url) else { return }
        // Clearing/removing history must not be undone by a later close/scroll.
        // A still-open page evicted by the 200-item limit may rejoin on close.
        guard recentLinks.contains(where: { $0.address == address.absoluteString })
                || revision == historyRevision else { return }
        saveVisit(address, title: historyTitle(title, original: url, address: address), at: Date(),
                  position: position.flatMap { $0.isValid ? $0 : nil })
    }

    func flushHistory() {
        guard savesHistory, historyNeedsSave else { return }
        cancelHistorySave()
        if let data = try? JSONEncoder().encode(recentLinks) { writeHistory(data) }
    }

    func updateTitle(_ title: String, for url: URL) {
        guard let address = URLPolicy.historyURL(url) else { return }
        let title = historyTitle(title, original: url, address: address)
        guard !title.isEmpty, let index = recentLinks.firstIndex(where: { $0.address == address.absoluteString }),
              recentLinks[index].title != title else { return }
        recentLinks[index].title = title
        scheduleHistorySave()
    }

    private func historyTitle(_ title: String, original: URL, address: URL) -> String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: original.absoluteString, with: address.absoluteString)
    }

    func removeRecent(_ link: RecentLink) {
        historyRevision += 1
        recentLinks.removeAll { $0.id == link.id }
        historyNeedsSave = savesHistory
        flushHistory()
    }

    func clearHistory() {
        historyRevision += 1
        cancelHistorySave()
        cancelHistoryModeChange()
        isHistoryClearPending = false
        recentLinks = []
        resetRecentDisplayLimit()
        defaults.removeObject(forKey: "recentLinks")
    }

    @discardableResult
    func addFolder(name: String) -> BookmarkFolder? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let folder = BookmarkFolder(id: UUID(), name: name)
        folders.append(folder)
        rootOrder.append(folder.id)
        expandedFolderIDs.insert(folder.id)
        persistFolders()
        return folder
    }

    func renameFolder(_ folder: BookmarkFolder, name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = folders.firstIndex(where: { $0.id == folder.id }) else { return }
        folders[index].name = name
        persistFolders()
    }

    func removeFolder(_ folder: BookmarkFolder) {
        let children = settings?.favoriteSites.filter { folderID(for: $0) == folder.id }.map(\.id) ?? []
        if let index = rootOrder.firstIndex(of: folder.id) {
            rootOrder.replaceSubrange(index...index, with: children)
        }
        folders.removeAll { $0.id == folder.id }
        folderAssignments = folderAssignments.filter { $0.value != folder.id }
        expandedFolderIDs.remove(folder.id)
        persistFolders()
    }

    func folderID(for site: FavoriteSite) -> UUID? {
        guard let id = folderAssignments[site.id.uuidString], folders.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    func moveBookmark(_ site: FavoriteSite, to folderID: UUID?) {
        guard folderID == nil || folders.contains(where: { $0.id == folderID }) else { return }
        guard self.folderID(for: site) != folderID else { return }
        folderAssignments[site.id.uuidString] = folderID
        if let folderID { expandedFolderIDs.insert(folderID) }
        rootOrder.removeAll { $0 == site.id }
        if folderID == nil { rootOrder.append(site.id) }
        persistFolders()
    }

    /// The root mixes folder and bookmark IDs. Quick Search uses its depth-first, folder-free order.
    func bind(to settings: SearchSettings) {
        guard self.settings !== settings else { return }
        self.settings = settings
        settings.bookmarksChanged = { [weak self] in self?.reconcileBookmarks() }
        settings.moveOrganizedBookmark = { [weak self, weak settings] id, destination in
            let folder = destination.flatMap { target in settings?.favoriteSites.first(where: { $0.id == target }) }.flatMap { self?.folderID(for: $0) }
            self?.moveItem(id, before: destination, into: folder)
        }
        reconcileBookmarks()
    }

    private func reconcileBookmarks() {
        guard let settings else { return }
        let sites = settings.favoriteSites
        let validSites = Set(sites.map { $0.id.uuidString })
        folderAssignments = folderAssignments.filter { entry in validSites.contains(entry.key) && folders.contains(where: { $0.id == entry.value }) }
        let roots = sites.filter { folderID(for: $0) == nil }.map(\.id)
        let validRoots = Set(roots + folders.map(\.id))
        var seen = Set<UUID>()
        rootOrder = rootOrder.filter { validRoots.contains($0) && seen.insert($0).inserted }
        rootOrder.append(contentsOf: roots.filter { !rootOrder.contains($0) })
        rootOrder.append(contentsOf: folders.map(\.id).filter { !rootOrder.contains($0) })
        persistFolders()
    }

    func moveItem(_ id: UUID, before destination: UUID?, into folder: UUID? = nil) {
        guard id != destination, let settings,
              folder == nil || folders.contains(where: { $0.id == folder }) else { return }
        if let site = settings.favoriteSites.first(where: { $0.id == id }) {
            folderAssignments[site.id.uuidString] = folder
            if let folder { expandedFolderIDs.insert(folder) }
            rootOrder.removeAll { $0 == id }
            if folder == nil {
                let index = destination.flatMap { rootOrder.firstIndex(of: $0) } ?? rootOrder.endIndex
                rootOrder.insert(id, at: index)
            } else {
                settings.reorderBookmark(id, before: destination)
            }
        } else if folders.contains(where: { $0.id == id }), folder == nil {
            rootOrder.removeAll { $0 == id }
            let index = destination.flatMap { rootOrder.firstIndex(of: $0) } ?? rootOrder.endIndex
            rootOrder.insert(id, at: index)
        } else { return }
        persistFolders()
    }

    func moveItem(_ id: UUID, offset: Int) {
        if let index = rootOrder.firstIndex(of: id), rootOrder.indices.contains(index + offset) {
            rootOrder.swapAt(index, index + offset)
            persistFolders()
        } else if let settings, let site = settings.favoriteSites.first(where: { $0.id == id }), let folder = folderID(for: site) {
            let children = settings.favoriteSites.filter { folderID(for: $0) == folder }.map(\.id)
            guard let index = children.firstIndex(of: id), children.indices.contains(index + offset) else { return }
            let target = offset < 0 ? children[index + offset] : (children.indices.contains(index + 2) ? children[index + 2] : nil)
            moveItem(id, before: target, into: folder)
        }
    }

    private func persistFolders() {
        defaults.set(try? JSONEncoder().encode(rootOrder), forKey: "bookmarkRootOrder")
        if let settings {
            let sites = settings.favoriteSites
            let ordered = rootOrder.flatMap { id -> [UUID] in
                if folders.contains(where: { $0.id == id }) { return sites.filter { folderID(for: $0) == id }.map(\.id) }
                return [id]
            }
            settings.setBookmarkOrder(ordered)
        }
        defaults.set(try? JSONEncoder().encode(folders), forKey: "bookmarkFolders")
        defaults.set(try? JSONEncoder().encode(folderAssignments), forKey: "bookmarkFolderAssignments")
    }

    private func scheduleHistorySave() {
        guard savesHistory else { return }
        historyNeedsSave = true
        guard historySave == nil else { return }
        // Keep the sidebar current while visits, titles and scroll events share one disk write.
        historySave = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard let snapshot = self?.recentLinks else { return }
            let data = await Task.detached(priority: .utility) { try? JSONEncoder().encode(snapshot) }.value
            guard !Task.isCancelled, let self else { return }
            historySave = nil
            if let data { writeHistory(data) }
            historyNeedsSave = recentLinks != snapshot
            if historyNeedsSave { scheduleHistorySave() }
        }
    }

    private func cancelHistorySave() {
        historySave?.cancel()
        historySave = nil
        historyNeedsSave = false
    }

    private func writeHistory(_ data: Data) {
        defaults.set(data, forKey: "recentLinks")
    }

    private static func read<T: Decodable>(_ type: T.Type, key: String, defaults: UserDefaults) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }
}
