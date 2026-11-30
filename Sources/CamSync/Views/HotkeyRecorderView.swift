import SwiftUI
import Cocoa
import Carbon
import CamSyncCore

@MainActor
private final class HotkeyRecorderModel: ObservableObject {
    @Published var isRecording = false
    var eventMonitor: Any?

    func stopListening() {
        isRecording = false
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }
}

/// Interactive global hotkey recorder backed by a local NSEvent monitor.
struct HotkeyRecorderView: View {
    @Binding var hotkey: CamSyncSettings.Hotkey?
    @StateObject private var model = HotkeyRecorderModel()

    var body: some View {
        HStack(spacing: 8) {
            Button {
                if model.isRecording {
                    model.stopListening()
                } else {
                    startListening()
                }
            } label: {
                Text(buttonLabel)
                    .font(.system(.body, design: .monospaced))
                    .frame(minWidth: 150)
                    .padding(.vertical, 4)
                    .padding(.horizontal, 10)
                    .background(model.isRecording ? Color.accentColor.opacity(0.2) : Color.primary.opacity(0.06))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(model.isRecording ? Color.accentColor : Color.secondary.opacity(0.3), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)

            if hotkey != nil {
                Button(L10n.tr("rec.clear")) {
                    model.stopListening()
                    hotkey = nil
                }
                .controlSize(.small)
            }
        }
        .onDisappear {
            model.stopListening()
        }
    }

    private var buttonLabel: String {
        if model.isRecording {
            return L10n.tr("gen.hotkey_press")
        }
        let str = GlobalHotkeyManager.displayString(for: hotkey)
        return str.isEmpty ? L10n.tr("gen.hotkey_placeholder") : str
    }

    private func startListening() {
        model.stopListening()
        model.isRecording = true
        model.eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let code = UInt32(event.keyCode)
            if Int(code) == kVK_Escape {
                model.stopListening()
                return nil
            }
            let mods = GlobalHotkeyManager.carbonModifiers(from: event.modifierFlags)
            if mods != 0 {
                hotkey = CamSyncSettings.Hotkey(keyCode: code, modifiers: mods)
                model.stopListening()
            }
            return nil
        }
    }
}
