import Foundation
import CamSyncCore

/// Localization helper supporting runtime language override (System / zh-Hans / en).
/// Loads from Bundle.main (.app Resources), falls back to Bundle.module (SwiftPM), and then inline fallback.
public enum L10n {
    private static var currentLanguage: CamSyncSettings.Language = .system
    private static var cachedBundle: Bundle?

    public static func configure(language: CamSyncSettings.Language) {
        currentLanguage = language
        cachedBundle = resolveBundle(for: language)
    }

    public static func tr(_ key: String) -> String {
        let bundle = cachedBundle ?? resolveBundle(for: currentLanguage)
        if let bundle {
            let value = bundle.localizedString(forKey: key, value: "\u{0000}", table: nil)
            if value != "\u{0000}" {
                return value
            }
        }
        return fallback(for: key)
    }

    public static func tr(_ key: String, _ args: CVarArg...) -> String {
        let format = tr(key)
        return String(format: format, arguments: args)
    }

    private static func resolveBundle(for language: CamSyncSettings.Language) -> Bundle? {
        let langCode: String
        switch language {
        case .en:
            langCode = "en"
        case .zhHans:
            langCode = "zh-Hans"
        case .system:
            let preferred = Locale.preferredLanguages.first ?? "en"
            langCode = preferred.lowercased().hasPrefix("zh") ? "zh-Hans" : "en"
        }

        // 1. Check Bundle.main (packaged .app/Contents/Resources/<lang>.lproj)
        if let path = Bundle.main.path(forResource: langCode, ofType: "lproj"),
           let b = Bundle(path: path) {
            return b
        }
        // 2. Check SwiftPM Bundle.module
        if let path = Bundle.module.path(forResource: langCode, ofType: "lproj"),
           let b = Bundle(path: path) {
            return b
        }
        return nil
    }

    private static func isChinese() -> Bool {
        switch currentLanguage {
        case .zhHans: return true
        case .en: return false
        case .system:
            return (Locale.preferredLanguages.first ?? "en").lowercased().hasPrefix("zh")
        }
    }

    private static func fallback(for key: String) -> String {
        let table = isChinese() ? zhFallback : enFallback
        return table[key] ?? enFallback[key] ?? key
    }

    private static let enFallback: [String: String] = [
        "menu.start_recording": "Start Recording",
        "menu.stop_recording": "Stop Recording",
        "menu.align_now": "Align Now",
        "menu.upload_pending": "Upload Pending",
        "menu.open_output": "Open Output Folder",
        "menu.open_recordings": "Open Recordings Folder",
        "menu.open_camera": "Open Camera Folder",
        "menu.settings": "Settings…",
        "menu.check_updates": "Check for Updates…",
        "menu.about": "About CamSync",
        "menu.quit": "Quit CamSync",
        "status.idle": "Idle — %@",
        "status.recording": "Recording %@ (%@)",
        "status.aligning": "Aligning %@",
        "status.uploading": "Uploading recordings…",
        "status.done_align": "Aligned: %d OK, %d NG, %d Failed",
        "status.no_device": "No input device",
        "settings.title": "CamSync Settings",
        "tab.recording": "Recording",
        "tab.folders": "Folders & Sync",
        "tab.processing": "Processing",
        "tab.ng": "NG Detection",
        "tab.general": "General",
        "onboarding.title": "Welcome to CamSync",
    ]

    private static let zhFallback: [String: String] = [
        "menu.start_recording": "开始录音",
        "menu.stop_recording": "停止录音",
        "menu.align_now": "立即对齐",
        "menu.upload_pending": "上传待同步录音",
        "menu.open_output": "打开成片目录",
        "menu.open_recordings": "打开录音目录",
        "menu.open_camera": "打开相机目录",
        "menu.settings": "设置…",
        "menu.check_updates": "检查更新…",
        "menu.about": "关于 CamSync",
        "menu.quit": "退出 CamSync",
        "status.idle": "空闲 — %@",
        "status.recording": "录音中 %@ (%@)",
        "status.aligning": "对齐中 %@",
        "status.uploading": "正在上传录音…",
        "status.done_align": "对齐完成：%d 成功，%d NG，%d 失败",
        "status.no_device": "无输入设备",
        "settings.title": "CamSync 设置",
        "tab.recording": "录音",
        "tab.folders": "目录与同步",
        "tab.processing": "音频处理",
        "tab.ng": "NG 识别",
        "tab.general": "通用",
        "onboarding.title": "欢迎使用 CamSync",
    ]
}
