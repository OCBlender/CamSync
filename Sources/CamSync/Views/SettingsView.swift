import SwiftUI
import Cocoa
import Sparkle
import CamSyncCore

/// Helper to present a native macOS folder picker.
func chooseFolder(initialPath: String? = nil) -> String? {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = true
    if let initialPath, !initialPath.isEmpty {
        let expanded = (initialPath as NSString).expandingTildeInPath
        panel.directoryURL = URL(fileURLWithPath: expanded, isDirectory: true)
    }
    return panel.runModal() == .OK ? panel.url?.path : nil
}

struct FolderPickerRow: View {
    let label: String
    @Binding var path: String
    var optionalClear: Bool = false

    var body: some View {
        HStack {
            Text(label)
                .frame(width: 155, alignment: .trailing)
            TextField("", text: $path)
                .textFieldStyle(.roundedBorder)
            Button(L10n.tr("rec.choose")) {
                if let picked = chooseFolder(initialPath: path) {
                    path = picked
                }
            }
            if optionalClear && !path.isEmpty {
                Button(L10n.tr("rec.clear")) {
                    path = ""
                }
            }
        }
    }
}

// MARK: - 1. Recording Tab

struct RecordingSettingsTab: View {
    @ObservedObject var appState: AppState

    private var selectedDevice: AudioDeviceInfo? {
        appState.resolvedDevice
    }

    private var maxChannels: Int {
        max(1, selectedDevice?.inputChannels ?? 2)
    }

    private var isMono: Binding<Bool> {
        Binding(
            get: { appState.settings.channelRight == nil },
            set: { mono in
                if mono {
                    appState.settings.channelRight = nil
                } else {
                    let next = min(maxChannels, appState.settings.channelLeft + 1)
                    appState.settings.channelRight = next
                }
            }
        )
    }

    private var deviceSelection: Binding<String> {
        Binding(
            get: { appState.settings.inputDeviceUID ?? selectedDevice?.uid ?? "" },
            set: { newUID in
                appState.settings.inputDeviceUID = newUID.isEmpty ? nil : newUID
                if let dev = appState.inputDevices.first(where: { $0.uid == newUID }) {
                    appState.settings.inputDeviceName = dev.name
                    if appState.settings.channelLeft > dev.inputChannels {
                        appState.settings.channelLeft = 1
                    }
                    if let r = appState.settings.channelRight, r > dev.inputChannels {
                        appState.settings.channelRight = dev.inputChannels >= 2 ? 2 : nil
                    }
                }
            }
        )
    }

    private var channelLabels: [String] {
        let lName = selectedDevice?.channelDisplayName(for: appState.settings.channelLeft) ?? "Ch \(appState.settings.channelLeft)"
        if let r = appState.settings.channelRight {
            let rName = selectedDevice?.channelDisplayName(for: r) ?? "Ch \(r)"
            return [lName, rName]
        }
        return [lName]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.tr("rec.device"))
                    .frame(width: 140, alignment: .trailing)
                Picker("", selection: deviceSelection) {
                    ForEach(appState.inputDevices) { dev in
                        Text("\(dev.name) (\(dev.inputChannels)ch)").tag(dev.uid)
                    }
                }
                .labelsHidden()
                Button(L10n.tr("rec.refresh")) {
                    appState.deviceManager.refresh()
                }
            }

            HStack(alignment: .top) {
                Text("")
                    .frame(width: 140, alignment: .trailing)
                Text(L10n.tr("rec.device.lock_hint"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Text("")
                    .frame(width: 140, alignment: .trailing)
                Toggle(L10n.tr("rec.mono"), isOn: isMono)
            }

            HStack {
                Text(appState.settings.channelRight == nil ? L10n.tr("rec.channel_mono") : L10n.tr("rec.channel_left"))
                    .frame(width: 140, alignment: .trailing)
                Picker("", selection: $appState.settings.channelLeft) {
                    ForEach(1...maxChannels, id: \.self) { ch in
                        Text(selectedDevice?.channelDisplayName(for: ch) ?? "Ch \(ch)").tag(ch)
                    }
                }
                .labelsHidden()
            }

            if appState.settings.channelRight != nil {
                HStack {
                    Text(L10n.tr("rec.channel_right"))
                        .frame(width: 140, alignment: .trailing)
                    Picker("", selection: Binding(
                        get: { appState.settings.channelRight ?? min(2, maxChannels) },
                        set: { appState.settings.channelRight = $0 }
                    )) {
                        ForEach(1...maxChannels, id: \.self) { ch in
                            Text(selectedDevice?.channelDisplayName(for: ch) ?? "Ch \(ch)").tag(ch)
                        }
                    }
                    .labelsHidden()
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.tr("rec.level_meters"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                LevelMeterView(
                    model: appState.meterModel,
                    channelLabels: channelLabels
                )
            }
            .padding(.horizontal, 12)

            Divider()

            HStack {
                Text(L10n.tr("rec.sample_rate"))
                    .frame(width: 140, alignment: .trailing)
                Picker("", selection: $appState.settings.sampleRate) {
                    Text("44,100 Hz").tag(44100)
                    Text("48,000 Hz").tag(48000)
                    Text("96,000 Hz").tag(96000)
                }
                .labelsHidden()
                .frame(width: 140)

                Spacer()

                Text(L10n.tr("rec.segment_minutes"))
                TextField(
                    "",
                    value: Binding(
                        get: { appState.settings.segmentMinutes },
                        set: { appState.settings.segmentMinutes = min(240, max(1, $0)) }
                    ),
                    format: .number
                )
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .frame(width: 56)
                Stepper("", value: $appState.settings.segmentMinutes, in: 1...240)
                    .labelsHidden()
            }

            FolderPickerRow(label: L10n.tr("rec.local_dir"), path: $appState.settings.localRecordingDir)

            Divider()

            HStack(alignment: .top) {
                Text("")
                    .frame(width: 140, alignment: .trailing)
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(L10n.tr("rec.always_record"), isOn: $appState.settings.alwaysRecord)
                    Text(L10n.tr("rec.always_record.hint"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer()
        }
    }
}

// MARK: - 2. Folders & Sync Tab

struct FoldersSettingsTab: View {
    @ObservedObject var appState: AppState

    private var uploadDirBinding: Binding<String> {
        Binding(
            get: { appState.settings.uploadDir ?? "" },
            set: { appState.settings.uploadDir = $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            FolderPickerRow(label: L10n.tr("folders.camera_dir"), path: $appState.settings.cameraDir)
            FolderPickerRow(label: L10n.tr("folders.output_dir"), path: $appState.settings.outputDir)
            FolderPickerRow(label: L10n.tr("folders.upload_dir"), path: uploadDirBinding, optionalClear: true)
            Text(L10n.tr("folders.upload_dir.hint"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 163)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Text(L10n.tr("folders.retention_days"))
                    .frame(width: 155, alignment: .trailing)
                Stepper(value: $appState.settings.unusedRetentionDays, in: 1...90) {
                    Text(L10n.tr("folders.retention_days.value", appState.settings.unusedRetentionDays))
                        .monospacedDigit()
                }
                Spacer()
            }
            Text(L10n.tr("folders.retention_days.hint"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 163)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.tr("folders.align_mode"))
                    .font(.headline)

                Picker("", selection: $appState.settings.alignMode) {
                    Text(L10n.tr("folders.mode.local")).tag(CamSyncSettings.AlignMode.local)
                    Text(L10n.tr("folders.mode.nas")).tag(CamSyncSettings.AlignMode.nas)
                    Text(L10n.tr("folders.mode.manual")).tag(CamSyncSettings.AlignMode.manual)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()

                Text(modeDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
            }
            .padding(.horizontal, 12)

            Spacer()
        }
    }

    private var modeDescription: String {
        switch appState.settings.alignMode {
        case .local: return L10n.tr("folders.mode.local.desc")
        case .nas: return L10n.tr("folders.mode.nas.desc")
        case .manual: return L10n.tr("folders.mode.manual.desc")
        }
    }
}

// MARK: - 3. Processing Tab

struct ProcessingSettingsTab: View {
    @ObservedObject var appState: AppState

    private var loudnessEnabled: Binding<Bool> {
        Binding(
            get: { appState.settings.targetLUFS != nil },
            set: { enabled in
                appState.settings.targetLUFS = enabled ? -16.0 : nil
            }
        )
    }

    private var lufsValue: Binding<Double> {
        Binding(
            get: { appState.settings.targetLUFS ?? -16.0 },
            set: { appState.settings.targetLUFS = $0 }
        )
    }

    var body: some View {
        Form {
            Toggle(L10n.tr("proc.loudness_enable"), isOn: loudnessEnabled)

            if appState.settings.targetLUFS != nil {
                HStack {
                    Text(L10n.tr("proc.target_lufs"))
                    Slider(value: lufsValue, in: -24.0 ... -8.0, step: 0.5)
                    Text(String(format: "%.1f LUFS", lufsValue.wrappedValue))
                        .monospacedDigit()
                        .frame(width: 78, alignment: .trailing)
                }

                HStack {
                    Text(L10n.tr("proc.max_gain"))
                    Slider(value: $appState.settings.maxGainDB, in: 0.0 ... 36.0, step: 1.0)
                    Text(String(format: "+%.0f dB", appState.settings.maxGainDB))
                        .monospacedDigit()
                        .frame(width: 78, alignment: .trailing)
                }
            }

            Picker(L10n.tr("proc.audio_format"), selection: $appState.settings.audioFormat) {
                Text(L10n.tr("proc.format.float32")).tag(CamSyncSettings.AudioFormat.float32)
                Text(L10n.tr("proc.format.pcm24")).tag(CamSyncSettings.AudioFormat.pcm24)
            }

            Toggle(L10n.tr("proc.keep_cam_audio"), isOn: $appState.settings.keepCameraAudio)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(L10n.tr("proc.window_minutes"))
                    Spacer()
                    TextField(
                        "",
                        value: Binding(
                            get: { Int(appState.settings.windowMinutes) },
                            set: { appState.settings.windowMinutes = Double(min(720, max(1, $0))) }
                        ),
                        format: .number
                    )
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .frame(width: 64)
                    Stepper("", value: $appState.settings.windowMinutes, in: 1...720, step: 1)
                        .labelsHidden()
                }
                Text(L10n.tr("proc.window_minutes.hint"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 4. NG Tab

private final class NGTabModel: ObservableObject {
    @Published var newPhrase: String = ""
}

struct NGSettingsTab: View {
    @ObservedObject var appState: AppState
    @StateObject private var model = NGTabModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(L10n.tr("ng.enabled"), isOn: $appState.settings.ngEnabled)
                .font(.headline)

            Group {
                HStack {
                    Text(L10n.tr("ng.tail_seconds"))
                        .frame(width: 150, alignment: .trailing)
                    Stepper(value: $appState.settings.ngTailSeconds, in: 2...30, step: 1) {
                        Text("\(Int(appState.settings.ngTailSeconds)) s")
                            .monospacedDigit()
                    }
                }

                HStack {
                    Text(L10n.tr("ng.locale"))
                        .frame(width: 150, alignment: .trailing)
                    Picker("", selection: $appState.settings.ngLocale) {
                        Text("中文 (zh-CN)").tag("zh-CN")
                        Text("English (en-US)").tag("en-US")
                        Text("日本語 (ja-JP)").tag("ja-JP")
                        Text("繁體中文 (zh-TW)").tag("zh-TW")
                    }
                    .labelsHidden()
                    .frame(width: 180)
                }

                HStack {
                    Text(L10n.tr("ng.folder_name"))
                        .frame(width: 150, alignment: .trailing)
                    TextField("_ng", text: $appState.settings.ngFolderName)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 180)
                }

                Text(L10n.tr("ng.phrases"))
                    .font(.subheadline.bold())

                List {
                    ForEach(appState.settings.ngPhrases, id: \.self) { phrase in
                        HStack {
                            Text(phrase)
                            Spacer()
                            Button {
                                appState.settings.ngPhrases.removeAll { $0 == phrase }
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(height: 130)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.2)))

                HStack {
                    TextField(L10n.tr("ng.add_phrase"), text: $model.newPhrase)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { addPhrase() }
                    Button(L10n.tr("ng.add")) { addPhrase() }
                        .disabled(model.newPhrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .disabled(!appState.settings.ngEnabled)
            .opacity(appState.settings.ngEnabled ? 1.0 : 0.5)

            Spacer()
        }
    }

    private func addPhrase() {
        let trimmed = model.newPhrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !appState.settings.ngPhrases.contains(trimmed) {
            appState.settings.ngPhrases.append(trimmed)
        }
        model.newPhrase = ""
    }
}

// MARK: - 5. General Tab

private final class GeneralTabModel: ObservableObject {
    @Published var autoCheckUpdates: Bool = true
}

struct GeneralSettingsTab: View {
    @ObservedObject var appState: AppState
    let updater: SPUUpdater?
    let onRestartOnboarding: () -> Void
    @StateObject private var model = GeneralTabModel()

    var body: some View {
        Form {
            HStack {
                Text(L10n.tr("gen.hotkey"))
                Spacer()
                HotkeyRecorderView(hotkey: $appState.settings.hotkey)
            }

            Toggle(L10n.tr("gen.launch_login"), isOn: Binding(
                get: { appState.settings.launchAtLogin },
                set: { appState.setLaunchAtLogin($0) }
            ))

            Picker(L10n.tr("gen.language"), selection: $appState.settings.language) {
                Text(L10n.tr("gen.lang.system")).tag(CamSyncSettings.Language.system)
                Text(L10n.tr("gen.lang.zh")).tag(CamSyncSettings.Language.zhHans)
                Text(L10n.tr("gen.lang.en")).tag(CamSyncSettings.Language.en)
            }

            Toggle(L10n.tr("gen.auto_updates"), isOn: $model.autoCheckUpdates)
                .onChange(of: model.autoCheckUpdates) { _, newValue in
                    updater?.automaticallyChecksForUpdates = newValue
                }

            HStack {
                Spacer()
                Button(L10n.tr("gen.run_onboarding")) {
                    onRestartOnboarding()
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            if let updater {
                model.autoCheckUpdates = updater.automaticallyChecksForUpdates
            }
        }
    }
}

// MARK: - About View

struct AboutView: View {
    let version: String

    var body: some View {
        VStack(spacing: 12) {
            if let icon = NSApp.applicationIconImage {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 64, height: 64)
            } else {
                Image(systemName: "waveform.circle.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(Color.accentColor)
            }
            Text("CamSync")
                .font(.title2.bold())
            Text(L10n.tr("about.subtitle"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text(L10n.tr("about.version", version))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Button(L10n.tr("about.github")) {
                NSWorkspace.shared.open(CamSyncInfo.repoURL)
            }
            .controlSize(.small)
        }
        .padding(24)
        .frame(width: 340, height: 240)
    }
}
