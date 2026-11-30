import Cocoa
import SwiftUI
import Sparkle
import CamSyncCore

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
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

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let win = settingsWindow ?? onboardingWindow ?? aboutWindow {
            win.makeKeyAndOrderFront(nil)
        } else {
            showSettingsWindow()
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
        let others: [NSWindow?] = [settingsWindow, onboardingWindow, aboutWindow]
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
        if closing === settingsWindow {
            settingsWindow = nil
        } else if closing === onboardingWindow {
            onboardingWindow = nil
        } else if closing === aboutWindow {
            aboutWindow = nil
        }
        updateDockPolicyAfterClose(closing: closing)
    }

    // MARK: - Actions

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
            showInDockAndActivate(win)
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
        window.delegate = self
        self.settingsWindow = window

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
