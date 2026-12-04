import Cocoa
import Combine
import CamSyncCore

@MainActor
public final class MenuBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let appState: AppState
    private let onOpenMain: () -> Void
    private let onOpenSettings: () -> Void
    private let onCheckUpdates: () -> Void
    private let onOpenAbout: () -> Void
    private let onQuit: () -> Void

    private let menu = NSMenu()
    private var cancellables = Set<AnyCancellable>()
    private var clipFlashPhase = false
    private var flashTimer: Timer?

    public init(
        appState: AppState,
        onOpenMain: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onCheckUpdates: @escaping () -> Void,
        onOpenAbout: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.appState = appState
        self.onOpenMain = onOpenMain
        self.onOpenSettings = onOpenSettings
        self.onCheckUpdates = onCheckUpdates
        self.onOpenAbout = onOpenAbout
        self.onQuit = onQuit
        super.init()

        menu.delegate = self
        statusItem.menu = menu

        bindState()
        updateStatusButton()
        rebuildMenu()
    }

    private func bindState() {
        Publishers.CombineLatest4(
            appState.$isRecording,
            appState.$recordingElapsed,
            appState.$isClipping,
            appState.$isAligning
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _, _, clipping, _ in
            self?.updateFlashTimer(clipping: clipping)
            self?.updateStatusButton()
        }
        .store(in: &cancellables)

        Publishers.CombineLatest3(
            appState.$alignProgress,
            appState.$isUploading,
            appState.$languageRevision
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _, _, _ in
            self?.updateStatusButton()
            self?.rebuildMenu()
        }
        .store(in: &cancellables)

        appState.$availableUpdateVersion
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.rebuildMenu()
                self?.updateStatusButton()
            }
            .store(in: &cancellables)

        appState.$settings
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.rebuildMenu()
            }
            .store(in: &cancellables)
    }

    private func updateFlashTimer(clipping: Bool) {
        if clipping && appState.isRecording {
            if flashTimer == nil {
                flashTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        self?.clipFlashPhase.toggle()
                        self?.updateStatusButton()
                    }
                }
            }
        } else {
            flashTimer?.invalidate()
            flashTimer = nil
            clipFlashPhase = false
        }
    }

    private func updateStatusButton() {
        guard let button = statusItem.button else { return }

        if appState.isRecording {
            let dotColor: NSColor = (appState.isClipping && clipFlashPhase) ? .systemOrange : .systemRed
            let symbolConfig = NSImage.SymbolConfiguration(pointSize: 11, weight: .bold)
                .applying(.init(paletteColors: [dotColor]))
            if let img = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "Recording")?.withSymbolConfiguration(symbolConfig) {
                img.isTemplate = false
                button.image = img
            }
            let elapsed = AppState.formatDuration(appState.recordingElapsed)
            let titleText = appState.isClipping ? " \(elapsed) \(L10n.tr("status.clip_warning"))" : " \(elapsed)"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                .foregroundColor: (appState.isClipping && clipFlashPhase) ? NSColor.systemOrange : NSColor.labelColor
            ]
            button.attributedTitle = NSAttributedString(string: titleText, attributes: attrs)
        } else if appState.isAligning {
            if let img = NSImage(systemSymbolName: "waveform.badge.magnifyingglass", accessibilityDescription: "Aligning") {
                img.isTemplate = true
                button.image = img
            }
            let label = appState.alignProgress.isEmpty
                ? " " + L10n.tr("status.aligning", "…")
                : " " + L10n.tr("status.aligning_bar", appState.alignProgress)
            button.title = label
        } else {
            if let img = NSImage(systemSymbolName: "mic", accessibilityDescription: "CamSync") {
                img.isTemplate = true
                button.image = img
            }
            button.title = ""
        }
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu()
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        // 1. Start / Stop Recording (with hotkey hint)
        let hotkeyHint = GlobalHotkeyManager.displayString(for: appState.settings.hotkey)
        let toggleTitle = appState.isRecording ? L10n.tr("menu.stop_recording") : L10n.tr("menu.start_recording")
        let fullToggleTitle = hotkeyHint.isEmpty ? toggleTitle : "\(toggleTitle)   \(hotkeyHint)"
        let toggleItem = NSMenuItem(title: fullToggleTitle, action: #selector(handleToggleRecording), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        let openMain = NSMenuItem(title: L10n.tr("menu.open_main"), action: #selector(handleOpenMain), keyEquivalent: "")
        openMain.target = self
        menu.addItem(openMain)

        // 2. Live status line
        let statusText: String
        if appState.isShuttingDown {
            statusText = L10n.tr("main.status.shutting_down")
        } else if appState.isRecording {
            statusText = L10n.tr("status.recording", AppState.formatDuration(appState.recordingElapsed), appState.deviceStatusSummary)
        } else if appState.isAligning {
            statusText = L10n.tr("status.aligning", appState.alignProgress.isEmpty ? "…" : appState.alignProgress)
        } else if appState.isUploading {
            statusText = L10n.tr("status.uploading")
        } else if let msg = appState.lastStatusMessage, !msg.isEmpty {
            statusText = msg
        } else {
            statusText = L10n.tr("status.idle", appState.deviceStatusSummary)
        }
        let statusMenuItem = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)

        menu.addItem(.separator())

        // 3. Align Now
        let alignItem = NSMenuItem(title: L10n.tr("menu.align_now"), action: #selector(handleAlignNow), keyEquivalent: "")
        alignItem.target = self
        alignItem.isEnabled = !appState.isAligning && !appState.settings.cameraDir.isEmpty && !appState.settings.outputDir.isEmpty
        menu.addItem(alignItem)

        // 4. Upload Pending (only if uploadDir is set)
        if let uploadDir = appState.settings.uploadDir, !uploadDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let uploadItem = NSMenuItem(title: L10n.tr("main.sync_now"), action: #selector(handleUploadPending), keyEquivalent: "")
            uploadItem.target = self
            uploadItem.isEnabled = !appState.isUploading
            menu.addItem(uploadItem)
        }

        menu.addItem(.separator())

        // 5. Open Folders
        let openOutput = NSMenuItem(title: L10n.tr("menu.open_output"), action: #selector(handleOpenOutput), keyEquivalent: "")
        openOutput.target = self
        openOutput.isEnabled = !appState.settings.outputDir.isEmpty
        menu.addItem(openOutput)

        let openRec = NSMenuItem(title: L10n.tr("menu.open_recordings"), action: #selector(handleOpenRecordings), keyEquivalent: "")
        openRec.target = self
        openRec.isEnabled = !appState.settings.localRecordingDir.isEmpty
        menu.addItem(openRec)

        let openCam = NSMenuItem(title: L10n.tr("menu.open_camera"), action: #selector(handleOpenCamera), keyEquivalent: "")
        openCam.target = self
        openCam.isEnabled = !appState.settings.cameraDir.isEmpty
        menu.addItem(openCam)

        menu.addItem(.separator())

        // 6. Settings, Updates, About
        let settingsItem = NSMenuItem(title: L10n.tr("menu.settings"), action: #selector(handleSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let updateTitle = appState.availableUpdateVersion.map { L10n.tr("menu.install_update", $0) } ?? L10n.tr("menu.check_updates")
        let updatesItem = NSMenuItem(title: updateTitle, action: #selector(handleCheckUpdates), keyEquivalent: "")
        updatesItem.target = self
        menu.addItem(updatesItem)

        let aboutItem = NSMenuItem(title: L10n.tr("menu.about"), action: #selector(handleAbout), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)

        menu.addItem(.separator())

        // 7. Quit
        let quitItem = NSMenuItem(title: L10n.tr("menu.quit"), action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func handleToggleRecording() { appState.toggleRecording() }
    @objc private func handleAlignNow() { Task { await appState.runAlignmentNow() } }
    @objc private func handleUploadPending() { appState.syncNow() }
    @objc private func handleOpenMain() { onOpenMain() }
    @objc private func handleOpenOutput() { appState.openFolder(appState.settings.outputDir) }
    @objc private func handleOpenRecordings() { appState.openFolder(appState.settings.localRecordingDir) }
    @objc private func handleOpenCamera() { appState.openFolder(appState.settings.cameraDir) }
    @objc private func handleSettings() { onOpenSettings() }
    @objc private func handleCheckUpdates() { onCheckUpdates() }
    @objc private func handleAbout() { onOpenAbout() }
    @objc private func handleQuit() { onQuit() }
}
