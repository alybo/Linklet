import AppKit
import SwiftUI

@MainActor
final class DownloadEdgeWindowController {
    private let library: LinkLibrary
    private let downloads: DownloadManager
    private let reduceMotion: () -> Bool
    private let presentation = DownloadEdgePresentation()
    let reveal = SidebarRevealState()
    private let rowSizeSource = NSTableView()
    private var animationTimer: Timer?
    private var geometry: DownloadEdgeGeometry?
    private(set) var window: SidebarPanel?

    init(library: LinkLibrary, downloads: DownloadManager, reduceMotion: @escaping () -> Bool) {
        self.library = library
        self.downloads = downloads
        self.reduceMotion = reduceMotion
        rowSizeSource.rowSizeStyle = .default
    }

    deinit { animationTimer?.invalidate() }

    /// Returns whether this part of the screen edge belongs to downloads.
    func poll(at point: NSPoint, transfers: [DownloadItem]) -> Bool {
        let isVisible = window?.isVisible == true
        let isInside = isVisible && geometry?.contains(point, expanded: presentation.isExpanded) == true
        let staysExpanded = isVisible && isInside && (presentation.isExpanded || !transfers.isEmpty)
        guard staysExpanded || !transfers.isEmpty,
              let screen = (isVisible ? window?.screen : nil)
                ?? NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main else {
            hide()
            return false
        }

        // Keep the same rows in place while the pointer is on the open list.
        // Completed rows remain visible in that list until the pointer leaves.
        let displayed = staysExpanded ? presentation.items : []
        let displayedIDs = Set(displayed.map(\.id))
        let items = displayed + transfers.filter { !displayedIDs.contains($0.id) }
        if items.map(\.id) != presentation.items.map(\.id) { presentation.items = items }

        let rowSize: SidebarRowSize
        switch rowSizeSource.effectiveRowSizeStyle {
        case .small: rowSize = .small
        case .large: rowSize = .large
        default: rowSize = .medium
        }
        let layout = SidebarMetrics(rowSize: rowSize)
        let nextGeometry = DownloadEdgeGeometry(screenFrame: screen.frame, visibleFrame: screen.visibleFrame,
            preferredWidth: library.sidebarWidth, layout: layout, count: items.count)
        let panel = window ?? makeWindow()
        panel.keepsGlassAppearanceActive = library.sidebarAppearance == .glass && SidebarAppearance.supportsGlass
        let compactWidthChanged = geometry?.compactProgress != nextGeometry.compactProgress
        if geometry != nextGeometry || !isVisible {
            geometry = nextGeometry
            presentation.layout = layout
            presentation.visibleRows = nextGeometry.visibleRows
            presentation.rowsHeight = nextGeometry.rowsHeight
            presentation.compactProgress = nextGeometry.compactProgress
            panel.setFrame(nextGeometry.frame, display: false)
        }
        if !isVisible {
            reveal.progress = 0
            reveal.shoulderProgress = 0
            setExpanded(false, animated: !reduceMotion())
            panel.orderFrontRegardless()
        } else if presentation.isExpanded != staysExpanded {
            setExpanded(staysExpanded, animated: !reduceMotion())
        } else if compactWidthChanged {
            setExpanded(staysExpanded, animated: false)
        }
        let containsPointer = nextGeometry.contains(point, expanded: staysExpanded)
        let localPointer = staysExpanded && containsPointer ? nextGeometry.localPoint(point) : nil
        if presentation.pointer != localPointer { presentation.pointer = localPointer }
        return containsPointer
    }

    func hide() {
        guard window?.isVisible == true else { return }
        stopAnimation()
        window?.orderOut(nil)
        window?.ignoresMouseEvents = true
        geometry = nil
        presentation.isExpanded = false
        presentation.pointer = nil
        presentation.items = []
    }

    private func makeWindow() -> SidebarPanel {
        let panel = SidebarPanel(contentRect: NSRect(x: 0, y: 0, width: 280, height: 140),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.allowsKeyboardFocus = false
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.animationBehavior = .none
        panel.title = SidebarSection.downloads.title
        panel.setAccessibilityIdentifier("linklet-download-edge")
        let hosting = NSHostingController(rootView: DownloadEdgeSurface(
            library: library, presentation: presentation, reveal: reveal,
            cancel: { [weak downloads] id in downloads?.cancel(id) }))
        hosting.sizingOptions = []
        panel.contentViewController = hosting
        window = panel
        return panel
    }

    private func setExpanded(_ expanded: Bool, animated: Bool) {
        guard let geometry else { return }
        presentation.isExpanded = expanded
        window?.ignoresMouseEvents = !expanded
        stopAnimation()
        let target: CGFloat = expanded ? 1 : geometry.compactProgress
        let start = reveal.progress
        let shoulderStart = reveal.shoulderProgress
        guard animated, target != start else {
            reveal.progress = target
            reveal.shoulderProgress = 1
            return
        }
        let opening = target > start
        let startTime = ProcessInfo.processInfo.systemUptime
        let duration = opening ? SidebarWindowController.revealDuration : SidebarWindowController.concealDuration
        let tick = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.animationTimer === timer else { return }
                let fraction = min(1, (ProcessInfo.processInfo.systemUptime - startTime) / duration)
                let progress = SidebarWindowController.motionProgress(fraction, opening: opening)
                self.reveal.progress = start + (target - start) * progress
                if shoulderStart < 1 {
                    let shoulder = SidebarWindowController.shoulderMotionProgress(fraction, opening: opening)
                    self.reveal.shoulderProgress = shoulderStart + (1 - shoulderStart) * shoulder
                }
                if fraction >= 1 { self.stopAnimation() }
            }
        }
        animationTimer = tick
        RunLoop.main.add(tick, forMode: .common)
    }

    private func stopAnimation() {
        animationTimer?.invalidate()
        animationTimer = nil
    }
}

private struct DownloadEdgeGeometry: Equatable {
    let frame: NSRect
    let compactProgress: CGFloat
    let visibleRows: Int
    let rowsHeight: CGFloat
    // The body's straight edge is inset from the shoulders of the contour.
    static let contentInset = SidebarLayout.verticalInset + SidebarContour.cornerRadiusLimit

    @MainActor
    init(screenFrame: NSRect, visibleFrame: NSRect, preferredWidth: CGFloat, layout: SidebarMetrics, count: Int) {
        let width = SidebarWindowController.clampedWidth(preferredWidth, screenFrame: screenFrame, visibleFrame: visibleFrame)
        compactProgress = min(1, (2 * SidebarLayout.inset + layout.iconSize) / width)
        let overhead = 2 * Self.contentInset + layout.sectionHeaderHeight + layout.rowGap
        let rowStride = Self.rowHeight(for: layout) + layout.rowGap
        let overflowHeight = layout.labelSize + 4
        let maxRowsHeight = visibleFrame.height * 0.55 - overhead - overflowHeight
        visibleRows = min(count, max(1, Int((maxRowsHeight + layout.rowGap) / rowStride)))
        rowsHeight = CGFloat(visibleRows) * rowStride - layout.rowGap
        let height = overhead + rowsHeight + (count > visibleRows ? overflowHeight : 0)
        let bottomGap = max(0, min(48, visibleFrame.height - height))
        frame = NSRect(x: screenFrame.minX, y: visibleFrame.minY + bottomGap, width: width, height: height)
    }

    @MainActor static func rowHeight(for layout: SidebarMetrics) -> CGFloat {
        max(layout.rowHeight, ceil((layout.labelSize + max(10, layout.labelSize - 2)) * 1.25))
    }

    func localPoint(_ point: NSPoint) -> NSPoint {
        NSPoint(x: point.x - frame.minX, y: frame.maxY - point.y)
    }

    func contains(_ point: NSPoint, expanded: Bool) -> Bool {
        return SidebarContour(revealProgress: expanded ? 1 : compactProgress)
            .path(in: CGRect(origin: .zero, size: frame.size)).contains(localPoint(point))
    }
}

@MainActor
private final class DownloadEdgePresentation: ObservableObject {
    @Published var isExpanded = false
    @Published var items: [DownloadItem] = []
    @Published var layout = SidebarMetrics(rowSize: .medium)
    @Published var visibleRows = 1
    @Published var rowsHeight: CGFloat = 0
    @Published var compactProgress: CGFloat = 0
    @Published var pointer: NSPoint?
}

private struct DownloadEdgeSurface: View {
    static let coordinateSpace = "download-edge"
    @ObservedObject var library: LinkLibrary
    @ObservedObject var presentation: DownloadEdgePresentation
    @ObservedObject var reveal: SidebarRevealState
    let cancel: (UUID) -> Void

    var body: some View {
        let layout = presentation.layout
        let detailProgress = (reveal.progress - presentation.compactProgress) / max(0.001, 1 - presentation.compactProgress)
        let detailOpacity = Double(min(1, max(0, detailProgress)))
        SidebarRevealSurface(reveal: reveal, appearance: library.sidebarAppearance, anchorsContent: true) {
            VStack(alignment: .leading, spacing: layout.rowGap) {
                SidebarSectionLabel(section: .downloads, layout: layout, count: 0, titleOpacity: detailOpacity)
                    .frame(height: layout.sectionHeaderHeight)
                    .padding(.leading, SidebarLayout.inset - SidebarLayout.sectionHeaderOutdent)
                    .accessibilityHidden(!presentation.isExpanded)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: layout.rowGap) {
                            ForEach(presentation.items) { item in
                                DownloadEdgeRow(item: item, layout: layout, isExpanded: presentation.isExpanded,
                                    detailOpacity: detailOpacity, pointer: presentation.pointer, cancel: { cancel(item.id) })
                            }
                        }
                        .padding(.horizontal, SidebarLayout.inset)
                    }
                    .scrollIndicators(.hidden)
                    .scrollDisabled(!presentation.isExpanded || presentation.items.count <= presentation.visibleRows)
                    .onChange(of: presentation.isExpanded) { _, expanded in
                        if !expanded, let first = presentation.items.first { proxy.scrollTo(first.id, anchor: .top) }
                    }
                }
                .frame(height: presentation.rowsHeight)
            }
            .padding(.vertical, DownloadEdgeGeometry.contentInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .overlay(alignment: .bottomLeading) {
                if !presentation.isExpanded, presentation.items.count > presentation.visibleRows {
                    Text("+\(presentation.items.count - presentation.visibleRows)")
                        .font(layout.emptyFont.monospacedDigit())
                        .foregroundStyle(SidebarLayout.groupColor)
                        .frame(width: layout.iconSize)
                        .padding(.leading, SidebarLayout.inset)
                        .padding(.bottom, DownloadEdgeGeometry.contentInset)
                }
            }
        }
        .coordinateSpace(name: Self.coordinateSpace)
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
    }
}

private struct DownloadEdgeRow: View {
    @ObservedObject var item: DownloadItem
    let layout: SidebarMetrics
    let isExpanded: Bool
    let detailOpacity: Double
    let pointer: NSPoint?
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: layout.iconGap) {
            SidebarDownloadIcon(item: item, layout: layout)
            HStack(spacing: layout.iconGap) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(item.filename).font(layout.labelFont).lineLimit(1).truncationMode(.middle)
                    Text(item.status).font(layout.emptyFont).foregroundStyle(SidebarLayout.groupColor).lineLimit(1)
                }
                Spacer(minLength: 0)
                if item.isTransferring { progressAction }
            }
            .opacity(detailOpacity)
            .accessibilityHidden(!isExpanded)
        }
        .frame(height: DownloadEdgeGeometry.rowHeight(for: layout))
        .accessibilityElement(children: isExpanded ? .contain : .ignore)
        .accessibilityLabel("\(item.filename), \(item.status)")
        .accessibilityActions {
            if isExpanded && item.canCancel {
                Button(L("Cancel download of %@", item.filename), action: cancel)
            }
        }
        .accessibilityIdentifier("download-edge-row-\(item.id.uuidString)")
    }

    private var progressAction: some View {
        let label = Text(item.percentComplete ?? "–")
            .font(layout.emptyFont.monospacedDigit()).foregroundStyle(SidebarLayout.groupColor)
        return label.hidden()
            .frame(minWidth: SidebarCancelDownloadButton.size, minHeight: SidebarCancelDownloadButton.size)
            .overlay {
                GeometryReader { geometry in
                    // The shared edge polling also works when this panel is not key.
                    let rect = geometry.frame(in: .named(DownloadEdgeSurface.coordinateSpace))
                    if item.canCancel, detailOpacity >= 0.99, let pointer, rect.contains(pointer) {
                        SidebarCancelDownloadButton(filename: item.filename, cancel: cancel)
                            .accessibilityIdentifier("download-edge-cancel-\(item.id.uuidString)")
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                    } else {
                        label.accessibilityIdentifier("download-edge-percent-\(item.id.uuidString)")
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                    }
                }
            }
    }
}
