import Cocoa
import Combine
import ServiceManagement
import UserNotifications
import AVFoundation
import CamSyncCore

/// Dedicated observable model for high-frequency (~30 Hz) level meter updates so
/// only `LevelMeterView` re-renders instead of the entire Settings/Onboarding hierarchy.
@MainActor
public final class LevelMeterModel: ObservableObject {
    @Published public private(set) var displayPeakDB: [Float] = [-96, -96]
    @Published public private(set) var peakHoldDB: [Float] = [-96, -96]
    @Published public private(set) var isClipping: Bool = false

    private var peakHoldUntil: [CFAbsoluteTime] = [0, 0]

    public func reset() {
        displayPeakDB = [-96, -96]
        peakHoldDB = [-96, -96]
        peakHoldUntil = [0, 0]
        isClipping = false
    }

    public func update(from snap: MeterSnapshot, clipping: Bool, now: CFAbsoluteTime) {
        let count = max(1, snap.peakDB.count)
        var nextDisplay = displayPeakDB
        var nextHold = peakHoldDB
        var nextUntil = peakHoldUntil
        while nextDisplay.count < count { nextDisplay.append(-96) }
        while nextHold.count < count { nextHold.append(-96) }
        while nextUntil.count < count { nextUntil.append(0) }

        for i in 0..<count {
            let p = snap.peakDB[i]
            // Fast attack, smooth decay (~2.2 dB per 33 ms tick ≈ 66 dB/s)
            if p >= nextDisplay[i] {
                nextDisplay[i] = p
            } else {
                nextDisplay[i] = max(p, nextDisplay[i] - 2.2)
            }

            // Peak-hold tick stays for 0.9 s then falls smoothly
            if p >= nextHold[i] {
                nextHold[i] = p
                nextUntil[i] = now + 0.9
            } else if now >= nextUntil[i] {
                nextHold[i] = max(nextDisplay[i], nextHold[i] - 1.5)
            }
        }

        if nextDisplay.count > count { nextDisplay.removeLast(nextDisplay.count - count) }
        if nextHold.count > count { nextHold.removeLast(nextHold.count - count) }
        if nextUntil.count > count { nextUntil.removeLast(nextUntil.count - count) }

        displayPeakDB = nextDisplay
        peakHoldDB = nextHold
        peakHoldUntil = nextUntil
        if isClipping != clipping {
            isClipping = clipping
        }
    }
}

@MainActor
public final class AppState: ObservableObject {
    @Published public var settings: CamSyncSettings {
        didSet {
            guard oldValue != settings else { return }
            persistSettings()
            if oldValue.language != settings.language {
                L10n.configure(language: settings.language)
                languageRevision &+= 1
            }
            if oldValue.hotkey != settings.hotkey {
                registerHotkey()
            }
            if oldValue.inputDeviceUID != settings.inputDeviceUID
                || oldValue.channelLeft != settings.channelLeft
                || oldValue.channelRight != settings.channelRight
                || oldValue.sampleRate != settings.sampleRate {
                restartMonitorIfActive()
            }
            if oldValue.inputDeviceUID != settings.inputDeviceUID
                || oldValue.inputDeviceName != settings.inputDeviceName
                || oldValue.channelLeft != settings.channelLeft
                || oldValue.channelRight != settings.channelRight {
                updateVolumeGuard()
            }
        }
    }

    @Published public private(set) var inputDevices: [AudioDeviceInfo] = []
    @Published public private(set) var isRecording: Bool = false
    @Published public private(set) var recordingElapsed: TimeInterval = 0
    @Published public private(set) var isClipping: Bool = false
    @Published public private(set) var isUploading: Bool = false
    @Published public private(set) var isAligning: Bool = false
    @Published public private(set) var alignProgress: String = ""
    @Published public private(set) var lastStatusMessage: String?
    @Published public private(set) var languageRevision: Int = 0
    @Published public private(set) var isShuttingDown: Bool = false
    @Published public private(set) var lastCleanupMessage: String?
    /// Version string of an update Sparkle found in a background check that the user hasn't looked at yet.
    @Published public var availableUpdateVersion: String?

    public let meterModel = LevelMeterModel()

    public let deviceManager = AudioDeviceManager(startListening: true)
    private let hotkeyManager = GlobalHotkeyManager()
    private let alignmentBridge = AlignmentBridge()

    private var activeRecorder: AudioRecorder?
    private var monitorRecorder: AudioRecorder?
    private let monitorQueue = DispatchQueue(label: "io.github.camsync.monitor", qos: .userInitiated)
    private var monitorGeneration: Int = 0
    private var monitorRefCount: Int = 0
    private var recordingStartDate: Date?
    private var elapsedTimer: Timer?
    private var clipHoldUntil: CFAbsoluteTime = 0
    private var uploadRequestedWhileBusy = false
    /// Set when the user stops recording by hand; always-on won't auto-restart until they start again.
    private var userStoppedManually = false
    private var activeDeviceUID: String?
    private var alignRequestedWhileBusy = false
    private let volumeGuard = InputVolumeGuard()
    private var lastVolumeRestoreNotice: Date?
    /// Last time the recording had any signal above digital silence.
    private var lastSignalTime: CFAbsoluteTime = 0
    private var silenceWarned = false
    private var cancellables = Set<AnyCancellable>()

    public var isBundledApp: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    public init() {
        let loaded = CamSyncSettings.load()
        L10n.configure(language: loaded.language)
        self.settings = loaded
        self.inputDevices = deviceManager.inputDevices
        lockDeviceIfNeeded()
        volumeGuard.onRestored = { [weak self] detail in
            Task { @MainActor in self?.handleInputVolumeRestored(detail) }
        }
        updateVolumeGuard()

        deviceManager.$inputDevices
            .receive(on: DispatchQueue.main)
            .sink { [weak self] devices in
                self?.inputDevices = devices
                self?.handleDeviceListChanged()
            }
            .store(in: &cancellables)

        registerHotkey()
        requestNotificationPermissionIfBundled()
    }

    // MARK: - Device Helpers

    /// Highest input channel the settings record from.
    private var requiredChannels: Int { max(settings.channelLeft, settings.channelRight ?? 0) }

    /// The device recording uses. Once an input device is chosen it is *locked*: only that device
    /// (by UID, or by name if it was re-plugged into another port) is ever used. The system default
    /// input is never followed — streaming apps such as PICO switch it to their virtual microphone,
    /// which silently replaced the audio interface before.
    public var resolvedDevice: AudioDeviceInfo? {
        if let uid = settings.inputDeviceUID, !uid.isEmpty {
            if let match = inputDevices.first(where: { $0.uid == uid }) { return match }
            if let name = settings.inputDeviceName, !name.isEmpty {
                return inputDevices.first(where: { $0.name == name && !$0.isVirtual })
            }
            return nil
        }
        return autoPickDevice()
    }

    /// No device chosen yet: the system default input if it's real hardware with enough channels,
    /// else the first such device. Virtual devices are never picked.
    private func autoPickDevice() -> AudioDeviceInfo? {
        let candidates = inputDevices.filter { !$0.isVirtual && $0.inputChannels >= requiredChannels }
        if let defaultID = AudioDeviceManager.defaultInputDeviceID(),
           let def = candidates.first(where: { $0.id == defaultID }) {
            return def
        }
        return candidates.first
    }

    /// Persists the auto-picked device so later default-input changes can't redirect recording.
    private func lockDeviceIfNeeded() {
        guard settings.onboardingCompleted, settings.inputDeviceUID?.isEmpty ?? true,
              let dev = autoPickDevice() else { return }
        settings.inputDeviceUID = dev.uid
        settings.inputDeviceName = dev.name
        persistSettings() // didSet doesn't fire when this runs from init
    }

    /// Guards the locked device's input volume / mute against other apps (PICO streaming sets it to 0).
    private func updateVolumeGuard() {
        guard let uid = settings.inputDeviceUID, !uid.isEmpty, let dev = resolvedDevice else {
            volumeGuard.stop()
            return
        }
        volumeGuard.watch(deviceID: dev.id, channels: [settings.channelLeft, settings.channelRight].compactMap { $0 })
    }

    private func handleInputVolumeRestored(_ detail: String) {
        let name = resolvedDevice?.name ?? settings.inputDeviceName ?? ""
        let msg = L10n.tr("status.input_volume_restored", name)
        lastStatusMessage = msg
        // Notify at most every 10 minutes in case another app keeps fighting over the volume.
        if lastVolumeRestoreNotice.map({ Date().timeIntervalSince($0) > 600 }) ?? true {
            lastVolumeRestoreNotice = Date()
            postNotification(title: L10n.tr("notif.input_volume.title"), body: msg)
        }
    }

    public var deviceStatusSummary: String {
        guard let dev = resolvedDevice else {
            if let name = settings.inputDeviceName ?? settings.inputDeviceUID, !name.isEmpty {
                return L10n.tr("status.device_disconnected", name)
            }
            return L10n.tr("status.no_device")
        }
        if let r = settings.channelRight {
            return "\(dev.name) (Ch \(settings.channelLeft)/\(r))"
        } else {
            return "\(dev.name) (Ch \(settings.channelLeft))"
        }
    }

    // MARK: - Recording Control

    /// User-initiated start/stop (window button, menu, hotkey).
    public func toggleRecording() {
        if isRecording {
            userStoppedManually = true
            stopRecording()
        } else {
            userStoppedManually = false
            startRecording()
        }
    }

    /// The input device chosen in settings is connected (or "system default" is used and any input exists).
    private var configuredDevicePresent: Bool {
        resolvedDevice != nil
    }

    /// Audio interface plugged / unplugged.
    private func handleDeviceListChanged() {
        lockDeviceIfNeeded()
        updateVolumeGuard()
        if isRecording, let uid = activeDeviceUID, !inputDevices.contains(where: { $0.uid == uid }) {
            // Interface unplugged: finalize and upload what was recorded, resume when it's back.
            stopRecording()
            lastStatusMessage = L10n.tr("status.device_lost")
            return
        }
        autoStartIfNeeded()
    }

    /// Always-on: start recording whenever the configured interface is available, unless the user stopped it.
    private func autoStartIfNeeded() {
        guard settings.alwaysRecord, settings.onboardingCompleted, !isRecording, !userStoppedManually, !isShuttingDown else { return }
        guard configuredDevicePresent else {
            // Never fall back to another input (wrong mic, invalid channels) when always-on starts by itself.
            lastStatusMessage = L10n.tr("status.waiting_device", settings.inputDeviceName ?? settings.inputDeviceUID ?? "")
            return
        }
        startRecording()
    }

    public func startRecording() {
        guard !isRecording else { return }

        // Check microphone authorization
        let authStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if authStatus == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor in
                    if granted {
                        self?.startRecordingInternal()
                    } else {
                        self?.postNotification(title: L10n.tr("notif.recording_error.title"), body: L10n.tr("onboarding.perms.denied"))
                    }
                }
            }
            return
        } else if authStatus == .denied || authStatus == .restricted {
            postNotification(title: L10n.tr("notif.recording_error.title"), body: L10n.tr("onboarding.perms.denied"))
            return
        }

        startRecordingInternal()
    }

    private func startRecordingInternal() {
        guard !isRecording else { return }
        lockDeviceIfNeeded()
        guard let dev = resolvedDevice else {
            let msg = settings.inputDeviceName.map { L10n.tr("status.waiting_device", $0) } ?? L10n.tr("status.no_device")
            lastStatusMessage = msg
            postNotification(title: L10n.tr("notif.recording_error.title"), body: msg)
            return
        }
        guard dev.inputChannels >= requiredChannels else {
            // Recording silence from non-existent channels would look fine until the footage is checked.
            let msg = L10n.tr("status.device_channels_missing", dev.name, dev.inputChannels, requiredChannels)
            lastStatusMessage = msg
            postNotification(title: L10n.tr("notif.recording_error.title"), body: msg)
            return
        }

        // Stop standalone level monitor while recording; recording engine drives meters directly.
        stopMonitorEngine()

        let outDir = URL(fileURLWithPath: (settings.localRecordingDir as NSString).expandingTildeInPath, isDirectory: true)
        let config = AudioRecorderConfig(
            deviceID: dev.id,
            channelLeft: settings.channelLeft,
            channelRight: settings.channelRight,
            targetSampleRate: settings.sampleRate,
            segmentSeconds: TimeInterval(max(1, settings.segmentMinutes) * 60),
            outputDirectory: outDir
        )

        let recorder = AudioRecorder()
        recorder.onMeterUpdate = { [weak self] snap in
            Task { @MainActor in
                self?.handleMeterSnapshot(snap)
            }
        }
        recorder.onError = { [weak self] err in
            Task { @MainActor in
                self?.postNotification(title: L10n.tr("notif.recording_error.title"), body: err.localizedDescription)
            }
        }
        recorder.onSegmentRotated = { [weak self] url in
            Task { @MainActor in
                await self?.handleSegmentCompleted(url)
            }
        }

        do {
            try recorder.start(config: config)
            self.activeRecorder = recorder
            self.activeDeviceUID = dev.uid
            self.lastSignalTime = CFAbsoluteTimeGetCurrent()
            self.silenceWarned = false
            volumeGuard.enforce()
            self.isRecording = true
            self.recordingStartDate = Date()
            self.recordingElapsed = 0
            self.lastStatusMessage = nil

            elapsedTimer?.invalidate()
            elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let start = self.recordingStartDate else { return }
                    self.recordingElapsed = Date().timeIntervalSince(start)
                }
            }
        } catch {
            postNotification(title: L10n.tr("notif.recording_error.title"), body: error.localizedDescription)
            if monitorRefCount > 0 { startMonitorEngine() }
        }
    }

    @discardableResult
    public func stopRecording(runPostWorkflow: Bool = true) -> [URL] {
        guard isRecording, let recorder = activeRecorder else { return [] }

        elapsedTimer?.invalidate()
        elapsedTimer = nil
        let segmentURLs = recorder.stop()
        activeRecorder = nil
        activeDeviceUID = nil
        isRecording = false
        recordingStartDate = nil
        recordingElapsed = 0
        if isClipping { isClipping = false }
        meterModel.reset()

        if monitorRefCount > 0 {
            startMonitorEngine()
        }

        if runPostWorkflow && !segmentURLs.isEmpty {
            Task {
                await runPostStopWorkflow(newSegments: segmentURLs)
            }
        }
        return segmentURLs
    }

    // MARK: - Live Level Monitor (for Settings & Onboarding)

    public func beginLevelMonitoring() {
        monitorRefCount += 1
        if !isRecording && monitorRecorder == nil {
            startMonitorEngine()
        }
    }

    public func endLevelMonitoring() {
        monitorRefCount = max(0, monitorRefCount - 1)
        if monitorRefCount == 0 {
            stopMonitorEngine()
            if !isRecording {
                meterModel.reset()
                if isClipping { isClipping = false }
            }
        }
    }

    private func restartMonitorIfActive() {
        guard !isRecording, monitorRefCount > 0 else { return }
        stopMonitorEngine()
        startMonitorEngine()
    }

    private func startMonitorEngine() {
        guard monitorRecorder == nil, let dev = resolvedDevice else { return }
        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
        if auth == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor in
                    guard let self, granted, self.monitorRefCount > 0, !self.isRecording else { return }
                    self.startMonitorEngine()
                }
            }
            return
        }
        guard auth == .authorized else { return }

        let config = AudioRecorderConfig(
            deviceID: dev.id,
            channelLeft: settings.channelLeft,
            channelRight: settings.channelRight,
            targetSampleRate: settings.sampleRate,
            segmentSeconds: 1800,
            outputDirectory: nil
        )
        monitorGeneration &+= 1
        let gen = monitorGeneration
        let mon = AudioRecorder()
        mon.onMeterUpdate = { [weak self] snap in
            Task { @MainActor in
                self?.handleMeterSnapshot(snap)
            }
        }
        self.monitorRecorder = mon
        monitorQueue.async { [weak self] in
            do {
                try mon.start(config: config)
            } catch {
                Task { @MainActor in
                    if self?.monitorGeneration == gen, self?.monitorRecorder === mon {
                        self?.monitorRecorder = nil
                    }
                }
                return
            }
            Task { @MainActor in
                // If monitoring was stopped or restarted while AUHAL was initializing, tear down immediately off main thread.
                guard let self else {
                    mon.stop()
                    return
                }
                if self.monitorGeneration != gen || self.monitorRefCount == 0 || self.isRecording {
                    self.monitorQueue.async { _ = mon.stop() }
                }
            }
        }
    }

    private func stopMonitorEngine() {
        monitorGeneration &+= 1
        if let mon = monitorRecorder {
            monitorRecorder = nil
            monitorQueue.async {
                _ = mon.stop()
            }
        }
    }

    private func handleMeterSnapshot(_ snap: MeterSnapshot) {
        let now = CFAbsoluteTimeGetCurrent()
        let nextClip: Bool
        if snap.clipped {
            clipHoldUntil = now + 1.2
            nextClip = true
        } else if now >= clipHoldUntil {
            nextClip = false
        } else {
            nextClip = isClipping
        }
        if isClipping != nextClip {
            isClipping = nextClip
        }
        meterModel.update(from: snap, clipping: nextClip, now: now)
        checkDigitalSilence(snap, now: now)
    }

    /// Warns when a recording is pure digital silence (all-zero samples) for 20 s. A real input
    /// always has some noise floor, so this means the interface is muted / zeroed somewhere.
    private func checkDigitalSilence(_ snap: MeterSnapshot, now: CFAbsoluteTime) {
        guard isRecording else { return }
        if (snap.peakDB.max() ?? -96) > -95 {
            lastSignalTime = now
            if silenceWarned {
                silenceWarned = false
                if lastStatusMessage == L10n.tr("status.silent_input") { lastStatusMessage = nil }
            }
            return
        }
        guard !silenceWarned, now - lastSignalTime > 20 else { return }
        silenceWarned = true
        volumeGuard.enforce()
        lastStatusMessage = L10n.tr("status.silent_input")
        postNotification(title: L10n.tr("notif.silent_input.title"), body: L10n.tr("status.silent_input"))
    }

    // MARK: - Post-Stop Workflow, Upload & Alignment

    private func runPostStopWorkflow(newSegments: [URL]) async {
        // 1. Copy new WAVs to uploadDir if configured
        if let uploadDir = settings.uploadDir, !uploadDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            await performUpload(specificFiles: newSegments, uploadDir: uploadDir)
        }

        // 2. Per alignMode
        switch settings.alignMode {
        case .local:
            await runAlignmentNow()
        case .nas:
            if settings.uploadDir == nil || settings.uploadDir?.isEmpty == true {
                postNotification(
                    title: L10n.tr("notif.recording_saved.title"),
                    body: L10n.tr("notif.recording_saved.body", newSegments.count)
                )
            }
        case .manual:
            postNotification(
                title: L10n.tr("notif.recording_saved.title"),
                body: L10n.tr("notif.recording_saved.body", newSegments.count)
            )
        }
    }

    public func uploadPending() {
        guard let uploadDir = configuredUploadDir else { return }
        Task {
            await performUpload(specificFiles: nil, uploadDir: uploadDir)
        }
    }

    private var configuredUploadDir: String? {
        guard let up = settings.uploadDir, !up.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return up
    }

    /// "Sync now": closes the segment being recorded so it is uploaded / aligned right away
    /// (recording continues in a new segment). When idle, uploads anything not yet copied.
    public func syncNow() {
        if isRecording, let recorder = activeRecorder {
            // Rotation fires onSegmentRotated → handleSegmentCompleted (upload + local align).
            DispatchQueue.global(qos: .userInitiated).async {
                _ = recorder.rotateSegment()
            }
        } else {
            uploadPending()
            if settings.alignMode == .local {
                Task { await runAlignmentNow() }
            }
        }
    }

    /// A WAV segment was finalized while recording continues (size limit reached or "sync now").
    private func handleSegmentCompleted(_ url: URL) async {
        if let uploadDir = configuredUploadDir {
            await performUpload(specificFiles: nil, uploadDir: uploadDir)
        }
        if settings.alignMode == .local {
            await runAlignmentNow()
        }
    }

    /// Path of the WAV file currently being written (never uploaded or cleaned up while open).
    private var openSegmentPaths: Set<String> {
        guard let url = activeRecorder?.currentSegmentURL else { return [] }
        return [url.standardizedFileURL.path]
    }

    private func performUpload(specificFiles: [URL]?, uploadDir: String, quiet: Bool = false) async {
        guard !isUploading else {
            uploadRequestedWhileBusy = true
            return
        }
        isUploading = true
        defer { isUploading = false }

        var result = await UploadManager.upload(
            specificFiles: specificFiles,
            localDir: settings.localRecordingDir,
            uploadDir: uploadDir,
            excluding: openSegmentPaths
        )
        // Segments finished while we were copying: pick them up now.
        while uploadRequestedWhileBusy && !result.volumeUnmounted && result.errorMessage == nil {
            uploadRequestedWhileBusy = false
            let more = await UploadManager.upload(
                specificFiles: nil,
                localDir: settings.localRecordingDir,
                uploadDir: uploadDir,
                excluding: openSegmentPaths
            )
            result = UploadResult(
                copiedCount: result.copiedCount + more.copiedCount,
                skippedCount: more.skippedCount,
                volumeUnmounted: more.volumeUnmounted,
                errorMessage: more.errorMessage
            )
        }
        uploadRequestedWhileBusy = false
        if quiet && result.errorMessage == nil && !result.volumeUnmounted { return }

        if result.volumeUnmounted {
            postNotification(
                title: L10n.tr("notif.upload_unmounted.title"),
                body: L10n.tr("notif.upload_unmounted.body", uploadDir)
            )
        } else if let err = result.errorMessage {
            postNotification(title: L10n.tr("notif.upload_unmounted.title"), body: err)
        } else if result.copiedCount > 0 && !isRecording {
            postNotification(
                title: L10n.tr("notif.upload_done.title"),
                body: L10n.tr("notif.upload_done.body", result.copiedCount)
            )
        }
    }

    public func runAlignmentNow() async {
        guard !isAligning else {
            alignRequestedWhileBusy = true
            return
        }
        isAligning = true
        alignProgress = ""
        defer {
            isAligning = false
            alignProgress = ""
            if alignRequestedWhileBusy {
                alignRequestedWhileBusy = false
                Task { await self.runAlignmentNow() }
            }
        }

        let currentSettings = self.settings
        var audioDirs: [URL] = [
            URL(fileURLWithPath: (currentSettings.localRecordingDir as NSString).expandingTildeInPath, isDirectory: true)
        ]
        if let up = currentSettings.uploadDir, !up.isEmpty, UploadManager.isDestinationAvailable(up) {
            audioDirs.append(URL(fileURLWithPath: (up as NSString).expandingTildeInPath, isDirectory: true))
        }

        do {
            let summary = try await alignmentBridge.run(settings: currentSettings, audioDirs: audioDirs, liveRecording: isRecording) { [weak self] event in
                Task { @MainActor in
                    guard let self else { return }
                    switch event {
                    case .started(let total):
                        self.alignProgress = total > 0 ? "0/\(total)" : ""
                    case .clipStarted(let idx, let total, _):
                        self.alignProgress = "\(idx)/\(total)"
                    case .clipFinished(let idx, let total, _, _):
                        self.alignProgress = "\(idx)/\(total)"
                    case .finished(let ok, let ng, let failed):
                        self.lastStatusMessage = L10n.tr("status.done_align", ok, ng, failed)
                    case .log:
                        break
                    }
                }
            }
            if summary.ok + summary.ng + summary.failed > 0 {
                self.lastStatusMessage = L10n.tr("status.done_align", summary.ok, summary.ng, summary.failed)
                postNotification(
                    title: L10n.tr("notif.align_done.title"),
                    body: L10n.tr("notif.align_done.body", summary.ok, summary.ng, summary.failed)
                )
            }
        } catch {
            self.lastStatusMessage = error.localizedDescription
            postNotification(
                title: L10n.tr("notif.align_error.title"),
                body: error.localizedDescription
            )
        }
    }

    // MARK: - Always-On Recording: Launch & Quit

    /// Called once after launch: starts always-on recording, then uploads leftovers and cleans up
    /// segments from a previous run that ended without a clean quit (crash, force quit, power loss).
    public func startAlwaysOnIfEnabled() {
        guard settings.alwaysRecord, settings.onboardingCompleted else { return }
        autoStartIfNeeded()
        Task {
            if let uploadDir = configuredUploadDir {
                await performUpload(specificFiles: nil, uploadDir: uploadDir, quiet: true)
            }
            // Clips recorded in the final segment of the previous run (local mode aligns per segment).
            if settings.alignMode == .local {
                await runAlignmentNow()
            }
            await runCleanup()
        }
    }

    /// Runs before the app terminates: finalize the recording, copy every finished segment to the
    /// upload folder, then (always-on mode) delete segments no camera clip can use.
    public func prepareForQuit() async {
        isShuttingDown = true
        defer { isShuttingDown = false }
        let wasRecording = isRecording
        if isRecording {
            _ = stopRecording(runPostWorkflow: false)
        }
        if let uploadDir = configuredUploadDir, wasRecording || settings.alwaysRecord {
            await performUpload(specificFiles: nil, uploadDir: uploadDir, quiet: true)
        }
        if settings.alwaysRecord {
            await runCleanup()
        }
    }

    /// Deletes unused segments according to `RecordingCleanup` rules.
    public func runCleanup() async {
        let s = settings
        let localDir = URL(fileURLWithPath: (s.localRecordingDir as NSString).expandingTildeInPath, isDirectory: true)
        var uploadURL: URL? = nil
        if let up = configuredUploadDir {
            // Unmounted NAS: treat as "no copy yet" by not passing it, but then local files must not be
            // judged by retention days either — so skip cleanup entirely until the NAS is back.
            guard UploadManager.isDestinationAvailable(up) else {
                lastCleanupMessage = L10n.tr("cleanup.skipped_unmounted")
                return
            }
            uploadURL = URL(fileURLWithPath: (up as NSString).expandingTildeInPath, isDirectory: true)
        }
        let camPath = s.cameraDir.trimmingCharacters(in: .whitespacesAndNewlines)
        let cameraURL = camPath.isEmpty ? nil : URL(fileURLWithPath: (camPath as NSString).expandingTildeInPath, isDirectory: true)

        let plan = await RecordingCleanup.plan(
            localDir: localDir,
            uploadDir: uploadURL,
            cameraDir: cameraURL,
            ngFolderName: s.ngFolderName,
            windowSec: s.windowMinutes * 60,
            retentionDays: s.unusedRetentionDays,
            excluding: openSegmentPaths
        )
        if plan.skippedReason != nil {
            lastCleanupMessage = L10n.tr("cleanup.skipped_camera")
            return
        }
        let fm = FileManager.default
        var removed = 0
        for url in plan.deleteLocal + plan.deleteRemote {
            if (try? fm.removeItem(at: url)) != nil { removed += 1 }
        }
        lastCleanupMessage = L10n.tr("cleanup.done", removed, plan.keptUseful, plan.keptPending)
    }

    // MARK: - Launch at Login, Hotkey & Folders

    public func setLaunchAtLogin(_ enabled: Bool) {
        settings.launchAtLogin = enabled
        guard isBundledApp else { return }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // Keep UI state synced with actual status if registration fails
        }
    }

    private func registerHotkey() {
        hotkeyManager.register(hotkey: settings.hotkey) { [weak self] in
            Task { @MainActor in
                self?.toggleRecording()
            }
        }
    }

    public func openFolder(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded, isDirectory: true)
        if !FileManager.default.fileExists(atPath: expanded) && !expanded.hasPrefix("/Volumes/") {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        NSWorkspace.shared.open(url)
    }

    private func persistSettings() {
        try? settings.save()
    }

    // MARK: - Notifications

    private func requestNotificationPermissionIfBundled() {
        guard isBundledApp else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    public func postNotification(title: String, body: String) {
        guard isBundledApp else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    // MARK: - Formatting

    public static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}
