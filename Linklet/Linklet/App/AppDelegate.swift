import AppKit
import Carbon
import Combine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var menuBarController: LinkletMenuBarController?
    private var isStoppingDownloads = false
    private let incomingLinkFocus = IncomingLinkFocus()
    private var previousForegroundApplication: NSRunningApplication?
    private var foregroundObservation: AnyCancellable?

    func applicationWillFinishLaunching(_ notification: Notification) {
        let workspace = NSWorkspace.shared
        previousForegroundApplication = externalApplication(workspace.frontmostApplication)
        foregroundObservation = workspace.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self, let application = self.externalApplication(
                    note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                ) else { return }
                self.previousForegroundApplication = application
            }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        menuBarController = LinkletMenuBarController(model: model)
        model.startSearchShortcut()
        model.startSidebar()
        model.showWelcomeIfNeeded()
        // Installed-browser discovery touches application bundles and can wait
        // until the first window is visible. Settings shares this discovery task.
        Task { await model.refreshTargets() }
        model.appUpdates.start()
        model.startSiteDataMaintenance()
        model.updateDockVisibilitySoon()
    }

    func applicationDidResignActive(_ notification: Notification) {
        incomingLinkFocus.finish(for: NSApp)
        guard !model.siteData.mediaPermissions.hasPendingOrActiveCapture else { return }
        model.previewApplicationDidHide()
    }

    func applicationDidHide(_ notification: Notification) {
        guard !model.siteData.mediaPermissions.hasPendingOrActiveCapture else { return }
        model.previewApplicationDidHide()
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.downloads.cancelAll()
        model.previewDidEnd()
        model.linkLibrary.flushHistory()
        model.siteData.flushVisits()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isStoppingDownloads else { return .terminateLater }
        guard model.downloads.hasPendingWork else { return .terminateNow }
        if model.downloads.hasActiveDownloads {
            let alert = NSAlert()
            alert.messageText = L("Downloads in progress")
            alert.informativeText = L("Quitting Linklet will stop unfinished downloads.")
            alert.addButton(withTitle: L("Keep downloading"))
            alert.addButton(withTitle: L("Quit and stop downloads"))
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        }
        isStoppingDownloads = true
        Task { @MainActor in
            await model.downloads.stopForTermination()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillBecomeActive(_ notification: Notification) {
        // A preview ordered by Linklet itself is already the intended key window.
        let requested = model.windowRegistry.pendingFocusWindow
        model.windowRegistry.pendingFocusWindow = nil
        guard requested?.isVisible != true else { return }
        incomingLinkFocus.prepare(for: NSApp)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        model.siteData.mediaPermissions.refreshSystemStatus()
        model.refreshDefaultBrowserStatus()
        model.adBlockService.checkForUpdates()
        incomingLinkFocus.restoreIfNoLinkArrives(for: NSApp)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        model.handleIncoming(urls: urls, returnFocusTo: incomingURLSource())
        incomingLinkFocus.finish(for: application)
    }

    private func incomingURLSource() -> NSRunningApplication? {
        let senderPID = NSAppleEventManager.shared().currentAppleEvent?
            .attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value
        if let senderPID {
            guard senderPID != ProcessInfo.processInfo.processIdentifier else { return nil }
            if let sender = externalApplication(NSRunningApplication(processIdentifier: senderPID)),
               sender.activationPolicy == .regular {
                return sender
            }
        }
        // A command-line opener or system broker may send the event on behalf of the user-facing app.
        return externalApplication(NSWorkspace.shared.frontmostApplication)
            ?? externalApplication(previousForegroundApplication)
    }

    private func externalApplication(_ application: NSRunningApplication?) -> NSRunningApplication? {
        guard let application, !application.isTerminated, application.activationPolicy != .prohibited,
              application.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        return application
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        incomingLinkFocus.finish(for: sender)
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let closeAll = NSMenuItem(
            title: L("Close All Windows"), action: #selector(closeAllWindowsFromDock(_:)), keyEquivalent: ""
        )
        closeAll.target = self
        closeAll.isEnabled = model.hasOpenWindows
        menu.addItem(closeAll)

        return menu
    }

    @objc private func closeAllWindowsFromDock(_ sender: Any?) { model.closeAllWindows() }

}

/// Launch Services can activate Linklet before delivering its URL. Give AppKit
/// a temporary key window so it leaves the old document behind the sending app.
@MainActor
final class IncomingLinkFocus {
    private var placeholder: NSWindow?
    private weak var previous: NSWindow?
    private var fallback: Task<Void, Never>?

    func prepare(for application: NSApplication) {
        guard placeholder == nil else { return }
        let candidates = application.orderedWindows.filter { $0.isVisible && $0.canBecomeKey && !$0.isMiniaturized }
        guard let previous = candidates.first(where: \.isMainWindow) ?? candidates.first else { return }
        if NSEvent.pressedMouseButtons != 0 {
            let clicked = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
            if candidates.contains(where: { $0.windowNumber == clicked }) { return }
        }

        let window = NSWindow(contentRect: NSRect(origin: NSEvent.mouseLocation, size: NSSize(width: 1, height: 1)),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.isExcludedFromWindowsMenu = true
        window.isRestorable = false
        window.animationBehavior = .none
        window.collectionBehavior = [.moveToActiveSpace, .transient, .ignoresCycle]
        self.previous = previous
        placeholder = window
        window.orderFrontRegardless()
        window.makeKey()
    }

    func restoreIfNoLinkArrives(for application: NSApplication) {
        guard placeholder != nil else { return }
        fallback?.cancel()
        fallback = Task { [weak self, weak application] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let application else { return }
            self?.finish(for: application)
        }
    }

    func finish(for application: NSApplication) {
        guard let window = placeholder else { return }
        fallback?.cancel()
        fallback = nil
        if application.isActive, application.keyWindow == nil || application.keyWindow === window,
           let previous, previous.isVisible, !previous.isMiniaturized {
            previous.makeKeyAndOrderFront(nil)
        }
        window.orderOut(nil)
        placeholder = nil
        previous = nil
    }
}
