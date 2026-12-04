import Foundation
import CoreAudio
import Combine

/// Metadata for a CoreAudio input device.
public struct AudioDeviceInfo: Identifiable, Equatable, Hashable, Sendable {
    public let id: AudioDeviceID
    public let uid: String
    public let name: String
    public let manufacturer: String
    public let inputChannels: Int
    /// 1-based channel i corresponds to channelNames[i - 1].
    public let channelNames: [String]
    public let sampleRate: Double
    /// CoreAudio transport type (`kAudioDeviceTransportType*`).
    public let transportType: UInt32

    /// Software-only device (e.g. a streaming app's virtual microphone). Never picked automatically.
    public var isVirtual: Bool { transportType == kAudioDeviceTransportTypeVirtual }

    public init(
        id: AudioDeviceID,
        uid: String,
        name: String,
        manufacturer: String,
        inputChannels: Int,
        channelNames: [String],
        sampleRate: Double,
        transportType: UInt32 = 0
    ) {
        self.id = id
        self.uid = uid
        self.name = name
        self.manufacturer = manufacturer
        self.inputChannels = inputChannels
        self.channelNames = channelNames
        self.sampleRate = sampleRate
        self.transportType = transportType
    }

    /// Returns display name for a 1-based channel index.
    public func channelDisplayName(for oneBasedChannel: Int) -> String {
        guard oneBasedChannel >= 1 else { return "Ch \(oneBasedChannel)" }
        if oneBasedChannel <= channelNames.count {
            let label = channelNames[oneBasedChannel - 1]
            if !label.isEmpty && label != "Ch \(oneBasedChannel)" {
                return "\(oneBasedChannel): \(label)"
            }
        }
        return "Ch \(oneBasedChannel)"
    }
}

/// Enumerates CoreAudio input devices and listens for hot-plug changes.
public final class AudioDeviceManager: ObservableObject, @unchecked Sendable {
    @Published public private(set) var inputDevices: [AudioDeviceInfo] = []
    public var onDevicesChanged: (([AudioDeviceInfo]) -> Void)?

    private var devicesListenerBlock: AudioObjectPropertyListenerBlock?
    private var defaultInputListenerBlock: AudioObjectPropertyListenerBlock?
    private let listenerQueue = DispatchQueue(label: "io.github.camsync.audiodevicemanager", qos: .userInitiated)

    public init(startListening: Bool = true) {
        self.inputDevices = Self.enumerateInputDevices()
        if startListening {
            installListeners()
        }
    }

    deinit {
        removeListeners()
    }

    public func refresh() {
        let devices = Self.enumerateInputDevices()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.inputDevices = devices
            self.onDevicesChanged?(devices)
        }
    }

    // MARK: - Device Resolution

    /// Resolves a device by UID, falling back to name match, then system default input, then first input device.
    public static func resolveDevice(uid: String?, fallbackName: String? = nil) -> AudioDeviceInfo? {
        let devices = enumerateInputDevices()
        if let uid, !uid.isEmpty, let exact = devices.first(where: { $0.uid == uid }) {
            return exact
        }
        if let fallbackName, !fallbackName.isEmpty {
            if let exactName = devices.first(where: { $0.name == fallbackName }) {
                return exactName
            }
            if let partial = devices.first(where: { $0.name.localizedCaseInsensitiveContains(fallbackName) }) {
                return partial
            }
        }
        if let defaultID = defaultInputDeviceID(), let def = devices.first(where: { $0.id == defaultID }) {
            return def
        }
        return devices.first
    }

    public static func defaultInputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    // MARK: - CoreAudio Enumeration

    public static func enumerateInputDevices() -> [AudioDeviceInfo] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return []
        }

        var result: [AudioDeviceInfo] = []
        result.reserveCapacity(count)

        for deviceID in deviceIDs {
            let inputChannels = inputChannelCount(for: deviceID)
            guard inputChannels > 0 else { continue }

            let uid = stringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID) ?? "\(deviceID)"
            let name = stringProperty(deviceID, selector: kAudioDevicePropertyDeviceNameCFString) ?? "Audio Device \(deviceID)"
            let manufacturer = stringProperty(deviceID, selector: kAudioDevicePropertyDeviceManufacturerCFString) ?? ""
            let sampleRate = nominalSampleRate(for: deviceID) ?? 48000.0
            let channelNames = fetchChannelNames(for: deviceID, count: inputChannels)

            result.append(AudioDeviceInfo(
                id: deviceID,
                uid: uid,
                name: name,
                manufacturer: manufacturer,
                inputChannels: inputChannels,
                channelNames: channelNames,
                sampleRate: sampleRate,
                transportType: uint32Property(deviceID, selector: kAudioDevicePropertyTransportType) ?? 0
            ))
        }

        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public static func nominalSampleRate(for deviceID: AudioDeviceID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate) == noErr else {
            return nil
        }
        return rate
    }

    @discardableResult
    public static func setNominalSampleRate(_ rate: Double, for deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var isSettable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceID, &address, &isSettable) == noErr, isSettable.boolValue else {
            return false
        }
        var targetRate = Float64(rate)
        let size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &targetRate) == noErr
    }

    // MARK: - Private CoreAudio Helpers

    private static func uint32Property(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func inputChannelCount(for deviceID: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return 0
        }

        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: Int(dataSize), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawPtr.deallocate() }

        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, rawPtr) == noErr else {
            return 0
        }

        let bufferList = rawPtr.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        var total = 0
        for buf in buffers {
            total += Int(buf.mNumberChannels)
        }
        return total
    }

    private static func fetchChannelNames(for deviceID: AudioDeviceID, count: Int) -> [String] {
        var names: [String] = []
        names.reserveCapacity(count)
        for ch in 1...count {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyElementName,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: AudioObjectPropertyElement(ch)
            )
            var cfName: Unmanaged<CFString>?
            var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            if AudioObjectHasProperty(deviceID, &address),
               AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &cfName) == noErr,
               let str = cfName?.takeRetainedValue() as String?,
               !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                names.append(str.trimmingCharacters(in: .whitespacesAndNewlines))
            } else {
                names.append("Ch \(ch)")
            }
        }
        return names
    }

    private static func stringProperty(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &cfStr) == noErr else {
            return nil
        }
        return cfStr?.takeRetainedValue() as String?
    }

    // MARK: - Hot-plug Listeners

    private func installListeners() {
        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block1: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.refresh()
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devicesAddr, listenerQueue, block1) == noErr {
            devicesListenerBlock = block1
        }

        var defaultAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block2: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.refresh()
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultAddr, listenerQueue, block2) == noErr {
            defaultInputListenerBlock = block2
        }
    }

    private func removeListeners() {
        if let block1 = devicesListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, listenerQueue, block1)
            devicesListenerBlock = nil
        }
        if let block2 = defaultInputListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultInputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, listenerQueue, block2)
            defaultInputListenerBlock = nil
        }
    }
}
