import Cocoa
import SwiftUI
import Sparkle
import CamSyncCore

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var appState: AppState!
    private var menuBarController: MenuBarController!
    private var updaterController: SPUStandardUpdaterController?

    private var settingsWindow: NSWindow?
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
            onOpenSettings: { [weak self] in self?.showSettingsWindow() },
            onCheckUpdates: { [weak self] in self?.checkForUpdates() },
            onOpenAbout: { [weak self] in self?.showAboutWindow() },
            onQuit: { [weak self] in self?.quitCleanly() }
        )

        if !appState.settings.onboardingCompleted {
            showOnboardingWindow()
        }
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if appState?.isRecording == true {
            _ = appState.stopRecording(runPostWorkflow: false)
        }
        return .terminateNow
    }

    private func quitCleanly() {
        if appState.isRecording {
            _ = appState.stopRecording(runPostWorkflow: false)
        }
        NSApp.terminate(nil)
    }

    private func checkForUpdates() {
        if let updaterController {
            NSApp.activate(ignoringOtherApps: true)
            updaterController.checkForUpdates(nil)
        }
    }

    public func showSettingsWindow() {
        if let win = settingsWindow {
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            return
        }

        let rootView = SettingsView(
            appState: appState,
            updater: updaterController?.updater,
            onRestartOnboarding: { [weak self] in
                self?.settingsWindow?.close()
                self?.showOnboardingWindow()
            }
        )
        let hosting = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hosting)
        window.title = L10n.tr("settings.title")
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 600, height: 470))
        window.center()
        window.isReleasedWhenClosed = false
        self.settingsWindow = window

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    public func showOnboardingWindow() {
        if let win = onboardingWindow {
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            return
        }

        let rootView = OnboardingView(appState: appState) { [weak self] in
            self?.onboardingWindow?.close()
            self?.onboardingWindow = nil
        }
        let hosting = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hosting)
        window.title = L10n.tr("onboarding.title")
        window.styleMask = [.titled, .closable]
        window.setContentSize(NSSize(width: 580, height: 480))
        window.center()
        window.isReleasedWhenClosed = false
        self.onboardingWindow = window

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    public func showAboutWindow() {
        if let win = aboutWindow {
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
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
        self.aboutWindow = window

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}
