import AppKit
import Combine
import CoreImage
import QuartzCore
import SwiftUI

@MainActor
enum PreviewWindowAppearance {
    static let initialContentSize = NSSize(width: 900, height: 650)
    static let minimumSize = NSSize(width: 640, height: 440)

    static var screenAtPointer: NSScreen? {
        let location = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(location) } ?? NSScreen.main
    }

    static func placementFrame(for window: NSWindow) -> NSRect {
        (window as? PreviewWindow)?.settledFrame ?? window.frame
    }

    static func place(_ window: NSWindow, on screen: NSScreen?, after reference: NSRect? = nil) {
        guard let visible = screen?.visibleFrame else { window.center(); return }
        let size = window.frame.size
        let origin = reference.map { NSPoint(x: $0.minX + 24, y: $0.maxY - size.height - 24) }
            ?? NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2)
        window.setFrame(WindowGeometryService.clamped(NSRect(origin: origin, size: size), to: visible), display: false)
    }

    static func apply(to window: NSWindow) {
        window.styleMask.insert(.fullSizeContentView)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isMovableByWindowBackground = true
        // WebKit refreshes hover and CSS cursors on mouse moves, including after
        // editing and dragging. NSWindow does not deliver these by default.
        window.acceptsMouseMovedEvents = true
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.animationBehavior = .none
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        window.minSize = minimumSize
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = true
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = true
        }
    }
}

struct PreviewWindowOpeningMotion {
    static let duration: TimeInterval = 0.4

    let destination: NSRect

    func frame(at fraction: CGFloat) -> NSRect {
        let scale: CGFloat
        switch fraction {
        case ..<0.54:
            let progress = 1 - pow(1 - fraction / 0.54, 3)
            scale = 0.88 + (1.024 - 0.88) * progress
        case ..<0.81:
            scale = 1.024 - 0.028 * Self.smoothStep((fraction - 0.54) / 0.27)
        default:
            scale = 0.996 + 0.004 * Self.smoothStep((fraction - 0.81) / 0.19)
        }

        let remaining = pow(1 - fraction, 3)
        let lift = 8 * remaining * (remaining + 2.12 * (1 - remaining))
        let width = destination.width * scale
        let height = destination.height * scale
        return NSRect(x: destination.midX - width / 2, y: destination.midY - lift - height / 2,
                      width: width, height: height)
    }

    private static func smoothStep(_ fraction: CGFloat) -> CGFloat {
        fraction * fraction * (3 - 2 * fraction)
    }
}

enum PreviewWindowClosingMotion {
    static let animationKey = "Linklet.ClosePreview"
    static let duration: TimeInterval = 0.17
    private static let blurName = "linkletClosingBlur"
    static let blurRadiusKeyPath = "filters.\(blurName).\(kCIInputRadiusKey)"

    static func makeBlurFilter() -> CIFilter? {
        guard let filter = CIFilter(name: "CIGaussianBlur") else { return nil }
        filter.name = blurName
        filter.setValue(0, forKey: kCIInputRadiusKey)
        return filter
    }

    static func animation(in layer: CALayer, toward target: CGPoint, reducedMotion: Bool,
                          hasBlur: Bool) -> CAAnimationGroup {
        let group = CAAnimationGroup()
        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        let startingOpacity = layer.opacity
        if reducedMotion {
            group.duration = 0.10
            opacity.values = [startingOpacity, 0]
            group.animations = [opacity]
        } else {
            let keyTimes: [NSNumber] = [0, 0.40, 0.76, 1]
            let transform = CAKeyframeAnimation(keyPath: "transform")
            // Transform translations use the parent layer's axes. The hosting view's
            // flipped local Y coordinate points in the opposite direction.
            let targetInParent = layer.convert(target, to: layer.superlayer)
            let pivot = layer.position
            transform.keyTimes = keyTimes
            transform.values = [(1.0, 1.0), (0.72, 0.80), (0.31, 0.42), (0.025, 0.045)].map { (x: CGFloat, y: CGFloat) in
                let offset = CATransform3DMakeTranslation((targetInParent.x - pivot.x) * (1 - x),
                                                         (targetInParent.y - pivot.y) * (1 - y), 0)
                let scale = CATransform3DScale(offset, x, y, 1)
                return NSValue(caTransform3D: CATransform3DConcat(scale, layer.transform))
            }
            transform.duration = duration
            opacity.keyTimes = keyTimes
            opacity.values = [startingOpacity, startingOpacity, startingOpacity * 0.82, 0]
            group.duration = duration
            var animations: [CAAnimation] = [transform, opacity]
            if hasBlur {
                let blur = CAKeyframeAnimation(keyPath: blurRadiusKeyPath)
                blur.duration = duration
                blur.keyTimes = [0, 0.56, 0.82, 1]
                // The surface is already shrinking, so the displayed blur stays subtle.
                blur.values = [0, 0, 7, 10]
                animations.append(blur)
            }
            group.animations = animations
        }
        opacity.duration = group.duration
        group.timingFunction = CAMediaTimingFunction(controlPoints: 0.36, 0.04, 0.70, 0.91)
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false
        return group
    }
}

final class PreviewWindow: NSWindow {
    weak var previewSession: PreviewSession?
    var escapeReturnApplication: NSRunningApplication? {
        didSet { stopWaitingForEscapeActivation() }
    }
    private var openingMotion: PreviewWindowOpeningMotion?
    private var openingTimer: Timer?
    private var escapeCloseTimer: Timer?
    private var isApplyingOpeningFrame = false
    private var closingAnimation: (id: UUID, layer: CALayer, ignoredMouseEvents: Bool, originalFilters: [CIFilter]?)?

    var settledFrame: NSRect { openingMotion?.destination ?? frame }
    var isOpening: Bool { openingMotion != nil }

    deinit {
        openingTimer?.invalidate()
        escapeCloseTimer?.invalidate()
    }

    func showOpening() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            makeKeyAndOrderFront(nil)
            return
        }
        alphaValue = 0
        makeKeyAndOrderFront(nil)
        let motion = PreviewWindowOpeningMotion(destination: frame)
        openingMotion = motion
        applyOpeningFrame(motion.frame(at: 0))

        let start = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.openingTimer === timer else { return }
                let fraction = (ProcessInfo.processInfo.systemUptime - start) / PreviewWindowOpeningMotion.duration
                guard fraction < 1, self.isVisible, !self.isMiniaturized else {
                    self.finishOpening()
                    return
                }
                self.advanceOpening(motion, fraction: fraction)
            }
        }
        openingTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func advanceOpening(_ motion: PreviewWindowOpeningMotion, fraction: CGFloat) {
        applyOpeningFrame(motion.frame(at: fraction))
        alphaValue = 1 - pow(1 - min(1, fraction / 0.22), 2)
    }

    private func applyOpeningFrame(_ frame: NSRect) {
        isApplyingOpeningFrame = true
        defer { isApplyingOpeningFrame = false }
        super.setFrame(frame, display: false)
    }

    func finishOpening() {
        guard !isApplyingOpeningFrame, let openingMotion else { return }
        openingTimer?.invalidate()
        openingTimer = nil
        applyOpeningFrame(openingMotion.destination)
        self.openingMotion = nil
        alphaValue = 1
        if let page = previewSession?.webView, let coordinator = page.navigationDelegate as? WebPreview.Coordinator {
            coordinator.scheduleHoverRefresh(in: page)
        }
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        finishOpening()
        super.setFrame(frameRect, display: flag)
    }

    override func setFrameOrigin(_ point: NSPoint) {
        finishOpening()
        super.setFrameOrigin(point)
    }

    func prepareWebContentForFocus() {
        acceptsMouseMovedEvents = true
        guard let page = previewSession?.webView, page.window === self,
              initialFirstResponder !== page else { return }
        initialFirstResponder = page
        makeFirstResponder(page)
    }

    func discardAfterClosing(controller: NSWindowController) {
        finishOpening()
        cancelClosingAnimation()
        escapeReturnApplication = nil
        previewSession = nil
        delegate = nil
        initialFirstResponder = nil
        makeFirstResponder(nil)
        // Detach before a new window can attach to the same preview session.
        contentViewController = nil
        // Finish AppKit's close event before releasing the controller's window.
        DispatchQueue.main.async { [controller] in controller.window = nil }
    }

    static func dismissPanel(_ panel: NSWindow?, returningFocusTo preview: PreviewWindow?) {
        guard let panel else { return }
        let wasKey = panel.isKeyWindow
        panel.orderOut(nil)
        // An animated dismissal can finish after the user has chosen another app or window.
        guard wasKey, NSApp.isActive, let preview, preview.isVisible, !preview.isMiniaturized,
              NSApp.keyWindow == nil else { return }
        preview.makeKeyAndOrderFront(nil)
    }

    override func sendEvent(_ event: NSEvent) {
        if closingAnimation != nil, event.type == .keyDown { return }
        if let page = previewSession?.webView, page.window === self,
           let coordinator = page.navigationDelegate as? WebPreview.Coordinator {
            coordinator.handlePointerEvent(event, in: page)
        }
        guard event.type == .keyDown,
              !event.isARepeat
        else {
            super.sendEvent(event)
            return
        }

        let commandModifiers = event.modifierFlags.intersection([
            .command,
            .control,
            .option,
            .shift
        ])

        if event.keyCode == 53, commandModifiers.isEmpty {
            // Local address handling consumes Escape outside IME composition.
            // Let native text input handle a remaining marked-text cancellation.
            if let editor = firstResponder as? NSTextView, editor.isFieldEditor {
                super.sendEvent(event)
                return
            }
            closeFromEscape()
            return
        }

        // Space belongs to the page, including WebKit text fields and media controls.
        super.sendEvent(event)
    }

    override func performClose(_ sender: Any?) {
        animateClosing { [weak self] in self?.performImmediateClose(sender) }
    }

    func performImmediateClose(_ sender: Any? = nil) {
        super.performClose(sender)
        cancelClosingAnimation()
    }

    private func closeFromEscape() {
        animateClosing { [weak self] in self?.closeReturningFocus() }
    }

    private func animateClosing(completion: @escaping () -> Void) {
        guard closingAnimation == nil, escapeCloseTimer == nil else { return }
        guard isVisible, !isMiniaturized, attachedSheet == nil, !styleMask.contains(.fullScreen),
              let content = contentView else {
            completion()
            return
        }
        finishOpening()
        content.wantsLayer = true
        guard let layer = content.layer else { completion(); return }
        let topLeft = NSPoint(x: content.bounds.minX,
                              y: content.isFlipped ? content.bounds.minY : content.bounds.maxY)
        let target = content.convertToLayer(topLeft)
        let reducedMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let blur = reducedMotion ? nil : PreviewWindowClosingMotion.makeBlurFilter()
        let originalFilters = blur == nil ? nil : content.contentFilters
        let animation = PreviewWindowClosingMotion.animation(in: layer, toward: target,
            reducedMotion: reducedMotion, hasBlur: blur != nil)
        let id = UUID()
        closingAnimation = (id, layer, ignoresMouseEvents, originalFilters)
        ignoresMouseEvents = true

        // Transform the composited preview so the web page keeps its viewport as the window contracts.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let blur, let originalFilters { content.contentFilters = originalFilters + [blur] }
        CATransaction.setCompletionBlock { [weak self] in
            DispatchQueue.main.async {
                guard self?.closingAnimation?.id == id else { return }
                completion()
            }
        }
        layer.add(animation, forKey: PreviewWindowClosingMotion.animationKey)
        CATransaction.commit()
    }

    fileprivate func cancelClosingAnimation() {
        guard let closing = closingAnimation else { return }
        closingAnimation = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        closing.layer.removeAnimation(forKey: PreviewWindowClosingMotion.animationKey)
        if let filters = closing.originalFilters { contentView?.contentFilters = filters }
        CATransaction.commit()
        ignoresMouseEvents = closing.ignoredMouseEvents
    }

    private func closeReturningFocus() {
        guard escapeCloseTimer == nil else { return }
        guard isKeyWindow, NSApp.isActive, let application = escapeReturnApplication, !application.isTerminated else {
            performImmediateClose()
            return
        }
        NSApp.yieldActivation(to: application)
        guard application.activate(from: .current), NSApp.isActive else {
            performImmediateClose()
            return
        }

        // Closing a key window while Linklet is active can raise another preview.
        // Wait briefly for the app handoff, with a deadline if macOS declines it.
        let deadline = ProcessInfo.processInfo.systemUptime + 0.15
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.escapeCloseTimer === timer else { return }
                guard !NSApp.isActive || ProcessInfo.processInfo.systemUptime >= deadline else { return }
                self.stopWaitingForEscapeActivation()
                self.performImmediateClose()
            }
        }
        escapeCloseTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopWaitingForEscapeActivation() {
        escapeCloseTimer?.invalidate()
        escapeCloseTimer = nil
    }
}

@MainActor
final class PreviewWindowController: NSWindowController, NSWindowDelegate {
    private static let initialContentSize = PreviewWindowAppearance.initialContentSize
    private unowned let model: AppModel
    private var cancellables = Set<AnyCancellable>()
    private var geometry: WebsiteWindowGeometry!
    private var hasAppliedInitialSize = false
    private var initialPositionReferenceFrame: NSRect?

    var isVisible: Bool { window?.isVisible == true }

    init(model: AppModel) {
        self.model = model

        let panel = PreviewWindow(
            contentRect: NSRect(origin: .zero, size: Self.initialContentSize),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.title = "Linklet"
        panel.previewSession = model.previewSession
        PreviewWindowAppearance.apply(to: panel)
        panel.level = model.keepsPreviewVisibleWhenInactive && model.keepsPreviewAboveOtherWindows
            ? .floating
            : .normal
        panel.hidesOnDeactivate = !model.keepsPreviewVisibleWhenInactive
        super.init(window: panel)
        panel.delegate = self
        geometry = WebsiteWindowGeometry(window: panel, service: model.windowGeometry, registry: model.windowRegistry)
        model.previewSession.onWindowURLCommitted = { [weak self] url in self?.geometry.committed(url) }
        Publishers.CombineLatest(model.previewSession.$pageTitle, model.previewSession.$currentURL)
            .map { pageTitle, url in
                let title = pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                if !title.isEmpty { return title }
                if let host = url?.host, !host.isEmpty { return host }
                return L("Preview")
            }
            .removeDuplicates()
            .sink { [weak panel] title in panel?.title = title }
            .store(in: &cancellables)
        let hostingController = NSHostingController(rootView: PreviewRootView(model: model))
        // AppKit owns the window size; the initially empty WebView must not shrink it.
        hostingController.sizingOptions = []
        panel.contentViewController = hostingController
        hostingController.view.setAccessibilityIdentifier("Linklet.PreviewChrome")

        Publishers.CombineLatest(
            model.$keepsPreviewVisibleWhenInactive,
            model.$keepsPreviewAboveOtherWindows
        )
            .removeDuplicates { previous, current in
                previous.0 == current.0 && previous.1 == current.1
            }
            .sink { [weak panel] settings in
                let (keepsVisible, staysAbove) = settings
                panel?.hidesOnDeactivate = !keepsVisible
                panel?.level = keepsVisible && staysAbove ? .floating : .normal
            }
            .store(in: &cancellables)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func prepare() {
        guard let window else { return }
        _ = window.contentViewController?.view
        window.contentView?.layoutSubtreeIfNeeded()
        if !hasAppliedInitialSize {
            window.setContentSize(Self.initialContentSize)
            window.contentView?.layoutSubtreeIfNeeded()
            hasAppliedInitialSize = true
        }
    }

    func positionInitially(after frame: NSRect) {
        initialPositionReferenceFrame = frame
    }

    func show(url: URL, restoring position: PagePosition? = nil, returnFocusTo source: NSRunningApplication? = nil) {
        if let preview = window as? PreviewWindow {
            preview.cancelClosingAnimation()
            preview.escapeReturnApplication = source
        }
        present(initialURL: url) {
            model.previewSession.load(url, restoring: position)
        }
    }

    func showWelcome() {
        present { model.previewSession.showWelcome(isDefault: model.isDefaultBrowser) }
    }

    private func present(initialURL: URL? = nil, load: () -> Void) {
        guard let window else { return }
        prepare()
        // Become a regular app before activation so macOS records this open as
        // the latest Command-Tab activity rather than appending us to the end.
        let startsFromMenuBar = NSApp.activationPolicy() == .accessory && !NSApp.isActive
        let previousFrontmost = startsFromMenuBar ? NSWorkspace.shared.frontmostApplication?.processIdentifier : nil
        model.makeAppVisibleInDock()
        let isOpeningNewPage = initialURL != nil && !window.isVisible
        if !window.isVisible {
            window.setContentSize(Self.initialContentSize)
            let reference = initialPositionReferenceFrame
            initialPositionReferenceFrame = nil
            let screen = reference.flatMap { frame in
                NSScreen.screens.first { $0.frame.contains(NSPoint(x: frame.midX, y: frame.midY)) }
            } ?? PreviewWindowAppearance.screenAtPointer
            let restored = geometry.begin(at: initialURL, fallbackScreen: screen)
            if !restored {
                PreviewWindowAppearance.place(window, on: screen, after: reference)
            }
            geometry.placeForPresentation(restored: restored)
        } else { _ = geometry.begin(at: initialURL) }
        load()
        window.contentView?.layoutSubtreeIfNeeded()
        (window as? PreviewWindow)?.prepareWebContentForFocus()
        model.windowRegistry.register(window, session: model.previewSession, geometry: geometry)
        if !NSApp.isActive { model.windowRegistry.pendingFocusWindow = window }
        if isOpeningNewPage, let preview = window as? PreviewWindow { preview.showOpening() }
        else { window.makeKeyAndOrderFront(nil) }
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        model.updateDockVisibilitySoon()

        if startsFromMenuBar, !NSApp.isActive {
            // The first window can be ordered before WindowServer applies the
            // app's switch from accessory to regular. Retry once after layout.
            DispatchQueue.main.async { [weak window] in
                guard let window, window.isVisible, !NSApp.isActive,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == previousFrontmost,
                      NSApp.orderedWindows.first(where: { $0 is PreviewWindow && $0.isVisible }) === window
                else { return }
                NSRunningApplication.current.activate(options: [.activateIgnoringOtherApps])
                window.makeKeyAndOrderFront(nil)
            }
        }
    }

    func windowDidMove(_ notification: Notification) {
        geometry.save()
    }

    func windowDidResize(_ notification: Notification) {
        geometry.save()
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        (window as? PreviewWindow)?.finishOpening()
    }

    func windowWillMove(_ notification: Notification) {
        (window as? PreviewWindow)?.finishOpening()
    }

    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? PreviewWindow else { return }
        panel.finishOpening()
        geometry.save()
        let owner = model
        owner.windowRegistry.unregister(owner.previewSession.windowID)
        owner.previewWindowDidClose(self)
        panel.discardAfterClosing(controller: self)
    }
}
