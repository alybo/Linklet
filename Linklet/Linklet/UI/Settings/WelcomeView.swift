import AppKit
import Combine
import SwiftUI
import WebKit

@MainActor
final class WelcomeWindowController: NSWindowController, NSWindowDelegate {
    private unowned let model: AppModel

    init(model: AppModel) {
        self.model = model
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 650),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.contentMinSize = NSSize(width: 680, height: 590)
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func present() {
        guard let window else { return }
        window.title = L("Welcome to Linklet")
        let host = NSHostingController(rootView: WelcomeView(model: model))
        host.sizingOptions = []
        window.contentViewController = host
        window.setContentSize(NSSize(width: 760, height: 650))
        PreviewWindowAppearance.place(window, on: PreviewWindowAppearance.screenAtPointer)
        model.makeAppVisibleInDock()
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) { model.welcomeDidClose() }
}

enum WelcomeStep: Int, CaseIterable {
    case introduction, tutorial, setup, ready
}

struct WelcomeView: View {
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject private var searchSettings: SearchSettings
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var step: WelcomeStep
    @State private var selectedMode: WelcomeMode?
    @State private var isApplyingMode = false
    @State private var confirmsQuickPreview = false
    @FocusState private var focusedMode: WelcomeMode?
    private let closeModePicker: (() -> Void)?

    init(model: AppModel, initialStep: WelcomeStep = .introduction, closeModePicker: (() -> Void)? = nil) {
        self.model = model
        self.searchSettings = model.searchSettings
        self.closeModePicker = closeModePicker
        _step = State(initialValue: initialStep)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 18) {
                    switch step {
                    case .introduction: introduction
                    case .tutorial:
                        heading("Try it yourself", "This is a Linklet window. Try the highlighted controls.")
                        WelcomeTutorialView(model: model, close: { step = .setup })
                    case .setup: setup
                    case .ready: ready
                    }
                }
                .padding(.horizontal, 26).padding(.vertical, 20)
                .frame(maxWidth: 860).frame(maxWidth: .infinity)
            }
            Divider()
            HStack(spacing: 14) {
                if let closeModePicker {
                    Button(L("Cancel"), action: closeModePicker).keyboardShortcut(.cancelAction)
                        .disabled(isApplyingMode)
                    Spacer()
                    Button(L("Apply Mode"), action: advance)
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .disabled(selectedMode == nil || isApplyingMode)
                        .accessibilityIdentifier("settings-apply-mode")
                } else if step == .ready {
                    Spacer()
                    Button(L("Open Settings")) { model.showSettings(page: .general) }
                    if searchSettings.isEnabled {
                        Button(L("Open Quick Search"), action: model.openQuickSearch)
                    }
                    Button(L("Open Example Page")) {
                        model.showPreview(url: URL(string: "https://example.com/")!)
                    }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                } else {
                    Button(L(step == .introduction ? "Skip" : "Back")) {
                        step = step == .introduction ? .setup : (step == .tutorial ? .introduction : .tutorial)
                    }.buttonStyle(.plain).foregroundStyle(.secondary)
                        .disabled(isApplyingMode)
                    Spacer()
                    HStack(spacing: 6) {
                        ForEach(0..<3) { index in
                            Capsule().fill(index == step.rawValue ? Color.accentColor : Color.secondary.opacity(0.28))
                                .frame(width: index == step.rawValue ? 17 : 6, height: 6)
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(L("%d of %d", step.rawValue + 1, 3))
                    Spacer()
                    Button(L(step == .introduction ? "Try It" : step == .tutorial ? "Continue" : "Get Started"),
                           action: advance)
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .disabled(step == .setup && (selectedMode == nil || isApplyingMode))
                }
            }
            .controlSize(.large)
            .padding(.horizontal, 26).padding(.vertical, 14)
            .background(.bar)
        }
        .background(colorScheme == .dark ? Color(red: 0.08, green: 0.10, blue: 0.14) : Color(red: 0.96, green: 0.97, blue: 0.99))
        .environment(\.locale, Locale(identifier: language.code))
        .toolbar {
            if closeModePicker == nil {
                ToolbarItem(placement: .automatic) {
                    Picker(L("Language"), selection: Binding(get: { language.selection }, set: model.setLanguage)) {
                        Text(L("Same as macOS")).tag("system")
                        Text("Русский").tag("ru")
                        Text("English").tag("en")
                    }.labelsHidden().fixedSize()
                }
            }
        }
        .alert(L("Switch to Quick Preview?"), isPresented: $confirmsQuickPreview) {
            Button(L("Cancel"), role: .cancel) {}
            Button(L("Delete and Continue"), role: .destructive, action: applySelectedMode)
        } message: {
            Text(quickPreviewWarning)
        }
        .interactiveDismissDisabled(isApplyingMode)
        .onExitCommand {
            guard !isApplyingMode else { return }
            if let closeModePicker { closeModePicker() }
            else if step == .tutorial { step = .setup }
            else { model.closeWelcome() }
        }
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().scaledToFit().frame(width: 54, height: 54)
                    .accessibilityHidden(true)
                heading("Welcome to Linklet", "Browse in a compact window alongside your work.")
            }
            WelcomeArtwork(.preview, height: 236) {
                WelcomeInterfaceIllustration()
            }
            HStack(alignment: .top, spacing: 12) {
                feature("macwindow", .preview, "Links alongside your work", "Pages open in a compact window.")
                feature("magnifyingglass", .search, "Search and bookmarks", "Search, save, and return to what matters.")
                feature("arrow.up.forward.app", .setup, "Another browser", "Open the original link in your chosen browser.")
            }
        }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 16) {
            heading("Choose a Linklet mode", "You can change these settings later.")
            HStack(alignment: .top, spacing: 12) {
                ForEach(WelcomeMode.allCases, content: modeCard)
            }
            .disabled(isApplyingMode)
            if closeModePicker == nil {
                DefaultBrowserSetting(model: model, isInWelcome: true)
                    .padding(16)
                    .welcomeCard()
            } else if selectedMode == .browser, !model.siteData.isEnabled, model.windowRegistry.hasWindows {
                Text(L("Open preview windows will close when website data saving is enabled."))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let message = model.statusMessage {
                Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    private func modeCard(_ mode: WelcomeMode) -> some View {
        let isBrowser = mode == .browser
        let isSelected = selectedMode == mode
        return Button {
            selectedMode = mode
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 11) {
                    Image(systemName: isBrowser ? "macwindow.on.rectangle" : "macwindow")
                        .font(.system(size: 24, weight: .medium))
                        .frame(width: 32, height: 32)
                        .overlay(alignment: .bottom) {
                            if !isBrowser {
                                Image(systemName: "bolt.fill").font(.system(size: 9)).offset(y: -5)
                            }
                        }
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(mode.title)
                            .font(.system(size: 17, weight: .semibold))
                        Text(L(isBrowser ? "For everyday browsing" : "For one-off links"))
                            .font(.callout)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                        .font(.system(size: 16))
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 56, alignment: .topLeading)
                Divider()
                modeDetail("Website Data", isBrowser
                    ? "Sign-ins and preferences are saved on this Mac." : "Sign-ins and preferences are temporary.")
                Divider()
                modeDetail("History", isBrowser ? "Visited pages are saved." : "No browsing history.")
                Divider()
                modeDetail("Windows", isBrowser
                    ? "A separate window for each link. Windows stay open."
                    : "One window. Closes when you switch to another app.")
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .welcomeCard(isSelected: isSelected)
            .overlay {
                if focusedMode == mode {
                    RoundedRectangle(cornerRadius: 15)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 15))
        }
        .buttonStyle(.plain)
        .focused($focusedMode, equals: mode)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(isBrowser ? "mode-browser" : "mode-quick-preview")
    }

    private func modeDetail(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L(title)).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            Text(L(detail)).font(.body).fixedSize(horizontal: false, vertical: true)
        }
        .frame(minHeight: 52, alignment: .topLeading)
    }

    private func advance() {
        guard step == .setup else {
            step = WelcomeStep(rawValue: step.rawValue + 1) ?? .ready
            return
        }
        guard let selectedMode, !isApplyingMode else { return }
        if selectedMode == .quickPreview, model.siteData.isEnabled || !model.linkLibrary.recentLinks.isEmpty {
            confirmsQuickPreview = true
        } else {
            applySelectedMode()
        }
    }

    private func applySelectedMode() {
        guard let selectedMode, !isApplyingMode else { return }
        isApplyingMode = true
        Task {
            await model.applyWelcomeMode(selectedMode)
            isApplyingMode = false
            if let closeModePicker { closeModePicker() }
            else { step = .ready }
        }
    }

    private var quickPreviewWarning: String {
        if model.siteData.isEnabled {
            return L(model.linkLibrary.recentLinks.isEmpty
                ? "Saved website data will be deleted and preview windows will close."
                : "Saved website data and browsing history will be deleted. Preview windows will close.")
        }
        return L("Your browsing history will be cleared. This cannot be undone.")
    }

    private var ready: some View {
        VStack(alignment: .leading, spacing: 18) {
            heading("You're ready", "Open an example page or find a website with Quick Search.")
            WelcomeArtwork(.search, height: 212) {
                WelcomeSymbolIllustration(primary: "checkmark", leading: "macwindow", trailing: "magnifyingglass")
            }
            if model.linkLibrary.isEnabled {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.blue)
                        .frame(width: 32, height: 32)
                        .background(Color.blue.opacity(0.13), in: RoundedRectangle(cornerRadius: 9))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L("Sidebar")).font(.callout.weight(.semibold))
                        Text(L("Move the pointer to the left edge of the screen for open windows, bookmarks, history, and downloads."))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(16).welcomeCard()
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func heading(_ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L(title)).font(.system(size: 31, weight: .bold)).tracking(-0.8)
                .accessibilityAddTraits(.isHeader)
            Text(L(subtitle)).font(.system(size: 14)).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func feature(_ symbol: String, _ tone: WelcomeTone, _ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: symbol).font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tone.iconColor)
                .frame(width: 32, height: 32)
                .background(tone.accent.opacity(0.16), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            Text(L(title)).font(.system(size: 13, weight: .semibold))
            Text(L(detail)).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, minHeight: 110, alignment: .topLeading)
        .padding(12).welcomeCard()
    }
}

/// Uses the real native address control without a WKWebView. The sample never
/// visits the network, records history, changes bookmarks, or launches a browser.
struct WelcomeTutorialView: View {
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var model: AppModel
    let close: () -> Void
    @StateObject private var session: PreviewSession
    @State private var feedback = "Click the address control or press ⌘L."

    init(model: AppModel, close: @escaping () -> Void) {
        self.model = model
        self.close = close
        _session = StateObject(wrappedValue: PreviewSession(
            adBlockService: model.adBlockService,
            siteData: SiteDataService(defaults: UserDefaults(suiteName: "Linklet.Onboarding.Sample")!,
                                      persistentStore: .nonPersistent())))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 0) {
                HStack(spacing: PreviewLayout.toolbarItemSpacing) {
                    WindowControlButton(imageName: "PreviewClose", help: L("Close preview"), action: { _ in close() })
                    PreviewLocationView(session: session, title: L("Sample page"), isToolbarHovered: true, highlightsAddress: true) { _ in
                        feedback = "Enter a website address or a search query."
                        return true
                    }
                    Button {
                        feedback = "The other browser opens the original link. Sign-ins and page state are not transferred."
                    } label: {
                        HStack(spacing: 7) {
                            if model.showsOpenInButton, let target = model.preferredTarget {
                                Image(nsImage: TargetIconCache.shared.icon(for: target.applicationURL))
                                    .resizable().scaledToFit().frame(width: 14, height: 14)
                                Text(L("Open in %@", target.displayName)).lineLimit(1)
                            } else if model.showsOpenInButton {
                                Label(L("Choose browser"), systemImage: "safari")
                            }
                            Image(systemName: "chevron.down").font(.caption2)
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, model.showsOpenInButton ? 10 : 0)
                        .frame(width: model.showsOpenInButton ? nil : 27, height: PreviewLayout.controlHeight)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("Open browser menu"))
                    .overlay(RoundedRectangle(cornerRadius: PreviewLayout.toolbarCornerRadius).strokeBorder(Color.accentColor, lineWidth: 1.5))
                }
                .padding(.horizontal, 10).frame(height: PreviewLayout.topBarHeight)
                .background { PreviewWindowMaterial() }

                HStack(spacing: 24) {
                    VStack(alignment: .leading, spacing: 9) {
                        Image(systemName: "globe").font(.system(size: 19, weight: .medium)).foregroundStyle(Color.accentColor)
                        Text(L("Your first page")).font(.system(size: 24, weight: .semibold))
                        Text(L("Read, search, and save links. Keep browsing here or in another browser."))
                            .font(.callout).foregroundStyle(.secondary)
                        Text("example.com").font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    WelcomeMiniCover()
                        .frame(width: 235, height: 126)
                }
                .padding(20)
                .frame(maxWidth: .infinity)
                .background(Color(nsColor: .textBackgroundColor))
            }
            .clipShape(RoundedRectangle(cornerRadius: 15))
            .overlay { RoundedRectangle(cornerRadius: 15).strokeBorder(Color.primary.opacity(0.12)).allowsHitTesting(false) }

            HStack(alignment: .top, spacing: 12) {
                coach("magnifyingglass", "Address and search", "Click the address control to enter a link or search query.")
                coach("arrow.up.forward.app", "Another browser", "Choose a browser from the arrow menu to open the original link.")
            }

            Label(L(feedback), systemImage: "lightbulb")
                .font(.callout).foregroundStyle(.secondary)
                .accessibilityAddTraits(.updatesFrequently)
        }
        .onAppear { session.load(URL(string: "https://example.com")!) }
        .onDisappear { session.endSession() }
    }

    private func coach(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.callout.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(L(title)).font(.callout.weight(.semibold))
                Text(L(detail)).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 62, alignment: .topLeading)
        .padding(12).welcomeCard()
    }
}
