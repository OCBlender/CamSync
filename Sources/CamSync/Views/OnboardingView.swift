import SwiftUI
import AVFoundation
import Speech
import CamSyncCore

/// 7-step first-run onboarding wizard:
/// 0. Welcome
/// 1. Mic & Speech permissions
/// 2. Device & Channels with live meters
/// 3. Folders
/// 4. Align mode
/// 5. Global Hotkey
/// 6. Done
private final class OnboardingModel: ObservableObject {
    @Published var step: Int = 0
    @Published var micStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @Published var speechStatus: SFSpeechRecognizerAuthorizationStatus = SFSpeechRecognizer.authorizationStatus()
}

struct OnboardingView: View {
    @ObservedObject var appState: AppState
    let onFinish: () -> Void

    @StateObject private var model = OnboardingModel()

    private let totalSteps = 7

    var body: some View {
        let _ = appState.languageRevision
        VStack(spacing: 0) {
            // Header progress indicator
            HStack(spacing: 6) {
                ForEach(0..<totalSteps, id: \.self) { idx in
                    Capsule()
                        .fill(idx <= model.step ? Color.accentColor : Color.secondary.opacity(0.25))
                        .frame(height: 4)
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)

            // Step content
            Group {
                switch model.step {
                case 0: welcomeStep
                case 1: permissionsStep
                case 2: deviceStep
                case 3: foldersStep
                case 4: alignModeStep
                case 5: hotkeyStep
                default: doneStep
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)

            Divider()

            // Footer navigation buttons
            HStack {
                if model.step > 0 {
                    Button(L10n.tr("onboarding.back")) {
                        model.step -= 1
                    }
                }
                Spacer()
                if model.step < totalSteps - 1 {
                    Button(L10n.tr("onboarding.next")) {
                        model.step += 1
                    }
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button(L10n.tr("onboarding.finish")) {
                        appState.settings.onboardingCompleted = true
                        onFinish()
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
        }
        .frame(width: 580, height: 480)
        .onChange(of: model.step) { oldStep, newStep in
            if newStep == 2 {
                appState.beginLevelMonitoring()
            } else if oldStep == 2 {
                appState.endLevelMonitoring()
            }
        }
        .onDisappear {
            if model.step == 2 {
                appState.endLevelMonitoring()
            }
        }
    }

    // MARK: - Steps

    private var welcomeStep: some View {
        VStack(spacing: 16) {
            Spacer()
            if let icon = NSApp.applicationIconImage {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 80, height: 80)
            } else {
                Image(systemName: "waveform.circle.fill")
                    .font(.system(size: 72))
                    .foregroundStyle(Color.accentColor)
            }
            Text(L10n.tr("onboarding.welcome.title"))
                .font(.largeTitle.bold())
            Text(L10n.tr("onboarding.welcome.body"))
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
            Spacer()
        }
    }

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.tr("onboarding.perms.title"))
                .font(.title2.bold())
            Text(L10n.tr("onboarding.perms.body"))
                .foregroundStyle(.secondary)

            VStack(spacing: 12) {
                permissionRow(
                    icon: "mic.fill",
                    title: L10n.tr("onboarding.perms.mic"),
                    badge: micBadgeText,
                    granted: model.micStatus == .authorized
                ) {
                    AVCaptureDevice.requestAccess(for: .audio) { _ in
                        DispatchQueue.main.async {
                            model.micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
                        }
                    }
                }

                permissionRow(
                    icon: "waveform.and.mic",
                    title: L10n.tr("onboarding.perms.speech"),
                    badge: speechBadgeText,
                    granted: model.speechStatus == .authorized
                ) {
                    SFSpeechRecognizer.requestAuthorization { status in
                        DispatchQueue.main.async {
                            model.speechStatus = status
                        }
                    }
                }
            }
            .padding(.top, 8)
            Spacer()
        }
    }

    private func permissionRow(icon: String, title: String, badge: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: icon)
                .font(.title2)
                .frame(width: 32)
                .foregroundStyle(granted ? .green : .accentColor)
            VStack(alignment: .leading) {
                Text(title).font(.headline)
                Text(badge)
                    .font(.caption)
                    .foregroundStyle(granted ? .green : .secondary)
            }
            Spacer()
            if !granted {
                Button(L10n.tr("onboarding.perms.request"), action: action)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.title3)
            }
        }
        .padding(12)
        .background(Color.primary.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var micBadgeText: String {
        switch model.micStatus {
        case .authorized: return L10n.tr("onboarding.perms.granted")
        case .denied, .restricted: return L10n.tr("onboarding.perms.denied")
        default: return L10n.tr("onboarding.perms.not_set")
        }
    }

    private var speechBadgeText: String {
        switch model.speechStatus {
        case .authorized: return L10n.tr("onboarding.perms.granted")
        case .denied, .restricted: return L10n.tr("onboarding.perms.denied")
        default: return L10n.tr("onboarding.perms.not_set")
        }
    }

    private var deviceStep: some View {
        let dev = appState.resolvedDevice
        let maxCh = max(1, dev?.inputChannels ?? 2)
        let labels: [String] = {
            let l = dev?.channelDisplayName(for: appState.settings.channelLeft) ?? "Ch \(appState.settings.channelLeft)"
            if let r = appState.settings.channelRight {
                return [l, dev?.channelDisplayName(for: r) ?? "Ch \(r)"]
            }
            return [l]
        }()

        return VStack(alignment: .leading, spacing: 12) {
            Text(L10n.tr("onboarding.device.title"))
                .font(.title2.bold())
            Text(L10n.tr("onboarding.device.body"))
                .foregroundStyle(.secondary)

            HStack {
                Text(L10n.tr("rec.device"))
                    .frame(width: 110, alignment: .trailing)
                Picker("", selection: Binding(
                    get: { appState.settings.inputDeviceUID ?? dev?.uid ?? "" },
                    set: { uid in
                        appState.settings.inputDeviceUID = uid.isEmpty ? nil : uid
                        if let d = appState.inputDevices.first(where: { $0.uid == uid }) {
                            appState.settings.inputDeviceName = d.name
                            appState.settings.channelLeft = min(appState.settings.channelLeft, d.inputChannels)
                            if let r = appState.settings.channelRight, r > d.inputChannels {
                                appState.settings.channelRight = d.inputChannels >= 2 ? 2 : nil
                            }
                        }
                    }
                )) {
                    ForEach(appState.inputDevices) { d in
                        Text("\(d.name) (\(d.inputChannels)ch)").tag(d.uid)
                    }
                }
                .labelsHidden()
            }

            HStack {
                Text("").frame(width: 110)
                Toggle(L10n.tr("rec.mono"), isOn: Binding(
                    get: { appState.settings.channelRight == nil },
                    set: { mono in
                        appState.settings.channelRight = mono ? nil : min(maxCh, appState.settings.channelLeft + 1)
                    }
                ))
            }

            HStack {
                Text(appState.settings.channelRight == nil ? L10n.tr("rec.channel_mono") : L10n.tr("rec.channel_left"))
                    .frame(width: 110, alignment: .trailing)
                Picker("", selection: $appState.settings.channelLeft) {
                    ForEach(1...maxCh, id: \.self) { ch in
                        Text(dev?.channelDisplayName(for: ch) ?? "Ch \(ch)").tag(ch)
                    }
                }
                .labelsHidden()
            }

            if appState.settings.channelRight != nil {
                HStack {
                    Text(L10n.tr("rec.channel_right"))
                        .frame(width: 110, alignment: .trailing)
                    Picker("", selection: Binding(
                        get: { appState.settings.channelRight ?? min(2, maxCh) },
                        set: { appState.settings.channelRight = $0 }
                    )) {
                        ForEach(1...maxCh, id: \.self) { ch in
                            Text(dev?.channelDisplayName(for: ch) ?? "Ch \(ch)").tag(ch)
                        }
                    }
                    .labelsHidden()
                }
            }

            LevelMeterView(
                model: appState.meterModel,
                channelLabels: labels
            )

            Spacer()
        }
    }

    private var foldersStep: some View {
        let uploadBinding = Binding<String>(
            get: { appState.settings.uploadDir ?? "" },
            set: { appState.settings.uploadDir = $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        )
        return VStack(alignment: .leading, spacing: 14) {
            Text(L10n.tr("onboarding.folders.title"))
                .font(.title2.bold())
            Text(L10n.tr("onboarding.folders.body"))
                .foregroundStyle(.secondary)

            FolderPickerRow(label: L10n.tr("rec.local_dir"), path: $appState.settings.localRecordingDir)
            FolderPickerRow(label: L10n.tr("folders.camera_dir"), path: $appState.settings.cameraDir)
            FolderPickerRow(label: L10n.tr("folders.output_dir"), path: $appState.settings.outputDir)
            FolderPickerRow(label: L10n.tr("folders.upload_dir"), path: uploadBinding, optionalClear: true)
            Text(L10n.tr("folders.upload_dir.hint"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 163)

            Spacer()
        }
    }

    private var alignModeStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.tr("onboarding.mode.title"))
                .font(.title2.bold())
            Text(L10n.tr("onboarding.mode.body"))
                .foregroundStyle(.secondary)

            ForEach(CamSyncSettings.AlignMode.allCases, id: \.self) { mode in
                let selected = appState.settings.alignMode == mode
                Button {
                    appState.settings.alignMode = mode
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(selected ? Color.accentColor : .secondary)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(modeTitle(mode)).font(.headline)
                            Text(modeDesc(mode)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(12)
                    .background(selected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(selected ? Color.accentColor : Color.clear, lineWidth: 1.5)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
    }

    private func modeTitle(_ mode: CamSyncSettings.AlignMode) -> String {
        switch mode {
        case .local: return L10n.tr("folders.mode.local")
        case .nas: return L10n.tr("folders.mode.nas")
        case .manual: return L10n.tr("folders.mode.manual")
        }
    }

    private func modeDesc(_ mode: CamSyncSettings.AlignMode) -> String {
        switch mode {
        case .local: return L10n.tr("folders.mode.local.desc")
        case .nas: return L10n.tr("folders.mode.nas.desc")
        case .manual: return L10n.tr("folders.mode.manual.desc")
        }
    }

    private var hotkeyStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.tr("onboarding.hotkey.title"))
                .font(.title2.bold())
            Text(L10n.tr("onboarding.hotkey.body"))
                .foregroundStyle(.secondary)

            HStack {
                Text(L10n.tr("gen.hotkey"))
                Spacer()
                HotkeyRecorderView(hotkey: $appState.settings.hotkey)
            }
            .padding(14)
            .background(Color.primary.opacity(0.04))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            Spacer()
        }
    }

    private var doneStep: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 64))
                .foregroundStyle(.green)
            Text(L10n.tr("onboarding.done.title"))
                .font(.title.bold())
            Text(L10n.tr("onboarding.done.body"))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            Spacer()
        }
    }
}
