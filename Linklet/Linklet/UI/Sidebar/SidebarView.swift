import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class SidebarRevealState: ObservableObject {
    @Published var progress: CGFloat = 0
    @Published var shoulderProgress: CGFloat = 0
}

/// The shoulders grow out of a stationary screen edge while the content slides underneath.
struct SidebarRevealSurface<Content: View>: View {
    @ObservedObject var reveal: SidebarRevealState
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    let appearance: SidebarAppearance
    private let reduceTransparency: Bool?
    private let anchorsContent: Bool
    let content: Content

    init(reveal: SidebarRevealState, appearance: SidebarAppearance = .black,
         reduceTransparency: Bool? = nil, anchorsContent: Bool = false, @ViewBuilder content: () -> Content) {
        self.reveal = reveal
        self.appearance = appearance
        self.reduceTransparency = reduceTransparency
        self.anchorsContent = anchorsContent
        self.content = content()
    }

    var body: some View {
        GeometryReader { geometry in
            // Keep the moving edge on backing pixels, with a single antialiased mask.
            let width = (geometry.size.width * reveal.progress * displayScale).rounded() / displayScale
            let progress = geometry.size.width > 0 ? width / geometry.size.width : 0
            let contour = SidebarContour(revealProgress: progress, shoulderProgress: reveal.shoulderProgress)
            let glass = appearance == .glass && SidebarAppearance.supportsGlass && !(reduceTransparency ?? systemReduceTransparency)
            content
                .frame(width: geometry.size.width, height: geometry.size.height)
                .offset(x: anchorsContent ? 0 : width - geometry.size.width)
                .background {
                    if glass {
                        SidebarGlassSurface(contour: contour, revealedWidth: width)
                    } else { Color.black }
                }
                .clipShape(contour)
        }
        .transaction { $0.animation = nil }
    }
}

/// Keep concave screen-edge shoulders out of the system's optical contour.
/// A continuous convex pane extends behind the screen edge, then the original
/// sidebar contour clips the result. Opaque tint cancels glass brightening on
/// the left without covering controls, which are above this entire background.
private struct SidebarGlassSurface: View {
    let contour: SidebarContour
    let revealedWidth: CGFloat

    var body: some View {
        if #available(macOS 26.0, *) {
            GeometryReader { geometry in
                let radius = SidebarContour.cornerRadius(forHeight: geometry.size.height)
                let extensionWidth: CGFloat = 48
                ZStack(alignment: .topLeading) {
                    ScreenEdgeSmokeTint(layer: .backing)
                        .frame(width: revealedWidth)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .clipShape(contour)
                    ScreenEdgeNativeGlass(shape: SidebarGlassBody(cornerRadius: radius))
                        .frame(width: revealedWidth + extensionWidth,
                               height: max(0, geometry.size.height - 2 * radius))
                        .offset(x: -extensionWidth, y: radius)
                    ScreenEdgeSmokeTint(layer: .correction)
                        .frame(width: revealedWidth)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .clipShape(contour)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        } else { Color.black }
    }
}

/// Broad, static mesh lobes soften the tint boundary without moving the
/// background or adding grain. The left stays opaque and the far right clear.
@available(macOS 26.0, *)
struct ScreenEdgeSmokeTint: View {
    enum Layer { case backing, correction }
    let layer: Layer
    var axis: Axis = .horizontal

    var body: some View {
        let shifts: [Float] = [0, 0.006, 0.010, 0.007, -0.003, -0.005, 0]
        let across: [Float] = [0, 0.10, 0.27, 0.51, 0.73, 0.91, 1]
        let stops: [Float] = axis == .horizontal ? [0, 0.50, 0.65, 0.86, 1] : [0, 0.33, 0.64, 0.85, 1]
        let weights: [Float] = [0, 1, 0.8, 0.4, 0]
        let colors: [Color] = layer == .backing
            ? [.black, .black, .black.opacity(0.90), .black.opacity(0.28), .clear]
            : [.black, .black, .black.opacity(0.40), .clear, .clear]

        switch axis {
        case .horizontal:
            let points = across.indices.flatMap { row in
                stops.indices.map { column in
                    SIMD2(stops[column] + shifts[row] * weights[column], across[row])
                }
            }
            MeshGradient(width: 5, height: 7, points: points,
                         colors: Array(repeating: colors, count: 7).flatMap { $0 }, smoothsColors: true)
        case .vertical:
            let points = stops.indices.flatMap { row in
                across.indices.map { column in
                    SIMD2(across[column], stops[row] + shifts[column] * weights[row])
                }
            }
            MeshGradient(width: 7, height: 5, points: points,
                         colors: colors.flatMap { Array(repeating: $0, count: 7) }, smoothsColors: true)
        }
    }
}

/// A separate hosting view confines native glass vibrancy to the material.
/// Sidebar labels and icons keep their own colors when the backdrop changes.
@available(macOS 26.0, *)
struct ScreenEdgeNativeGlass<Contour: Shape>: NSViewRepresentable {
    let shape: Contour

    func makeNSView(context: Context) -> NSHostingView<AnyView> {
        let host = NSHostingView(rootView: glass)
        host.sizingOptions = []
        return host
    }

    func updateNSView(_ host: NSHostingView<AnyView>, context: Context) {
        host.rootView = glass
    }

    private var glass: AnyView {
        AnyView(Color.clear
            .glassEffect(.clear.tint(.black.opacity(0.28)), in: shape)
            .environment(\.colorScheme, .dark))
    }
}

/// The right-hand quadratic corners match SidebarContour exactly. The left
/// boundary is positioned outside the visible panel and has no concave joins.
private struct SidebarGlassBody: Shape {
    let cornerRadius: CGFloat

    func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }
        let radius = min(cornerRadius, rect.width / 2, rect.height / 2)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + radius),
                          control: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - radius))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - radius, y: rect.maxY),
                          control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

struct SidebarPanelSurface: View {
    let model: AppModel
    @ObservedObject var library: LinkLibrary
    let reveal: SidebarRevealState
    let editor: SidebarEditorState
    let dismiss: () -> Void
    let activateWindow: (UUID) -> Void
    var closeWindow: ((UUID) -> Void)? = nil

    var body: some View {
        SidebarRevealSurface(reveal: reveal, appearance: library.sidebarAppearance) {
            SidebarView(model: model, dismiss: dismiss, editor: editor, activateWindow: activateWindow, closeWindow: closeWindow)
        }
    }
}

/// Read macOS's public sidebar environment instead of a separate Linklet size preference.
@MainActor
struct SidebarMetrics {
    let labelSize: CGFloat
    let iconSize: CGFloat
    var footerIconSize: CGFloat { 11 + iconSize / 4 }
    var labelFont: Font { .system(size: labelSize, weight: .semibold) }
    var groupFont: Font { .system(size: max(10, labelSize - 1), weight: .semibold) }
    var emptyFont: Font { .system(size: max(10, labelSize - 2), weight: .regular) }
    var sectionFont: Font { .system(size: max(10, labelSize - 2), weight: .bold) }
    var sectionIconSize: CGFloat { max(11, labelSize - 1) }
    var sectionHeaderHeight: CGFloat { max(24, labelSize + 8) }
    var rowHeight: CGFloat { max(iconSize + 2, labelSize * 1.4) }
    var rowGap: CGFloat { 20 * labelSize / 13 }
    var iconGap: CGFloat { 8 }

    init(rowSize: SidebarRowSize) {
        switch rowSize {
        case .small: labelSize = Self.smallLabelSize; iconSize = 16
        case .medium: labelSize = Self.mediumLabelSize; iconSize = 20
        case .large: labelSize = Self.largeLabelSize; iconSize = 24
        @unknown default: labelSize = Self.mediumLabelSize; iconSize = 20
        }
    }

    // Source-list typography differs from ordinary small/regular/large control fonts.
    private static let smallLabelSize = nativeLabelSize(.small)
    private static let mediumLabelSize = nativeLabelSize(.medium)
    private static let largeLabelSize = nativeLabelSize(.large)

    private static func nativeLabelSize(_ style: NSTableView.RowSizeStyle) -> CGFloat {
        let cell = NSTableCellView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        let label = NSTextField(labelWithString: "")
        cell.addSubview(label)
        cell.textField = label
        cell.rowSizeStyle = style
        cell.layoutSubtreeIfNeeded()
        return label.font?.pointSize ?? NSFont.preferredFont(forTextStyle: .body, options: [:]).pointSize
    }
}

struct SidebarView: View {
    @Environment(\.sidebarRowSize) private var sidebarRowSize
    private var layout: SidebarMetrics { SidebarMetrics(rowSize: sidebarRowSize) }
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var model: AppModel
    @ObservedObject private var library: LinkLibrary
    @ObservedObject private var settings: SearchSettings
    @ObservedObject private var windows: BrowserWindowRegistry
    @ObservedObject private var downloads: DownloadManager
    let dismiss: () -> Void
    @ObservedObject var editor: SidebarEditorState
    let activateWindow: (UUID) -> Void
    let closeWindow: ((UUID) -> Void)?

    init(model: AppModel, dismiss: @escaping () -> Void, editor: SidebarEditorState,
         activateWindow: @escaping (UUID) -> Void, closeWindow: ((UUID) -> Void)? = nil) {
        self.model = model
        self.library = model.linkLibrary
        self.settings = model.searchSettings
        self.windows = model.windowRegistry
        self.downloads = model.downloads
        self.dismiss = dismiss
        self.editor = editor
        self.activateWindow = activateWindow
        self.closeWindow = closeWindow
    }

    private var query: String { library.showsSidebarSearch ? editor.query.trimmingCharacters(in: .whitespacesAndNewlines) : "" }
    var matchingWindows: [BrowserWindowInfo] {
        windows.windows.filter { LinkLibrary.matches(query, in: $0.title, $0.url?.absoluteString ?? "") }
    }
    var matchingDownloads: [DownloadItem] {
        query.isEmpty ? downloads.visibleItems : downloads.items.reversed().filter { LinkLibrary.matches(query, in: $0.filename) }
    }
    var matchingRecentLinks: [RecentLink] {
        query.isEmpty ? library.visibleRecentLinks : library.recentLinks.filter { LinkLibrary.matches(query, in: $0.title, $0.address) }
    }
    func matches(_ site: FavoriteSite) -> Bool { LinkLibrary.matches(query, in: site.name, site.address) }
    func matches(_ folder: BookmarkFolder) -> Bool {
        LinkLibrary.matches(query, in: folder.name) || settings.favoriteSites.contains { library.folderID(for: $0) == folder.id && matches($0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: layout.iconGap) {
                Image("MenuBarIcon").renderingMode(.template).resizable().scaledToFit()
                    .frame(width: layout.iconSize, height: layout.iconSize)
                Text("Linklet").font(layout.labelFont)
                Spacer()
            }.padding(16).padding(.leading, -8)
            if library.showsSidebarSearch && editor.isSearchVisible && !editor.isEditing {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.white.opacity(0.55))
                    SidebarSearchField(editor: editor, fontSize: max(10, layout.labelSize - 1))
                        .frame(height: 20)
                    if !editor.query.isEmpty {
                        Button { editor.endSearch() } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).help(L("Clear search"))
                            .accessibilityLabel(L("Clear search"))
                    }
                }
                .padding(9).background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, SidebarLayout.inset).padding(.bottom, 8)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    if let presentation = editor.presentation {
                        VStack(alignment: .leading, spacing: 0) {
                            switch presentation.target {
                            case let .bookmark(site, recent):
                                BookmarkEditor(settings: settings, library: library, site: site,
                                    initialURL: recent?.url, initialTitle: recent?.title ?? "",
                                    inline: true, onDismiss: editor.cancel)
                            case let .folder(folder):
                                SidebarFolderEditor(library: library, folder: folder, cancel: editor.cancel)
                            }
                        }
                        .id(presentation.id)
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                        .padding(SidebarLayout.inset)
                    } else {
                        LazyVStack(alignment: .leading, spacing: layout.rowGap) {
                            ForEach(library.sectionOrder) { section in sidebarSection(section) }
                        }.padding(SidebarLayout.inset)
                    }
                }.id(editor.presentation?.id)
                    .onChange(of: editor.downloadsRequest) { _ in
                        DispatchQueue.main.async { proxy.scrollTo(SidebarSection.downloads, anchor: .top) }
                    }
            }

            if library.isHistoryClearPending {
                HistoryClearConfirmation(library: library).padding(.horizontal, SidebarLayout.inset).padding(.bottom, 12)
            }
            if downloads.isHistoryClearPending {
                ClearHistoryPrompt(title: L("Clear download history?"),
                    detail: L("Downloaded files will remain on disk. Active downloads will continue."),
                    cancel: downloads.cancelHistoryClear, confirm: downloads.confirmHistoryClear,
                    confirmIdentifier: "sidebar-download-history-confirmation")
                    .padding(.horizontal, SidebarLayout.inset).padding(.bottom, 12)
            }
            HStack {
                Button { dismiss(); model.showSettings(page: .sidebar) } label: {
                    Image(systemName: "gearshape").font(.system(size: layout.footerIconSize))
                        .frame(width: 28, height: 28).contentShape(Rectangle())
                }.help(L("Settings…")).accessibilityLabel(L("Settings…"))
                Spacer()
                if settings.isEnabled {
                    Button { dismiss(); model.toggleSearch() } label: {
                        Image(systemName: "magnifyingglass").font(.system(size: layout.footerIconSize))
                            .frame(width: 28, height: 28).contentShape(Rectangle())
                    }
                    .help(L("Quick Search")).accessibilityLabel(L("Quick Search"))
                }
            }.buttonStyle(.plain).padding(16)
        }
        .padding(.vertical, SidebarLayout.verticalInset)
        .font(layout.labelFont)
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .onChange(of: library.showsSidebarSearch) { enabled in if !enabled { editor.endSearch() } }
        .onExitCommand {
            if editor.isSearchVisible { editor.endSearch() }
            else if editor.isEditing { editor.cancel() }
            else if library.isHistoryClearPending { library.cancelHistoryClear() }
            else if downloads.isHistoryClearPending { downloads.cancelHistoryClear() }
            else { dismiss() }
        }
    }

    @State private var draggedSection: SidebarSection?

    private func sidebarSection(_ section: SidebarSection) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SidebarSectionHeader(section: section, layout: layout,
                expanded: !query.isEmpty || library.expandedSections.contains(section),
                count: section == .open ? windows.windows.count : section == .downloads ? downloads.activeCount : 0,
                toggle: { library.toggleSection(section) },
                addBookmark: section == .bookmarks ? { editor.showBookmark() } : nil,
                clearDownloads: section == .downloads && downloads.hasHistory
                    ? { library.cancelHistoryClear(); downloads.requestHistoryClear() } : nil)
            .padding(.leading, -SidebarLayout.sectionHeaderOutdent)
            .onDrag {
                draggedSection = section
                return NSItemProvider(object: "linklet-sidebar-section:\(section.rawValue)" as NSString)
            }
            .contextMenu {
                if section == .open {
                    Button(L("Restore closed window")) { model.restoreClosedWindow() }
                        .disabled(windows.closedWindows.isEmpty)
                    Divider()
                }
                if section == .bookmarks {
                    Button(L("Add bookmark")) { editor.showBookmark() }
                    Button(L("New folder")) { editor.showFolder() }
                    Divider()
                }
                Button(L("Move up")) { library.moveSection(section, before: library.sectionOrder.first) }
                    .disabled(library.sectionOrder.first == section)
                Button(L("Move down")) { library.moveSection(section, before: nil) }
                    .disabled(library.sectionOrder.last == section)
            }
            SidebarCollapsibleContent(expanded: !query.isEmpty || library.expandedSections.contains(section)) {
                switch section {
                case .open: openContents
                case .bookmarks: bookmarkContents
                case .recent: recentContents
                case .downloads: downloadContents
                }
            }
        }
        // The whole section is a target, rather than only the thin header strip.
        .contentShape(Rectangle())
        .onDrop(of: [SidebarSectionDropDelegate.dragType], delegate:
            SidebarSectionDropDelegate(library: library, destination: section, draggedSection: $draggedSection))
        .id(section)
    }

    private var downloadContents: some View {
        VStack(alignment: .leading, spacing: layout.rowGap) {
            ForEach(matchingDownloads) { item in
                DownloadSidebarRow(item: item, manager: downloads, layout: layout)
            }
            if matchingDownloads.isEmpty { emptyMessage(query.isEmpty ? "No downloads." : "No results.") }
            if downloads.hasHistory {
                HStack(spacing: 12) {
                    if query.isEmpty && downloads.hasMoreHistory {
                        Button(L("Show more"), action: downloads.showMoreHistory)
                            .accessibilityIdentifier("sidebar-downloads-show-more")
                    }
                    Button(L("Clear history")) { library.cancelHistoryClear(); downloads.requestHistoryClear() }
                        .accessibilityIdentifier("sidebar-downloads-clear-history")
                }.font(layout.groupFont).buttonStyle(.plain).foregroundStyle(.secondary).padding(.top, 8)
            }
        }.padding(.top, layout.rowGap)
    }

    private var bookmarkContents: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(library.rootOrder, id: \.self) { id in
                if let folder = library.folders.first(where: { $0.id == id }), matches(folder) {
                    folderRow(folder)
                } else if let site = settings.favoriteSites.first(where: { $0.id == id }), matches(site) {
                    bookmarkRow(site)
                }
            }
            dropSlot(before: nil, folder: nil)
            if !query.isEmpty && !settings.favoriteSites.contains(where: matches) && !library.folders.contains(where: matches) {
                emptyMessage("No results.")
            } else if settings.favoriteSites.isEmpty && library.folders.isEmpty {
                emptyMessage("Save links here or add the current page with the bookmark button.")
            }
        }
    }

    private var openContents: some View {
        VStack(alignment: .leading, spacing: layout.rowGap) {
            ForEach(matchingWindows) { window in
                SidebarOpenWindowRow(window: window, settings: settings, layout: layout,
                    activate: { activateWindow(window.id) },
                    close: {
                        if let closeWindow { closeWindow(window.id) }
                        else { windows.closeFromSidebar(window.id) }
                    })
            }
            if matchingWindows.isEmpty {
                emptyMessage(query.isEmpty ? "No open windows." : "No results.")
                    .accessibilityIdentifier("sidebar-open-empty")
            }
        }.padding(.top, layout.rowGap)
    }

    private var recentContents: some View {
        VStack(alignment: .leading, spacing: layout.rowGap) {
            ForEach(matchingRecentLinks) { link in
                Button { model.showRecentLink(link) } label: {
                    linkLabel(title: link.title, address: link.address)
                }.buttonStyle(.plain)
                .accessibilityIdentifier("sidebar-recent-\(link.id.uuidString)")
                .contextMenu {
                    Button(L("Add bookmark")) { editor.showBookmark(recent: link) }
                    Button(L("Remove"), role: .destructive) { library.removeRecent(link) }
                }
            }
            if matchingRecentLinks.isEmpty {
                emptyMessage(query.isEmpty ? "No recent links." : "No results.")
            } else {
                HStack(spacing: 12) {
                    if query.isEmpty && library.hasMoreRecentLinks { Button(L("Show more"), action: library.showMoreRecentLinks) }
                    Button(L("Clear history")) { downloads.cancelHistoryClear(); library.requestHistoryClear() }
                }.font(layout.groupFont).buttonStyle(.plain).foregroundStyle(.secondary).padding(.top, 8)
            }
        }.padding(.top, layout.rowGap)
    }

    private func open(_ url: URL) { model.showPreview(url: url) }

    private func emptyMessage(_ key: String) -> some View {
        Text(L(key))
            .font(layout.emptyFont)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, layout.iconSize + layout.iconGap)
    }

    @State private var targetedDrop: UUID?

    private func folderRow(_ folder: BookmarkFolder) -> some View {
        let folderMatches = !query.isEmpty && LinkLibrary.matches(query, in: folder.name)
        let sites = settings.favoriteSites.filter { library.folderID(for: $0) == folder.id && (folderMatches || matches($0)) }
        let expanded = !query.isEmpty || library.expandedFolderIDs.contains(folder.id)
        return VStack(alignment: .leading, spacing: 0) {
            Group {
                dropSlot(before: folder.id, folder: nil)
                Button { library.toggleFolder(folder.id) } label: {
                    HStack(spacing: layout.iconGap) {
                        SidebarFolderSymbol(layout: layout, expanded: expanded)
                        Text(folder.name).font(layout.labelFont).foregroundStyle(SidebarLayout.linkColor).lineLimit(1)
                        Spacer(minLength: 0)
                        SidebarDisclosure(expanded: expanded)
                    }.frame(height: layout.rowHeight).contentShape(Rectangle())
                }.buttonStyle(.plain)
                .background(targetedDrop == folder.id ? Color.white.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 8))
                .onDrag { draggedSection = nil; return NSItemProvider(object: folder.id.uuidString as NSString) }
                .onDrop(of: [UTType.text], isTargeted: Binding(get: { targetedDrop == folder.id }, set: { targetedDrop = $0 ? folder.id : nil })) {
                    acceptDrop($0, before: nil, folder: folder.id)
                }
                .contextMenu {
                    Button(L("Rename folder")) { editor.showFolder(folder) }
                    Button(L("Move up")) { library.moveItem(folder.id, offset: -1) }
                    Button(L("Move down")) { library.moveItem(folder.id, offset: 1) }
                    Button(L("Remove folder; keep bookmarks"), role: .destructive) { library.removeFolder(folder) }
                }
                SidebarCollapsibleContent(expanded: expanded) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(sites) { bookmarkRow($0) }
                        dropSlot(before: nil, folder: folder.id).padding(.bottom, -layout.rowGap)
                        if sites.isEmpty { emptyMessage("Empty folder").padding(.vertical, 6) }
                    }.padding(.leading, 16)
                }
            }
        }
    }

    private func dropSlot(before id: UUID?, folder: UUID?) -> some View {
        SidebarDropSlot(height: layout.rowGap) { providers in acceptDrop(providers, before: id, folder: folder) }
    }

    private func acceptDrop(_ providers: [NSItemProvider], before id: UUID?, folder: UUID?) -> Bool {
        guard let provider = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { value, _ in
            guard let text = value as? String, let source = UUID(uuidString: text) else { return }
            Task { @MainActor in library.moveItem(source, before: id, into: folder) }
        }
        return true
    }

    private func bookmarkRow(_ site: FavoriteSite) -> some View {
        VStack(spacing: 0) {
            dropSlot(before: site.id, folder: library.folderID(for: site))
            Button { open(site.url) } label: { linkLabel(title: site.name, address: site.address) }
            .buttonStyle(.plain)
            .accessibilityIdentifier("sidebar-bookmark-\(site.id.uuidString)")
            .contextMenu {
                Button(L("Edit")) { editor.showBookmark(site: site) }
                Menu(L("Move to folder")) {
                    Button(L("No folder")) { library.moveBookmark(site, to: nil) }
                    ForEach(library.folders) { folder in
                        Button(folder.name) { library.moveBookmark(site, to: folder.id) }
                    }
                }
                Button(L("Move up")) { library.moveItem(site.id, offset: -1) }
                Button(L("Move down")) { library.moveItem(site.id, offset: 1) }
                Button(L("Remove"), role: .destructive) { settings.removeFavoriteSite(site) }
            }
            .onDrag { draggedSection = nil; return NSItemProvider(object: site.id.uuidString as NSString) }
        }
    }

    private func linkLabel(title: String, address: String) -> some View {
        HStack(spacing: layout.iconGap) {
            if let url = URL(string: address) { SiteIcon(settings: settings, url: url, size: layout.iconSize) }
            Text(title).font(layout.labelFont).foregroundStyle(SidebarLayout.linkColor).lineLimit(1)
            Spacer(minLength: 0)
        }.frame(height: layout.rowHeight).contentShape(Rectangle()).help(address)
    }
}

/// A tabbed back and a separate front flap stay inside the favicon square.
struct SidebarFolderSymbol: View {
    let layout: SidebarMetrics
    var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            SidebarFolderBack(progress: expanded ? 1 : 0)
                .fill(Color.white.opacity(0.16))
                .overlay {
                    SidebarFolderBack(progress: expanded ? 1 : 0)
                        .stroke(Color.white.opacity(0.85), lineWidth: layout.iconSize / 18)
                }
                .rotationEffect(.degrees(expanded ? -9 : 0), anchor: .bottomLeading)
                .offset(x: expanded ? layout.iconSize * 0.07 : 0)
            SidebarFolderFront(progress: expanded ? 1 : 0)
                .fill(Color.black)
                .overlay {
                    SidebarFolderFront(progress: expanded ? 1 : 0)
                        .stroke(Color.white.opacity(0.95), lineWidth: layout.iconSize / 18)
                }
        }
        .frame(width: layout.iconSize, height: layout.iconSize)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.26), value: expanded)
        .accessibilityHidden(true)
    }
}

private struct SidebarFolderBack: Shape {
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        // Tuck the lower right edge behind the flap throughout the opening motion.
        let lowerRight: CGFloat = 0.91 - 0.23 * progress
        let lowerCorner: CGFloat = lowerRight - 0.07
        var path = Path()
        path.move(to: CGPoint(x: 0.09, y: 0.81))
        path.addLine(to: CGPoint(x: 0.09, y: 0.24))
        path.addQuadCurve(to: CGPoint(x: 0.16, y: 0.17), control: CGPoint(x: 0.09, y: 0.17))
        path.addLine(to: CGPoint(x: 0.36, y: 0.17))
        path.addLine(to: CGPoint(x: 0.47, y: 0.28))
        path.addLine(to: CGPoint(x: 0.84, y: 0.28))
        path.addQuadCurve(to: CGPoint(x: 0.91, y: 0.35), control: CGPoint(x: 0.91, y: 0.28))
        path.addLine(to: CGPoint(x: lowerRight, y: 0.81))
        path.addQuadCurve(to: CGPoint(x: lowerCorner, y: 0.88), control: CGPoint(x: lowerRight, y: 0.88))
        path.addLine(to: CGPoint(x: 0.16, y: 0.88))
        path.addQuadCurve(to: CGPoint(x: 0.09, y: 0.81), control: CGPoint(x: 0.09, y: 0.88))
        path.closeSubpath()
        return path.applying(CGAffineTransform(scaleX: rect.width, y: rect.height)
            .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)))
    }
}

private struct SidebarFolderFront: Shape {
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        // The top edge leans forward while the bottom remains seated.
        let left: CGFloat = 0.09 + 0.22 * progress
        let right: CGFloat = 0.91 + 0.05 * progress
        let bottomLeft: CGFloat = 0.09 + 0.10 * progress
        let bottomRight: CGFloat = 0.91 - 0.09 * progress
        let top: CGFloat = 0.39 - 0.01 * progress
        let radius: CGFloat = 0.055
        var path = Path()
        path.move(to: CGPoint(x: left + radius, y: top))
        path.addLine(to: CGPoint(x: right - radius, y: top))
        path.addQuadCurve(to: CGPoint(x: right, y: top + radius), control: CGPoint(x: right + 0.01, y: top))
        path.addLine(to: CGPoint(x: bottomRight, y: 0.82))
        path.addQuadCurve(to: CGPoint(x: bottomRight - radius, y: 0.88), control: CGPoint(x: bottomRight, y: 0.88))
        path.addLine(to: CGPoint(x: bottomLeft + radius, y: 0.88))
        path.addQuadCurve(to: CGPoint(x: bottomLeft, y: 0.82), control: CGPoint(x: bottomLeft, y: 0.88))
        path.addLine(to: CGPoint(x: left, y: top + radius))
        path.addQuadCurve(to: CGPoint(x: left + radius, y: top), control: CGPoint(x: left, y: top))
        path.closeSubpath()
        return path.applying(CGAffineTransform(scaleX: rect.width, y: rect.height)
            .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)))
    }
}

/// Retain content during collapse so height and opacity animate in both directions.
private struct SidebarCollapsibleContent<Content: View>: View {
    let expanded: Bool
    @ViewBuilder let content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        SidebarExpansionLayout(progress: expanded ? 1 : 0) {
            VStack(alignment: .leading, spacing: 0) { content }
        }
        .clipped()
        .opacity(expanded ? 1 : 0)
        .allowsHitTesting(expanded)
        .accessibilityHidden(!expanded)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.26), value: expanded)
    }
}

private struct SidebarExpansionLayout: Layout {
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) ?? .zero
        return CGSize(width: size.width, height: size.height * progress)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let size = child.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
        child.place(at: bounds.origin, anchor: .topLeading,
                    proposal: ProposedViewSize(width: bounds.width, height: size.height))
    }
}

/// Folders and section headings share both the symbol and its trailing column.
private struct SidebarDisclosure: View {
    static let columnWidth: CGFloat = 20
    let expanded: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 10, weight: .semibold))
            .rotationEffect(.degrees(expanded ? 90 : 0))
            .foregroundStyle(SidebarLayout.controlColor)
            .shadow(color: .black.opacity(0.4), radius: 1, y: 1)
            .frame(width: Self.columnWidth)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.26), value: expanded)
            .accessibilityHidden(true)
    }
}

/// Closing is a separate target, so it never activates or reloads the page.
private struct SidebarOpenWindowRow: View {
    let window: BrowserWindowInfo
    @ObservedObject var settings: SearchSettings
    let layout: SidebarMetrics
    let activate: () -> Void
    let close: () -> Void
    @State private var isHovered = false
    @State private var isCloseHovered = false
    @FocusState private var focusedControl: Control?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private enum Control: Hashable { case activate, close }
    private var showsClose: Bool { isHovered || focusedControl != nil }

    var body: some View {
        Button(action: activate) {
            HStack(spacing: layout.iconGap) {
                Group {
                    if window.isLoading {
                        ProgressView().controlSize(.small)
                    } else if let url = window.url {
                        SiteIcon(settings: settings, url: url, size: layout.iconSize)
                    } else {
                        Image(systemName: "globe")
                    }
                }.frame(width: layout.iconSize, height: layout.iconSize)
                Text(window.title).font(layout.labelFont).foregroundStyle(SidebarLayout.linkColor)
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Group {
                    if window.isMiniaturized {
                        Image(systemName: "minus.rectangle").font(.system(size: 11))
                            .foregroundStyle(.secondary).accessibilityLabel(L("Minimized"))
                            .opacity(showsClose ? 0 : 1)
                    } else { Color.clear }
                }.frame(width: SidebarDisclosure.columnWidth)
            }.frame(height: layout.rowHeight).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focusedControl, equals: .activate)
        .help(window.url?.absoluteString ?? window.title)
        .accessibilityIdentifier("sidebar-window-\(window.id.uuidString)")
        .contextMenu { Button(L("Close window"), role: .destructive, action: close) }
        .overlay(alignment: .trailing) {
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(SidebarLayout.controlColor)
                    .shadow(color: .black.opacity(0.4), radius: 1, y: 1)
                    .frame(width: SidebarDisclosure.columnWidth, height: layout.rowHeight)
                    .background(isCloseHovered ? Color.white.opacity(0.08) : .clear,
                                in: RoundedRectangle(cornerRadius: 4))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($focusedControl, equals: .close)
            .help(L("Close window"))
            .accessibilityLabel(L("Close window"))
            .accessibilityHint(window.title)
            .accessibilityIdentifier("sidebar-close-window-\(window.id.uuidString)")
            .accessibilityHidden(false)
            .opacity(showsClose ? 1 : 0)
            .allowsHitTesting(showsClose)
            .onHover { isCloseHovered = $0 }
        }
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: showsClose)
    }
}

/// Separate overlay button keeps Add from triggering the section disclosure.
/// Opacity reserves both controls' space, so hover never shifts the heading.
private struct SidebarSectionHeader: View {
    let section: SidebarSection
    let layout: SidebarMetrics
    let expanded: Bool
    let count: Int
    let toggle: () -> Void
    let addBookmark: (() -> Void)?
    let clearDownloads: (() -> Void)?
    @State private var isHovered = false
    @FocusState private var focusedControl: Control?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private enum Control: Hashable { case disclosure, action }
    private var showsControls: Bool { isHovered || focusedControl != nil }
    private var hasAction: Bool { addBookmark != nil || clearDownloads != nil }

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: layout.iconGap) {
                SidebarSectionLabel(section: section, layout: layout, count: count)
                Spacer(minLength: hasAction ? 28 : 0)
                SidebarDisclosure(expanded: expanded)
                    .opacity(showsControls ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .frame(height: layout.sectionHeaderHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(SidebarLayout.groupColor)
        .focused($focusedControl, equals: .disclosure)
        .accessibilityIdentifier("sidebar-section-\(section.rawValue)")
        .accessibilityValue(expanded ? L("Expanded") : L("Collapsed"))
        .overlay(alignment: .trailing) {
            if let action = addBookmark ?? clearDownloads {
                Button(action: action) {
                    Image(systemName: addBookmark != nil ? "plus" : "xmark")
                        .font(.system(size: addBookmark != nil ? 12 : 10, weight: .medium))
                        .frame(width: 24, height: layout.sectionHeaderHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(SidebarLayout.controlColor)
                .shadow(color: .black.opacity(0.4), radius: 1, y: 1)
                .focused($focusedControl, equals: .action)
                .help(L(addBookmark != nil ? "Add bookmark" : "Clear history"))
                .accessibilityLabel(L(addBookmark != nil ? "Add bookmark" : "Clear history"))
                .accessibilityIdentifier(addBookmark != nil ? "sidebar-add-bookmark" : "sidebar-clear-downloads")
                .accessibilityHidden(false)
                .opacity(showsControls ? 1 : 0)
                .allowsHitTesting(showsControls)
                .padding(.trailing, 24)
            }
        }
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: showsControls)
    }
}

struct SidebarSectionLabel: View {
    let section: SidebarSection
    let layout: SidebarMetrics
    let count: Int
    var titleOpacity: Double = 1

    var body: some View {
        HStack(spacing: layout.iconGap) {
            Image(systemName: section.symbol)
                .font(.system(size: layout.sectionIconSize, weight: .medium))
                .frame(width: layout.iconSize)
                .accessibilityHidden(true)
            Text(section.title).font(layout.sectionFont).lineLimit(1)
                .opacity(titleOpacity)
            if count > 0 { Text("\(count)").font(layout.sectionFont) }
        }
        .foregroundStyle(SidebarLayout.groupColor)
    }
}

struct SidebarDownloadIcon: View {
    @ObservedObject var item: DownloadItem
    let layout: SidebarMetrics
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var symbol: String {
        switch item.state {
        case .choosing: return "arrow.down.circle"
        case .downloading, .finishing, .finished: return DownloadItem.fileSymbol(for: item.filename)
        case .cancelled: return "xmark.circle"
        case .failed: return "exclamationmark.triangle"
        }
    }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: layout.iconSize * 0.8))
            .frame(width: layout.iconSize, height: layout.iconSize)
            .overlay {
                if item.isTransferring {
                    let diameter = layout.iconSize + 6
                    ZStack {
                        Circle().stroke(.white.opacity(0.22), lineWidth: 1.5)
                        if let fraction = item.fraction {
                            arc(fraction)
                        } else if reduceMotion {
                            arc(0.26)
                        } else {
                            TimelineView(.animation(minimumInterval: 1 / 24)) { context in
                                let phase = context.date.timeIntervalSinceReferenceDate
                                    .truncatingRemainder(dividingBy: 1.2) / 1.2
                                arc(0.26).rotationEffect(.degrees(phase * 360))
                            }
                        }
                    }
                    .frame(width: diameter, height: diameter)
                    .allowsHitTesting(false)
                }
            }
            .foregroundStyle(.white)
            .accessibilityHidden(true)
    }

    private func arc(_ fraction: Double) -> some View {
        Circle().trim(from: 0, to: fraction)
            .stroke(.white, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            .rotationEffect(.degrees(-90))
    }
}

struct SidebarCancelDownloadButton: View {
    static let size: CGFloat = 20
    let filename: String
    let cancel: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: cancel) {
            Image(systemName: "xmark").font(.system(size: 10))
                .frame(width: Self.size, height: Self.size)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable()
        .focused($isFocused)
        .onKeyPress(.space) {
            cancel()
            return .handled
        }
        .overlay {
            if isFocused {
                RoundedRectangle(cornerRadius: 5).strokeBorder(.white, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .help(L("Cancel download"))
        .accessibilityLabel(L("Cancel download of %@", filename))
    }
}

private struct DownloadSidebarRow: View {
    @ObservedObject var item: DownloadItem
    @ObservedObject var manager: DownloadManager
    let layout: SidebarMetrics

    var body: some View {
        HStack(spacing: layout.iconGap) {
            Button { manager.reveal(item) } label: {
                HStack(spacing: layout.iconGap) {
                    SidebarDownloadIcon(item: item, layout: layout)
                    Text(item.filename).font(layout.labelFont).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(item.state != .finished)
                .accessibilityLabel(item.filename)
            if item.isTransferring, let percent = item.percentComplete {
                Text(percent).font(layout.emptyFont.monospacedDigit())
                    .foregroundStyle(SidebarLayout.groupColor)
            }
            if item.canCancel {
                SidebarCancelDownloadButton(filename: item.filename) { manager.cancel(item.id) }
                    .accessibilityIdentifier("sidebar-download-cancel-\(item.id.uuidString)")
            }
        }
        .frame(height: layout.rowHeight)
        .help("\(item.filename)\n\(item.status)")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(item.filename), \(item.status)")
        .accessibilityIdentifier("sidebar-download-\(item.id.uuidString)")
        .contextMenu {
            Text(item.status).disabled(true)
            if item.state == .finished { Button(L("Show in Finder")) { manager.reveal(item) } }
            Button(L("Copy download link")) { manager.copySourceURL(item) }.disabled(item.sourceURL == nil)
            if item.canCancel { Button(L("Cancel download")) { manager.cancel(item.id) } }
        }
    }
}

struct SidebarEditorPresentation: Identifiable {
    enum Target {
        case bookmark(FavoriteSite?, RecentLink?)
        case folder(BookmarkFolder?)
    }
    let id = UUID()
    let target: Target
}

@MainActor
final class SidebarEditorState: ObservableObject {
    @Published var query = "" {
        didSet { if !query.isEmpty && !isSearchVisible { isSearchVisible = true } }
    }
    @Published private(set) var isSearchVisible = false
    weak var searchField: NSTextField?
    private var pendingSearchEvents: [NSEvent] = []

    func beginSearch(with event: NSEvent) {
        pendingSearchEvents.append(event)
        isSearchVisible = true
        focusSearchField()
    }

    func focusSearchField() {
        guard isSearchVisible, let searchField, let window = searchField.window,
              window.makeFirstResponder(searchField), let input = searchField.currentEditor() else { return }
        let events = pendingSearchEvents
        pendingSearchEvents.removeAll()
        if !events.isEmpty { input.interpretKeyEvents(events) }
    }

    func endSearch() {
        pendingSearchEvents.removeAll()
        if let searchField, let input = searchField.currentEditor(), searchField.window?.firstResponder === input {
            searchField.window?.makeFirstResponder(nil)
        }
        searchField?.stringValue = ""
        query = ""
        isSearchVisible = false
    }
    @Published var downloadsRequest = 0
    @Published private(set) var presentation: SidebarEditorPresentation?
    var isEditing: Bool { presentation != nil }
    func showBookmark(site: FavoriteSite? = nil, recent: RecentLink? = nil) {
        endSearch()
        presentation = SidebarEditorPresentation(target: .bookmark(site, recent))
    }
    func showFolder(_ folder: BookmarkFolder? = nil) {
        endSearch()
        presentation = SidebarEditorPresentation(target: .folder(folder))
    }
    func cancel() { presentation = nil }
}

/// Native input receives the actual first key event, including input-method events.
/// It is created only when typing starts; no hidden field or global keyboard monitor.
private struct SidebarSearchField: NSViewRepresentable {
    @ObservedObject var editor: SidebarEditorState
    let fontSize: CGFloat

    final class Field: NSTextField {
        var ready: (() -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { DispatchQueue.main.async { [weak self] in self?.ready?() } }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        let editor: SidebarEditorState
        init(editor: SidebarEditorState) { self.editor = editor }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            editor.query = field.stringValue
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(editor: editor) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.textColor = .white
        field.usesSingleLineMode = true
        field.placeholderString = L("Search sidebar")
        field.setAccessibilityIdentifier("sidebar-search-field")
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        field.ready = { [weak editor] in editor?.focusSearchField() }
        editor.searchField = field
        updateNSView(field, context: context)
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        field.font = .systemFont(ofSize: fontSize, weight: .semibold)
        field.placeholderString = L("Search sidebar")
        // Leave marked text to the input method. External clear/section changes
        // can update an ordinary selection without interrupting composition.
        if field.stringValue != editor.query, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            field.stringValue = editor.query
        }
    }

    static func dismantleNSView(_ field: Field, coordinator: Coordinator) {
        field.ready = nil
        if coordinator.editor.searchField === field { coordinator.editor.searchField = nil }
    }
}

private struct SidebarFolderEditor: View {
    @Environment(\.sidebarRowSize) private var rowSize
    @ObservedObject private var language = AppLanguage.shared
    let library: LinkLibrary
    let folder: BookmarkFolder?
    let cancel: () -> Void
    @State private var name: String
    @FocusState private var nameIsFocused: Bool

    init(library: LinkLibrary, folder: BookmarkFolder?, cancel: @escaping () -> Void) {
        self.library = library; self.folder = folder; self.cancel = cancel
        _name = State(initialValue: folder?.name ?? "")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L(folder == nil ? "New folder" : "Rename folder")).font(SidebarMetrics(rowSize: rowSize).labelFont)
            Text(L("Name")).font(SidebarMetrics(rowSize: rowSize).groupFont).foregroundStyle(.secondary)
            TextField(L("Name"), text: $name).textFieldStyle(.roundedBorder).focused($nameIsFocused)
                .onSubmit(save)
            VStack(spacing: 8) {
                Button(action: save) { Text(L("Save")).frame(maxWidth: .infinity) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(role: .cancel, action: cancel) { Text(L("Cancel")).frame(maxWidth: .infinity) }
            }.buttonStyle(.bordered)

        }.frame(maxWidth: .infinity, alignment: .leading).onAppear { nameIsFocused = true }
    }
    private func save() {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let folder { library.renameFolder(folder, name: name) }
        else { library.addFolder(name: name) }
        cancel()
    }
}

enum SidebarLayout {
    static let inset: CGFloat = 16
    static let verticalInset: CGFloat = 24
    static let sectionHeaderOutdent: CGFloat = 8
    static let groupColor = Color(red: 141 / 255, green: 141 / 255, blue: 141 / 255)
    static let linkColor = Color.white
    static let controlColor = Color.white
}

/// Native sibling of the hosting view: SwiftUI hit testing cannot cover this edge.
final class SidebarResizeView: NSView {
    var start: (() -> Void)?
    var resize: ((CGFloat) -> Void)?
    var finish: (() -> Void)?
    private var initialWidth: CGFloat = 0
    private var initialX: CGFloat = 0
    private var hoverArea: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.invalidateCursorRects(for: self)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited, .cursorUpdate], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }
    override func cursorUpdate(with event: NSEvent) { NSCursor.resizeLeftRight.set() }
    override func mouseEntered(with event: NSEvent) { NSCursor.resizeLeftRight.set() }
    override func mouseExited(with event: NSEvent) { NSCursor.arrow.set() }
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        initialWidth = window.frame.width
        initialX = window.convertPoint(toScreen: event.locationInWindow).x
        start?()
    }
    override func mouseDragged(with event: NSEvent) {
        guard let window else { return }
        resize?(initialWidth + window.convertPoint(toScreen: event.locationInWindow).x - initialX)
    }
    override func mouseUp(with event: NSEvent) { finish?() }
}

struct BookmarkEditor: View {
    @Environment(\.sidebarRowSize) private var rowSize
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var settings: SearchSettings
    @ObservedObject var library: LinkLibrary
    let site: FavoriteSite?
    private let inline: Bool
    private let onDismiss: (() -> Void)?
    @FocusState private var nameIsFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var address: String
    @State private var folderID: UUID?
    @State private var error: String?

    init(settings: SearchSettings, library: LinkLibrary, site: FavoriteSite? = nil,
         initialURL: URL? = nil, initialTitle: String = "", inline: Bool = false, onDismiss: (() -> Void)? = nil) {
        self.settings = settings; self.library = library; self.site = site
        self.inline = inline; self.onDismiss = onDismiss
        _name = State(initialValue: site?.name ?? initialTitle)
        _address = State(initialValue: site?.address ?? initialURL?.absoluteString ?? "")
        _folderID = State(initialValue: site.flatMap { library.folderID(for: $0) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: inline ? 12 : 16) {
            Text(L(site == nil ? "Add bookmark" : "Edit bookmark"))
                .font(inline ? SidebarMetrics(rowSize: rowSize).labelFont : .title2.bold())
            if inline { Text(L("Name")).font(inline ? SidebarMetrics(rowSize: rowSize).groupFont : .caption).foregroundStyle(.secondary) }
            TextField(L("Name"), text: $name).focused($nameIsFocused)
            if inline { Text(L("Web address")).font(inline ? SidebarMetrics(rowSize: rowSize).groupFont : .caption).foregroundStyle(.secondary) }
            TextField(L("Web address"), text: $address)
            if inline {
                Text(L("Folder")).font(inline ? SidebarMetrics(rowSize: rowSize).groupFont : .caption).foregroundStyle(.secondary)
                folderPicker.labelsHidden().frame(maxWidth: .infinity)
            } else { folderPicker }
            if let error { Text(error).font(inline ? SidebarMetrics(rowSize: rowSize).groupFont : .caption).foregroundStyle(.red) }
            if inline {
                VStack(spacing: 8) {
                    Button(action: save) { Text(L("Save")).frame(maxWidth: .infinity) }
                        .keyboardShortcut(.defaultAction)
                    Button(role: .cancel, action: finish) { Text(L("Cancel")).frame(maxWidth: .infinity) }
                }.buttonStyle(.bordered)
            } else {
                HStack {
                    Spacer()
                    Button(L("Cancel"), role: .cancel, action: finish)
                    Button(L("Save"), action: save).keyboardShortcut(.defaultAction)
                }
            }

        }.textFieldStyle(.roundedBorder)
            .padding(inline ? 0 : 20).frame(width: inline ? nil : 400)
            .frame(maxWidth: inline ? .infinity : nil, alignment: .leading)
            .onAppear { nameIsFocused = true }
    }

    private var folderPicker: some View {
        Picker(L("Folder"), selection: $folderID) {
            Text(L("No folder")).tag(nil as UUID?)
            ForEach(library.folders) { Text($0.name).tag(Optional($0.id)) }
        }
    }

    private func finish() { if let onDismiss { onDismiss() } else { dismiss() } }

    private func save() {
        do {
            let saved: FavoriteSite
            if let site { try settings.updateFavoriteSite(site, name: name, address: address); saved = site }
            else { saved = try settings.addFavoriteSite(name: name, address: address) }
            library.moveBookmark(saved, to: folderID)
            finish()
        } catch { self.error = error.localizedDescription }
    }
}

struct HistorySettingsSection: View {
    @ObservedObject var library: LinkLibrary
    var body: some View {
        SettingsGroup(L("History"), note: library.historyMode.detail) {
            SettingsPicker(L("Browsing history"), selection: Binding(
                get: { library.historyMode }, set: library.requestHistoryMode
            )) {
                ForEach(BrowsingHistoryMode.allCases) { Text($0.title).tag($0) }
            }
            .accessibilityIdentifier("settings-history-mode")
            .disabled(library.pendingHistoryMode != nil)
            if let mode = library.pendingHistoryMode {
                ClearHistoryPrompt(title: L("Change history mode?"),
                    detail: L(mode == .session
                        ? "Saved history will be removed from this Mac. These entries will remain until you quit Linklet."
                        : "Your browsing history will be cleared. This cannot be undone."),
                    cancel: library.cancelHistoryModeChange, confirm: library.confirmHistoryModeChange,
                    confirmIdentifier: "settings-history-mode-confirm",
                    confirmTitle: L("Change Mode"), cancelIdentifier: "settings-history-mode-cancel")
            } else {
                Button(L("Clear history"), action: library.requestHistoryClear).disabled(library.recentLinks.isEmpty)
                if library.isHistoryClearPending { HistoryClearConfirmation(library: library) }
            }
        }
        .onDisappear { library.cancelHistoryModeChange() }
    }
}

/// Wide insertion targets between rows; dropping on a folder body moves a bookmark inside.
private struct SidebarDropSlot: View {
    let height: CGFloat
    let accept: ([NSItemProvider]) -> Bool
    @State private var targeted = false
    var body: some View {
        SidebarInsertionGap(height: height, targeted: targeted)
            .onDrop(of: [UTType.text], isTargeted: $targeted, perform: accept)
    }
}

struct SidebarInsertionGap: View {
    let height: CGFloat
    let targeted: Bool
    var body: some View {
        Color.clear.frame(height: height)
            .overlay {
                if targeted { SidebarInsertionIndicator().frame(height: 1) }
            }
            .contentShape(Rectangle())
    }
}

/// A paper-like perforation centered inside the full gap, without reducing the drop target.
struct SidebarInsertionIndicator: View {
    var body: some View {
        GeometryReader { geometry in
            Path { path in
                path.move(to: CGPoint(x: 0, y: geometry.size.height / 2))
                path.addLine(to: CGPoint(x: geometry.size.width, y: geometry.size.height / 2))
            }.stroke(Color(white: 0.4), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Mirrored Slide Over contour: concave shoulders against the left edge and round outer corners.
struct SidebarContour: Shape {
    var revealProgress: CGFloat = 1
    var shoulderProgress: CGFloat = 1
    static let cornerRadiusLimit: CGFloat = 24

    static func cornerRadius(forHeight height: CGFloat) -> CGFloat {
        min(cornerRadiusLimit, height / 4)
    }

    func path(in r: CGRect) -> Path {
        let width = r.width * min(1, max(0, revealProgress))
        guard width > 0 else { return Path() }
        let radius = Self.cornerRadius(forHeight: r.height)
        // Keep the right corners intact as the body is cropped against the screen edge.
        // Fillets only grow into the straight top/bottom edge, never across a right corner.
        let shoulderExtent = radius * min(1, max(0, shoulderProgress)) * min(1, max(0, (width - radius) / radius))
        let shoulderReach = min(shoulderExtent, max(0, width - radius))
        let outerRadius = radius
        let right = r.minX + width
        if width < radius {
            // Trim the original quadratic curves analytically (de Casteljau), preserving
            // their radius instead of flattening a tiny shape through a path intersection.
            let t = 1 - sqrt(width / radius)
            let top = r.minY + radius
            let bottom = r.maxY - radius
            var clipped = Path()
            clipped.move(to: CGPoint(x: r.minX, y: top + radius * t * t))
            clipped.addQuadCurve(to: CGPoint(x: right, y: top + radius), control: CGPoint(x: right, y: top + radius * t))
            clipped.addLine(to: CGPoint(x: right, y: bottom - radius))
            clipped.addQuadCurve(to: CGPoint(x: r.minX, y: bottom - radius * t * t), control: CGPoint(x: right, y: bottom - radius * t))
            clipped.closeSubpath()
            return clipped
        }
        let left = r.minX
        var p = Path()
        p.move(to: CGPoint(x: left, y: r.minY + radius - shoulderExtent))
        p.addQuadCurve(to: CGPoint(x: left + shoulderReach, y: r.minY + radius), control: CGPoint(x: left, y: r.minY + radius))
        p.addLine(to: CGPoint(x: right - outerRadius, y: r.minY + radius))
        p.addQuadCurve(to: CGPoint(x: right, y: r.minY + radius + outerRadius), control: CGPoint(x: right, y: r.minY + radius))
        p.addLine(to: CGPoint(x: right, y: r.maxY - radius - outerRadius))
        p.addQuadCurve(to: CGPoint(x: right - outerRadius, y: r.maxY - radius), control: CGPoint(x: right, y: r.maxY - radius))
        p.addLine(to: CGPoint(x: left + shoulderReach, y: r.maxY - radius))
        p.addQuadCurve(to: CGPoint(x: left, y: r.maxY - radius + shoulderExtent), control: CGPoint(x: left, y: r.maxY - radius))
        p.closeSubpath()
        return p
    }
}

struct HistoryClearConfirmation: View {
    @ObservedObject var library: LinkLibrary
    var body: some View {
        ClearHistoryPrompt(title: L("Clear all recent links?"), detail: L("This cannot be undone."),
            cancel: library.cancelHistoryClear, confirm: library.confirmHistoryClear)
    }
}

private struct ClearHistoryPrompt: View {
    let title: String
    let detail: String
    let cancel: () -> Void
    let confirm: () -> Void
    var confirmIdentifier = "sidebar-recent-history-confirmation"
    var confirmTitle = L("Clear history")
    var cancelIdentifier = "sidebar-history-clear-cancel"
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: "exclamationmark.triangle")
                .font(.system(size: 12, weight: .semibold))
            Text(detail).font(.caption).foregroundStyle(.secondary)
            HStack {
                Button(L("Cancel"), action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier(cancelIdentifier)
                Spacer()
                Button(confirmTitle, role: .destructive, action: confirm)
                    .accessibilityIdentifier(confirmIdentifier)
            }.buttonStyle(.bordered).controlSize(.small)
        }.padding(12).background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
    }
}

struct SidebarSectionDropDelegate: DropDelegate {
    static let dragType = UTType.text
    let library: LinkLibrary
    let destination: SidebarSection
    @Binding var draggedSection: SidebarSection?

    func validateDrop(info: DropInfo) -> Bool {
        draggedSection != nil && info.hasItemsConforming(to: [Self.dragType])
    }
    func dropEntered(info: DropInfo) {
        guard let source = draggedSection, source != destination else { return }
        library.reorderSection(source, onto: destination)
    }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool {
        guard draggedSection != nil else { return false }
        draggedSection = nil
        return true
    }
}
