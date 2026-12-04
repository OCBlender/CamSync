import Cocoa
import SwiftUI
import Sparkle
import CamSyncCore

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var appState: AppState!
    private var menuBarController: MenuBarController!
    private var updaterController: SPUStandardUpdaterController?

    private var mainWindow: NSWindow?
    private let mainModel = MainWindowModel()
    private var terminationInProgress = false
    private var onboardingWindow: NSWindow?
    private var aboutWindow: NSWindow?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        appState = AppState()

        // Initialize Sparkle 2 only when running inside a real .app bundle with SUFeedURL
        let isBundled = Bundle.main.bundleURL.pathExtension == "app"
        let hasFeedURL = (Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String)?.isEmpty == false
        updaterController = SPUStandardUpdaterController(
            startingUpdater: isBundled && hasFeedURL,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )

        menuBarController = MenuBarController(
            appState: appState,
            onOpenMain: { [weak self] in self?.showMainWindow(page: .record) },
            onOpenSettings: { [weak self] in self?.showMainWindow(page: .recordingSettings) },
            onCheckUpdates: { [weak self] in self?.checkForUpdates() },
            onOpenAbout: { [weak self] in self?.showAboutWindow() },
            onQuit: { [weak self] in self?.quitCleanly() }
        )

        if !appState.settings.onboardingCompleted {
            showOnboardingWindow()
        } else {
            showMainWindow(page: .record)
            appState.startAlwaysOnIfEnabled()
        }
    }

    /// Defers termination until the last segment is uploaded and unused segments are cleaned up.
    /// A 90 s cap keeps a hung NAS mount from blocking quit / logout forever.
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let appState else { return .terminateNow }
        if terminationInProgress { return .terminateLater }

        // A modal alert (e.g. Sparkle) started from a main-queue block starves every other main-queue
        // job, so async finishing work could never run. Save the recording synchronously and quit;
        // the next launch uploads leftovers and runs the cleanup.
        if NSApp.modalWindow != nil {
            if appState.isRecording { _ = appState.stopRecording(runPostWorkflow: false) }
            return .terminateNow
        }

        terminationInProgress = true
        var replied = false
        let finish = {
            guard !replied else { return }
            replied = true
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        Task { @MainActor in
            await appState.prepareForQuit()
            finish()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) {
            if appState.isRecording { _ = appState.stopRecording(runPostWorkflow: false) }
            finish()
        }
        return .terminateLater
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let win = mainWindow ?? onboardingWindow ?? aboutWindow {
            win.makeKeyAndOrderFront(nil)
        } else {
            showMainWindow(page: .record)
        }
        return true
    }

    // MARK: - Dock Icon Visibility (show in Dock while any window is open, hide when closed)

    private func showInDockAndActivate(_ window: NSWindow) {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func updateDockPolicyAfterClose(closing: NSWindow) {
        let others: [NSWindow?] = [mainWindow, onboardingWindow, aboutWindow]
        let anyOtherVisible = others.contains { win in
            guard let win, win !== closing else { return false }
            return win.isVisible
        }
        if !anyOtherVisible && NSApp.activationPolicy() != .accessory {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    public func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        if closing === mainWindow {
            mainWindow = nil
        } else if closing === onboardingWindow {
            onboardingWindow = nil
            // Onboarding just finished: start always-on recording and show the main window.
            if appState.settings.onboardingCompleted {
                DispatchQueue.main.async { [weak self] in
                    self?.showMainWindow(page: .record)
                    self?.appState.startAlwaysOnIfEnabled()
                }
            }
        } else if closing === aboutWindow {
            aboutWindow = nil
        }
        updateDockPolicyAfterClose(closing: closing)
    }

    // MARK: - Actions

    private func quitCleanly() {
        // applicationShouldTerminate stops recording, uploads and cleans up before exiting.
        NSApp.terminate(nil)
    }

    private func checkForUpdates() {
        if let updaterController {
            NSApp.activate(ignoringOtherApps: true)
            updaterController.checkForUpdates(nil)
        }
    }

    func showMainWindow(page: MainPage) {
        mainModel.page = page
        if let win = mainWindow {
            showInDockAndActivate(win)
            return
        }

        let rootView = MainWindowView(
            appState: appState,
            model: mainModel,
            updater: updaterController?.updater,
            onRestartOnboarding: { [weak self] in
                self?.mainWindow?.close()
                self?.showOnboardingWindow()
            }
        )
        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = [.minSize]
        let window = NSWindow(contentViewController: hosting)
        window.title = "CamSync"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.setContentSize(NSSize(width: 820, height: 600))
        window.contentMinSize = NSSize(width: 640, height: 460)
        window.isReleasedWhenClosed = false
        window.delegate = self
        if !window.setFrameUsingName("CamSyncMainWindow") {
            window.center()
        }
        window.setFrameAutosaveName("CamSyncMainWindow")
        self.mainWindow = window

        showInDockAndActivate(window)
    }

    public func showOnboardingWindow() {
        if let win = onboardingWindow {
            showInDockAndActivate(win)
            return
        }

        let rootView = OnboardingView(appState: appState) { [weak self] in
            self?.onboardingWindow?.close()
        }
        let hosting = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hosting)
        window.title = L10n.tr("onboarding.title")
        window.styleMask = [.titled, .closable]
        window.setContentSize(NSSize(width: 580, height: 480))
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self
        self.onboardingWindow = window

        showInDockAndActivate(window)
    }

    public func showAboutWindow() {
        if let win = aboutWindow {
            showInDockAndActivate(win)
            return
        }

        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0.0"
        let rootView = AboutView(version: version)
        let hosting = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hosting)
        window.title = L10n.tr("menu.about")
        window.styleMask = [.titled, .closable]
        window.setContentSize(NSSize(width: 340, height: 240))
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self
        self.aboutWindow = window

        showInDockAndActivate(window)
    }
}
