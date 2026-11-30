import AppKit
import Combine
import CoreGraphics

/// Window Server metadata is enough to detect a borderless game. Reading it
/// uses neither screen pixels nor window titles.
enum FullscreenWindows {
    @MainActor static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    static func snapshot(processID: pid_t, displays: [CGDirectDisplayID]) -> Set<CGDirectDisplayID> {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let bounds = Dictionary(uniqueKeysWithValues: Set(displays).map { ($0, CGDisplayBounds($0)) })
        return coveredDisplays(processID: processID, displays: bounds, windows: windows)
    }

    static func coveredDisplays(processID: pid_t, displays: [CGDirectDisplayID: CGRect],
                                windows: [[String: Any]]) -> Set<CGDirectDisplayID> {
        let normalLevel = Int(CGWindowLevelForKey(.normalWindow))
        let foregroundBounds = windows.compactMap { window -> CGRect? in
            guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == processID,
                  ((window[kCGWindowLayer as String] as? NSNumber)?.intValue ?? Int.min) >= normalLevel,
                  ((window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0.01,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any] else { return nil }
            return CGRect(dictionaryRepresentation: bounds as CFDictionary)
        }
        // A maximized window normally reserves the menu bar or Dock. Allow
        // only the rounding at display boundaries, including Retina scaling.
        return Set(displays.compactMap { id, display in
            guard !display.isEmpty,
                  foregroundBounds.contains(where: { $0.insetBy(dx: -2, dy: -2).contains(display) }) else { return nil }
            return id
        })
    }
}

@MainActor
final class PanelFullscreenPolicy {
    enum Availability {
        case checking
        case systemFullscreen
        case displays(Set<CGDirectDisplayID>)

        @MainActor func blocks(_ screen: NSScreen?) -> Bool {
            switch self {
            case .checking: return false
            case .systemFullscreen: return true
            case .displays(let blocked): return screen.flatMap(FullscreenWindows.displayID).map(blocked.contains) == true
            }
        }

        @MainActor func allowsOpening(on screen: NSScreen?) -> Bool {
            if case .checking = self { return false }
            return !blocks(screen)
        }
    }

    enum Change { case environment, scanCompleted }
    let changes = PassthroughSubject<Change, Never>()

    private let library: LinkLibrary
    private let presentationOptions: () -> NSApplication.PresentationOptions
    private let fullscreenDisplays: (() -> Set<CGDirectDisplayID>)?
    private var observations = Set<AnyCancellable>()
    private var presentationObservation: NSKeyValueObservation?
    private var processID: pid_t?
    private var blockedDisplays: Set<CGDirectDisplayID>?
    private var nextCheck: TimeInterval = 0
    private var scan: Task<Void, Never>?

    var isEnabled: Bool { library.hidesInFullScreen }

    init(library: LinkLibrary,
         presentationOptions: @escaping () -> NSApplication.PresentationOptions = { NSApp.currentSystemPresentationOptions },
         fullscreenDisplays: (() -> Set<CGDirectDisplayID>)? = nil) {
        self.library = library
        self.presentationOptions = presentationOptions
        self.fullscreenDisplays = fullscreenDisplays
        library.$hidesInFullScreen.dropFirst()
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.environmentChanged() }
            .store(in: &observations)
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.publisher(for: name)
                .receive(on: RunLoop.main).sink { [weak self] _ in self?.environmentChanged() }
                .store(in: &observations)
        }
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.environmentChanged() }
            .store(in: &observations)
        presentationObservation = NSApp.observe(\.currentSystemPresentationOptions) { [weak self] _, _ in
            Task { @MainActor in self?.environmentChanged() }
        }
    }

    private func environmentChanged() {
        invalidate()
        changes.send(.environment)
    }

    private func invalidate() {
        scan?.cancel()
        scan = nil
        processID = nil
        blockedDisplays = nil
        nextCheck = 0
    }

    func availability() -> Availability {
        guard isEnabled else { return .displays([]) }
        if presentationOptions().contains(.fullScreen) { return .systemFullscreen }
        if let fullscreenDisplays { return .displays(fullscreenDisplays()) }
        guard let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              foreground != ProcessInfo.processInfo.processIdentifier else { return .displays([]) }
        if foreground != processID {
            invalidate()
            processID = foreground
        }
        if scan == nil, ProcessInfo.processInfo.systemUptime >= nextCheck {
            let displays = NSScreen.screens.compactMap(FullscreenWindows.displayID)
            scan = Task { [weak self] in
                let result = await Task.detached(priority: .utility) {
                    FullscreenWindows.snapshot(processID: foreground, displays: displays)
                }.value
                guard let self, !Task.isCancelled else { return }
                self.scan = nil
                self.nextCheck = ProcessInfo.processInfo.systemUptime + 0.25
                self.blockedDisplays = result
                self.changes.send(.scanCompleted)
            }
        }
        return blockedDisplays.map(Availability.displays) ?? .checking
    }
}
