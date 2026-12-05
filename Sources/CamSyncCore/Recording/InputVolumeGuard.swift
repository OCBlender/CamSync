import CoreAudio
import Foundation

/// Keeps the recording device's input from being silenced by other apps.
///
/// PICO Streaming Service (and similar "virtual mic" apps) set the system input volume of the
/// audio interface to 0 when streaming starts. The interface keeps delivering buffers, just all
/// zeros, so recordings silently come out empty. This watches the device's input volume / mute
/// (master element and the recorded channels) and undoes such changes: a volume of 0 is restored
/// to 100 %, mute is cleared. Non-zero volume changes are left alone (a deliberate user tweak).
public final class InputVolumeGuard: @unchecked Sendable {
    /// Called on the guard's queue with a short description of what was restored.
    public var onRestored: ((String) -> Void)?

    private let queue = DispatchQueue(label: "io.github.camsync.inputvolumeguard", qos: .userInitiated)
    private var deviceID: AudioDeviceID = kAudioObjectUnknown
    private var elements: [AudioObjectPropertyElement] = []
    private var listeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    public init() {}

    deinit { removeListeners() }

    /// Starts guarding `deviceID` for the given 1-based channels (plus the master element).
    public func watch(deviceID: AudioDeviceID, channels: [Int]) {
        queue.sync {
            let els = [kAudioObjectPropertyElementMain] + channels.filter { $0 > 0 }.map { AudioObjectPropertyElement($0) }
            if deviceID == self.deviceID && els == self.elements { return }
            removeListeners()
            self.deviceID = deviceID
            self.elements = els
            installListeners()
        }
        enforce()
    }

    public func stop() {
        queue.sync {
            removeListeners()
            deviceID = kAudioObjectUnknown
            elements = []
        }
    }

    /// Checks the current state now and restores anything that silences the input.
    public func enforce() {
        queue.async { [weak self] in self?.enforceOnQueue() }
    }

    // MARK: - Private

    private func enforceOnQueue() {
        guard deviceID != kAudioObjectUnknown else { return }
        var fixed: [String] = []
        for el in elements {
            let label = el == kAudioObjectPropertyElementMain ? "master" : "ch \(el)"
            var volAddr = address(kAudioDevicePropertyVolumeScalar, el)
            if let vol: Float32 = get(&volAddr), vol <= 0.001, isSettable(&volAddr) {
                var one: Float32 = 1.0
                if AudioObjectSetPropertyData(deviceID, &volAddr, 0, nil, UInt32(MemoryLayout<Float32>.size), &one) == noErr {
                    fixed.append("\(label) volume 0% → 100%")
                }
            }
            var muteAddr = address(kAudioDevicePropertyMute, el)
            if let mute: UInt32 = get(&muteAddr), mute != 0, isSettable(&muteAddr) {
                var zero: UInt32 = 0
                if AudioObjectSetPropertyData(deviceID, &muteAddr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &zero) == noErr {
                    fixed.append("\(label) unmuted")
                }
            }
        }
        if !fixed.isEmpty { onRestored?(fixed.joined(separator: ", ")) }
    }

    private func address(_ selector: AudioObjectPropertySelector, _ element: AudioObjectPropertyElement) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeInput, mElement: element)
    }

    private func get<T: BinaryInteger>(_ addr: inout AudioObjectPropertyAddress) -> T? where T: FixedWidthInteger {
        guard AudioObjectHasProperty(deviceID, &addr) else { return nil }
        var value: T = 0
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    private func get(_ addr: inout AudioObjectPropertyAddress) -> Float32? {
        guard AudioObjectHasProperty(deviceID, &addr) else { return nil }
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    private func isSettable(_ addr: inout AudioObjectPropertyAddress) -> Bool {
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(deviceID, &addr, &settable) == noErr && settable.boolValue
    }

    private func installListeners() {
        for el in elements {
            for sel in [kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute] {
                var addr = address(sel, el)
                guard AudioObjectHasProperty(deviceID, &addr) else { continue }
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.enforceOnQueue() }
                if AudioObjectAddPropertyListenerBlock(deviceID, &addr, queue, block) == noErr {
                    listeners.append((addr, block))
                }
            }
        }
    }

    private func removeListeners() {
        for (addr, block) in listeners {
            var a = addr
            AudioObjectRemovePropertyListenerBlock(deviceID, &a, queue, block)
        }
        listeners.removeAll()
    }
}
