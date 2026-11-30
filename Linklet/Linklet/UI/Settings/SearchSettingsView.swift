import AppKit
import SwiftUI

struct SearchSettingsView: View {
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var settings: SearchSettings
    let showSearch: () -> Void
    let showFullscreenSettings: () -> Void
    @State private var recording = false
    @State private var eventMonitor: Any?

    var body: some View {
        SettingsContent {
            SettingsGroup {
                SettingsToggle(L("Enable Quick Search"),
                    detail: L("Open the search panel from the Linklet menu, with a shortcut, or by pointing at the notch."),
                    isOn: Binding(get: { settings.isEnabled }, set: settings.setEnabled))
                    .accessibilityIdentifier("settings-quick-search-enabled")
            }
            Group {
                SettingsGroup(L("Display")) {
                    SettingsPicker(L("Panel style"), detail: L(settings.panelDesign == .notch
                        ? "Opens at the top edge. On a Mac with a notch, you can hover to open it."
                        : "Opens in a floating panel."),
                        selection: Binding(get: { settings.panelDesign }, set: settings.setPanelDesign)) {
                        ForEach(SearchPanelDesign.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .accessibilityIdentifier("settings-search-panel-style")
                    SettingsToggle(L("Show search engine icon"), isOn: Binding(get: { settings.showsEngineIcon }, set: settings.setShowsEngineIcon))
                    SettingsToggle(L("Show bookmarks"), isOn: Binding(get: { settings.showsFavoriteSites }, set: settings.setShowsFavoriteSites))
                }
                SettingsGroup(L("Panel Activation"), note: L("Web addresses open directly. Other text is sent to your search engine.")) {
                    SettingsLabel(L("Keyboard shortcut")) {
                        HStack(spacing: 8) {
                            Button(recording ? L("Press a shortcut…") : settings.shortcut?.title ?? L("Set Shortcut…")) {
                                if recording { stopRecording() } else { startRecording() }
                            }.help(L("Press Escape to cancel recording"))
                            if settings.shortcut != nil {
                                Button { stopRecording(); settings.setShortcut(nil) } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.plain).foregroundStyle(.secondary)
                                    .accessibilityLabel(L("Remove shortcut"))
                            }
                        }
                    }
                    if let error = settings.shortcutError { Text(error).font(.caption).foregroundStyle(.red) }
                    SettingsLabel(L("Quick Search")) {
                        Button(L("Open")) { stopRecording(); showSearch() }
                    }
                }
            }
            .disabled(!settings.isEnabled)
            SettingsGroup(L("Searching the Web")) {
                SettingsPicker(L("Search engine"), detail: L("Also used for searches from the preview window’s address bar."),
                               selection: Binding(get: { settings.engine }, set: settings.setEngine)) {
                    ForEach(SearchEngine.allCases) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("settings-search-engine")
            }
            FullscreenSettingsLink(action: showFullscreenSettings)
        }
        .onChange(of: settings.isEnabled) { enabled in if !enabled { stopRecording() } }
        .onDisappear { stopRecording() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            if recording { stopRecording() }
        }
    }

    private func startRecording() {
        settings.shortcutError = nil
        settings.suspendShortcut()
        recording = true
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { stopRecording(); return nil }
            guard !event.isARepeat else { return nil }
            guard let shortcut = SearchShortcut(event: event) else {
                settings.shortcutError = L("Choose a combination with ⌘, ⌥ or ⌃.")
                return nil
            }
            if settings.setShortcut(shortcut) { stopRecording() }
            else { settings.suspendShortcut() }
            return nil
        }
    }

    private func stopRecording() {
        guard recording else { return }
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        eventMonitor = nil
        recording = false
        settings.resumeShortcut()
    }
}
