import SwiftUI
import Sparkle
import CamSyncCore

/// Sidebar pages of the main window.
enum MainPage: String, CaseIterable, Identifiable, Hashable {
    case record, recordingSettings, folders, processing, ng, general
    var id: String { rawValue }

    var title: String {
        switch self {
        case .record: return L10n.tr("main.page.record")
        case .recordingSettings: return L10n.tr("tab.recording")
        case .folders: return L10n.tr("tab.folders")
        case .processing: return L10n.tr("tab.processing")
        case .ng: return L10n.tr("tab.ng")
        case .general: return L10n.tr("tab.general")
        }
    }

    var icon: String {
        switch self {
        case .record: return "record.circle"
        case .recordingSettings: return "mic"
        case .folders: return "folder"
        case .processing: return "waveform.path.ecg"
        case .ng: return "scissors"
        case .general: return "gearshape"
        }
    }
}

@MainActor
final class MainWindowModel: ObservableObject {
    @Published var page: MainPage? = .record
}

/// Resizable main window: big record button + meters, with all settings merged into the sidebar.
struct MainWindowView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var model: MainWindowModel
    let updater: SPUUpdater?
    let onRestartOnboarding: () -> Void

    var body: some View {
        let _ = appState.languageRevision
        NavigationSplitView {
            List(MainPage.allCases, selection: $model.page) { page in
                Label(page.title, systemImage: page.icon)
                    .tag(page)
            }
            .navigationSplitViewColumnWidth(min: 150, ideal: 170, max: 240)
        } detail: {
            detail(for: model.page ?? .record)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: 640, minHeight: 460)
        .onAppear { appState.beginLevelMonitoring() }
        .onDisappear { appState.endLevelMonitoring() }
    }

    @ViewBuilder
    private func detail(for page: MainPage) -> some View {
        switch page {
        case .record:
            RecordPanel(appState: appState, onInstallUpdate: { updater?.checkForUpdates() })
        case .recordingSettings:
            ScrollView { RecordingSettingsTab(appState: appState).padding(20) }
        case .folders:
            ScrollView { FoldersSettingsTab(appState: appState).padding(20) }
        case .processing:
            ProcessingSettingsTab(appState: appState)
        case .ng:
            ScrollView { NGSettingsTab(appState: appState).padding(20) }
        case .general:
            GeneralSettingsTab(appState: appState, updater: updater, onRestartOnboarding: onRestartOnboarding)
        }
    }
}

// MARK: - Record Panel

struct RecordPanel: View {
    @ObservedObject var appState: AppState
    var onInstallUpdate: () -> Void = {}

    private var channelLabels: [String] {
        let dev = appState.resolvedDevice
        let l = dev?.channelDisplayName(for: appState.settings.channelLeft) ?? "Ch \(appState.settings.channelLeft)"
        if let r = appState.settings.channelRight {
            return [l, dev?.channelDisplayName(for: r) ?? "Ch \(r)"]
        }
        return [l]
    }

    private var statusLine: String {
        if appState.isShuttingDown { return L10n.tr("main.status.shutting_down") }
        if appState.isAligning {
            return L10n.tr("status.aligning", appState.alignProgress.isEmpty ? "…" : appState.alignProgress)
        }
        if appState.isUploading { return L10n.tr("status.uploading") }
        if let msg = appState.lastStatusMessage, !msg.isEmpty { return msg }
        return ""
    }

    var body: some View {
        GeometryReader { geo in
            let side = min(max(110, min(geo.size.width, geo.size.height) * 0.32), 220)
            ScrollView {
                VStack(spacing: 18) {
                    Spacer(minLength: 8)

                    if let v = appState.availableUpdateVersion {
                        Button(action: onInstallUpdate) {
                            Label(L10n.tr("main.update_available", v), systemImage: "arrow.down.circle.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }

                    RecordButton(isRecording: appState.isRecording, diameter: side) {
                        appState.toggleRecording()
                    }
                    .disabled(appState.isShuttingDown)

                    VStack(spacing: 4) {
                        Text(appState.isRecording ? AppState.formatDuration(appState.recordingElapsed) : L10n.tr("main.idle"))
                            .font(.system(size: max(22, side * 0.2), weight: .semibold, design: .rounded).monospacedDigit())
                            .foregroundStyle(appState.isRecording ? Color.red : Color.secondary)
                        Text(appState.deviceStatusSummary)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        if appState.settings.alwaysRecord {
                            Label(L10n.tr("main.always_on_badge"), systemImage: "infinity")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if appState.isClipping {
                            Text(L10n.tr("status.clip_warning"))
                                .font(.caption.bold())
                                .foregroundStyle(.orange)
                        }
                    }

                    LevelMeterView(model: appState.meterModel, channelLabels: channelLabels)
                        .frame(maxWidth: 520)
                        .padding(.horizontal, 24)

                    actionGrid
                        .frame(maxWidth: 520)
                        .padding(.horizontal, 24)

                    VStack(spacing: 2) {
                        if !statusLine.isEmpty {
                            Text(statusLine)
                        }
                        if let c = appState.lastCleanupMessage {
                            Text(c)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                    Spacer(minLength: 8)
                }
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
        }
    }

    private var actionGrid: some View {
        let s = appState.settings
        return Grid(horizontalSpacing: 10, verticalSpacing: 10) {
            GridRow {
                actionButton(L10n.tr("main.sync_now"), icon: "arrow.triangle.2.circlepath",
                             enabled: !appState.isUploading && (s.uploadDir?.isEmpty == false || s.alignMode == .local)) {
                    appState.syncNow()
                }
                actionButton(L10n.tr("menu.align_now"), icon: "waveform.badge.magnifyingglass",
                             enabled: !appState.isAligning && !s.cameraDir.isEmpty && !s.outputDir.isEmpty) {
                    Task { await appState.runAlignmentNow() }
                }
            }
            GridRow {
                actionButton(L10n.tr("menu.open_recordings"), icon: "folder", enabled: !s.localRecordingDir.isEmpty) {
                    appState.openFolder(s.localRecordingDir)
                }
                actionButton(L10n.tr("menu.open_output"), icon: "film", enabled: !s.outputDir.isEmpty) {
                    appState.openFolder(s.outputDir)
                }
            }
            GridRow {
                actionButton(L10n.tr("menu.open_camera"), icon: "camera", enabled: !s.cameraDir.isEmpty) {
                    appState.openFolder(s.cameraDir)
                }
                actionButton(L10n.tr("main.open_upload"), icon: "externaldrive.connected.to.line.below",
                             enabled: s.uploadDir?.isEmpty == false) {
                    appState.openFolder(s.uploadDir ?? "")
                }
            }
        }
    }

    private func actionButton(_ title: String, icon: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
        }
        .controlSize(.large)
        .disabled(!enabled)
    }
}

/// Large circular start/stop button.
struct RecordButton: View {
    let isRecording: Bool
    let diameter: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(isRecording ? Color.red.opacity(0.15) : Color.primary.opacity(0.06))
                Circle()
                    .strokeBorder(isRecording ? Color.red : Color.secondary.opacity(0.5), lineWidth: max(3, diameter * 0.035))
                if isRecording {
                    RoundedRectangle(cornerRadius: diameter * 0.06)
                        .fill(Color.red)
                        .frame(width: diameter * 0.32, height: diameter * 0.32)
                } else {
                    Circle()
                        .fill(Color.red)
                        .frame(width: diameter * 0.42, height: diameter * 0.42)
                }
            }
            .frame(width: diameter, height: diameter)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(isRecording ? L10n.tr("menu.stop_recording") : L10n.tr("menu.start_recording"))
        .accessibilityLabel(isRecording ? L10n.tr("menu.stop_recording") : L10n.tr("menu.start_recording"))
        .animation(.easeInOut(duration: 0.15), value: isRecording)
    }
}
