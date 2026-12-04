import Foundation

/// 全局设置。App 与 camsync-cli 共用同一个 JSON 文件：
/// ~/Library/Application Support/CamSync/settings.json
public struct CamSyncSettings: Codable, Equatable, Sendable {

    public enum AlignMode: String, Codable, CaseIterable, Sendable {
        /// 停止录音后在 Mac 本地对齐
        case local
        /// 只上传录音，由 NAS 上的 Docker 容器对齐
        case nas
        /// 只录音，不自动对齐（可在菜单里手动触发）
        case manual
    }

    public enum AudioFormat: String, Codable, CaseIterable, Sendable {
        /// 32-bit 浮点，超过 0 dBFS 不削波（默认）
        case float32
        /// 24-bit 定点
        case pcm24
    }

    public enum Language: String, Codable, CaseIterable, Sendable {
        case system, zhHans = "zh-Hans", en
    }

    public struct Hotkey: Codable, Equatable, Sendable {
        /// Carbon 虚拟键码（kVK_*）
        public var keyCode: UInt32
        /// Carbon 修饰键掩码（cmdKey | optionKey | controlKey | shiftKey）
        public var modifiers: UInt32
        public init(keyCode: UInt32, modifiers: UInt32) {
            self.keyCode = keyCode
            self.modifiers = modifiers
        }
    }

    // MARK: 录音
    /// CoreAudio 设备 UID；nil = 系统默认输入设备
    public var inputDeviceUID: String?
    /// 设备名（仅用于显示 / 设备 UID 变化时按名字回退匹配）
    public var inputDeviceName: String?
    /// 左声道取设备的第几路输入（从 1 开始）
    public var channelLeft: Int = 1
    /// 右声道取第几路；nil = 单声道录音
    public var channelRight: Int? = 2
    /// 录音文件采样率（需与相机一致，通常 48000）
    public var sampleRate: Int = 48000
    /// 每个 WAV 分段的分钟数：分段写完才会上传到 NAS，越短出片越快
    public var segmentMinutes: Int = 5
    /// 本地录音目录
    public var localRecordingDir: String = CamSyncSettings.defaultLocalRecordingDir
    /// 停止后把录音复制到这里（例如 NAS 的 _audio 目录）；nil = 不复制
    public var uploadDir: String?
    /// 一直录：打开 App 自动开始录音，退出时清理没和任何相机视频重叠的录音段
    public var alwaysRecord: Bool = true
    /// 没用的录音段在上传目录（NAS）里保留多少天后删除
    public var unusedRetentionDays: Int = 7

    // MARK: 对齐
    public var alignMode: AlignMode = .local
    /// 相机素材目录（例如相机 FTP 同步到的文件夹）
    public var cameraDir: String = ""
    /// 成片输出目录
    public var outputDir: String = ""
    /// 相机时间与录音时间最多相差多少分钟
    public var windowMinutes: Double = 120
    /// 目标响度（LUFS）；nil = 不做自动增益
    public var targetLUFS: Double? = -16
    /// 自动增益上限（dB）
    public var maxGainDB: Double = 20
    public var audioFormat: AudioFormat = .float32
    /// 成片里保留相机原声作为第 2 条音轨
    public var keepCameraAudio: Bool = true

    // MARK: NG
    public var ngEnabled: Bool = true
    public var ngPhrases: [String] = ["这条作废", "这条不要", "这段作废", "这段不要", "这个作废", "这个不要"]
    /// 只识别每个片段最后 N 秒
    public var ngTailSeconds: Double = 6
    /// 语音识别语言，例如 zh-CN / en-US
    public var ngLocale: String = "zh-CN"
    /// NG 片段放到输出目录下的这个子文件夹
    public var ngFolderName: String = "_ng"

    // MARK: 界面
    public var hotkey: Hotkey? = Hotkey(keyCode: 15 /* kVK_ANSI_R */, modifiers: 0x0800 | 0x1000 /* optionKey | controlKey */)
    public var language: Language = .system
    public var launchAtLogin: Bool = false
    public var onboardingCompleted: Bool = false

    public init() {}

    // MARK: - 默认值与持久化

    public static var defaultLocalRecordingDir: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Music/CamSync Recordings").path
    }

    public static var supportDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("CamSync", isDirectory: true)
    }

    public static var fileURL: URL { supportDir.appendingPathComponent("settings.json") }

    /// 读取设置；文件不存在或损坏时返回默认值。新增字段缺失时使用默认值。
    public static func load(from url: URL = fileURL) -> CamSyncSettings {
        guard let data = try? Data(contentsOf: url) else { return CamSyncSettings() }
        return (try? JSONDecoder().decode(CamSyncSettings.self, from: data)) ?? CamSyncSettings()
    }

    public func save(to url: URL = fileURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: url, options: .atomic)
    }

    private enum CodingKeys: String, CodingKey {
        case inputDeviceUID, inputDeviceName, channelLeft, channelRight
        case sampleRate, segmentMinutes, localRecordingDir, uploadDir
        case alwaysRecord, unusedRetentionDays
        case alignMode, cameraDir, outputDir, windowMinutes
        case targetLUFS, maxGainDB, audioFormat, keepCameraAudio
        case ngEnabled, ngPhrases, ngTailSeconds, ngLocale, ngFolderName
        case hotkey, language, launchAtLogin, onboardingCompleted
    }

    /// 显式编码：对带有非 nil 默认值的可选字段（channelRight / targetLUFS / hotkey）
    /// 写入显式 null，确保“主动关闭”重开 App 后不会被还原为默认值。
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(inputDeviceUID, forKey: .inputDeviceUID)
        try c.encodeIfPresent(inputDeviceName, forKey: .inputDeviceName)
        try c.encode(channelLeft, forKey: .channelLeft)
        try c.encode(channelRight, forKey: .channelRight)
        try c.encode(sampleRate, forKey: .sampleRate)
        try c.encode(segmentMinutes, forKey: .segmentMinutes)
        try c.encode(localRecordingDir, forKey: .localRecordingDir)
        try c.encodeIfPresent(uploadDir, forKey: .uploadDir)
        try c.encode(alwaysRecord, forKey: .alwaysRecord)
        try c.encode(unusedRetentionDays, forKey: .unusedRetentionDays)
        try c.encode(alignMode, forKey: .alignMode)
        try c.encode(cameraDir, forKey: .cameraDir)
        try c.encode(outputDir, forKey: .outputDir)
        try c.encode(windowMinutes, forKey: .windowMinutes)
        try c.encode(targetLUFS, forKey: .targetLUFS)
        try c.encode(maxGainDB, forKey: .maxGainDB)
        try c.encode(audioFormat, forKey: .audioFormat)
        try c.encode(keepCameraAudio, forKey: .keepCameraAudio)
        try c.encode(ngEnabled, forKey: .ngEnabled)
        try c.encode(ngPhrases, forKey: .ngPhrases)
        try c.encode(ngTailSeconds, forKey: .ngTailSeconds)
        try c.encode(ngLocale, forKey: .ngLocale)
        try c.encode(ngFolderName, forKey: .ngFolderName)
        try c.encode(hotkey, forKey: .hotkey)
        try c.encode(language, forKey: .language)
        try c.encode(launchAtLogin, forKey: .launchAtLogin)
        try c.encode(onboardingCompleted, forKey: .onboardingCompleted)
    }

    /// 宽容解码：任何缺失字段都回退到默认值，保证升级后旧配置仍可读取。
    public init(from decoder: Decoder) throws {
        let d = CamSyncSettings()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        inputDeviceUID = try c.decodeIfPresent(String.self, forKey: .inputDeviceUID)
        inputDeviceName = try c.decodeIfPresent(String.self, forKey: .inputDeviceName)
        channelLeft = try c.decodeIfPresent(Int.self, forKey: .channelLeft) ?? d.channelLeft
        channelRight = c.contains(.channelRight) ? try c.decodeIfPresent(Int.self, forKey: .channelRight) : d.channelRight
        sampleRate = try c.decodeIfPresent(Int.self, forKey: .sampleRate) ?? d.sampleRate
        segmentMinutes = try c.decodeIfPresent(Int.self, forKey: .segmentMinutes) ?? d.segmentMinutes
        localRecordingDir = try c.decodeIfPresent(String.self, forKey: .localRecordingDir) ?? d.localRecordingDir
        uploadDir = try c.decodeIfPresent(String.self, forKey: .uploadDir)
        alwaysRecord = try c.decodeIfPresent(Bool.self, forKey: .alwaysRecord) ?? d.alwaysRecord
        unusedRetentionDays = try c.decodeIfPresent(Int.self, forKey: .unusedRetentionDays) ?? d.unusedRetentionDays
        alignMode = try c.decodeIfPresent(AlignMode.self, forKey: .alignMode) ?? d.alignMode
        cameraDir = try c.decodeIfPresent(String.self, forKey: .cameraDir) ?? d.cameraDir
        outputDir = try c.decodeIfPresent(String.self, forKey: .outputDir) ?? d.outputDir
        windowMinutes = try c.decodeIfPresent(Double.self, forKey: .windowMinutes) ?? d.windowMinutes
        targetLUFS = c.contains(.targetLUFS) ? try c.decodeIfPresent(Double.self, forKey: .targetLUFS) : d.targetLUFS
        maxGainDB = try c.decodeIfPresent(Double.self, forKey: .maxGainDB) ?? d.maxGainDB
        audioFormat = try c.decodeIfPresent(AudioFormat.self, forKey: .audioFormat) ?? d.audioFormat
        keepCameraAudio = try c.decodeIfPresent(Bool.self, forKey: .keepCameraAudio) ?? d.keepCameraAudio
        ngEnabled = try c.decodeIfPresent(Bool.self, forKey: .ngEnabled) ?? d.ngEnabled
        ngPhrases = try c.decodeIfPresent([String].self, forKey: .ngPhrases) ?? d.ngPhrases
        ngTailSeconds = try c.decodeIfPresent(Double.self, forKey: .ngTailSeconds) ?? d.ngTailSeconds
        ngLocale = try c.decodeIfPresent(String.self, forKey: .ngLocale) ?? d.ngLocale
        ngFolderName = try c.decodeIfPresent(String.self, forKey: .ngFolderName) ?? d.ngFolderName
        hotkey = c.contains(.hotkey) ? try c.decodeIfPresent(Hotkey.self, forKey: .hotkey) : d.hotkey
        language = try c.decodeIfPresent(Language.self, forKey: .language) ?? d.language
        launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? d.launchAtLogin
        onboardingCompleted = try c.decodeIfPresent(Bool.self, forKey: .onboardingCompleted) ?? d.onboardingCompleted
    }
}
