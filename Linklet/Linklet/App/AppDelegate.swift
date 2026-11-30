import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var menuBarController: LinkletMenuBarController?
    private var isStoppingDownloads = false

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

    func applicationDidBecomeActive(_ notification: Notification) {
        model.siteData.mediaPermissions.refreshSystemStatus()
        model.refreshDefaultBrowserStatus()
        model.adBlockService.checkForUpdates()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        model.handleIncoming(urls: urls)
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        true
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
