import Foundation
import CoreAudio
import AudioToolbox
import Darwin

/// Per-channel audio level snapshot (~20 Hz).
public struct MeterSnapshot: Equatable, Sendable {
    /// Peak level in dBFS for each recorded channel (1 or 2 elements). Floor is -96 dBFS.
    public let peakDB: [Float]
    /// RMS level in dBFS for each recorded channel (1 or 2 elements). Floor is -96 dBFS.
    public let rmsDB: [Float]
    /// True if any recorded channel reached >= -0.5 dBFS in the latest window.
    public let clipped: Bool

    public static let silent = MeterSnapshot(peakDB: [-96, -96], rmsDB: [-96, -96], clipped: false)

    public init(peakDB: [Float], rmsDB: [Float], clipped: Bool) {
        self.peakDB = peakDB
        self.rmsDB = rmsDB
        self.clipped = clipped
    }
}

/// Lock-free Single-Producer Single-Consumer (SPSC) ring buffer for Float32 audio samples.
/// Producer = CoreAudio real-time render callback; Consumer = background I/O writer queue.
final class LockFreeFloatRingBuffer: @unchecked Sendable {
    private let buffer: UnsafeMutablePointer<Float>
    private let capacityMask: Int
    let capacity: Int

    // Accessed only by producer (writeIndex) and consumer (readIndex) with memory barriers.
    private var writeIndex: Int = 0
    private var readIndex: Int = 0

    /// Capacity is rounded up to a power of two.
    init(minCapacity: Int) {
        var cap = 1
        while cap < max(1024, minCapacity) {
            cap <<= 1
        }
        self.capacity = cap
        self.capacityMask = cap - 1
        self.buffer = .allocate(capacity: cap)
        self.buffer.initialize(repeating: 0, count: cap)
    }

    deinit {
        buffer.deallocate()
    }

    /// Producer-only: writes up to `count` floats without blocking. Returns count written.
    @inline(__always)
    @discardableResult
    func write(_ src: UnsafePointer<Float>, count: Int) -> Int {
        OSMemoryBarrier()
        let r = readIndex
        let w = writeIndex
        let free = capacity - (w &- r)
        let toWrite = min(count, free)
        guard toWrite > 0 else { return 0 }

        let start = w & capacityMask
        let firstPart = min(toWrite, capacity - start)
        buffer.advanced(by: start).update(from: src, count: firstPart)
        let secondPart = toWrite - firstPart
        if secondPart > 0 {
            buffer.update(from: src.advanced(by: firstPart), count: secondPart)
        }

        OSMemoryBarrier()
        writeIndex = w &+ toWrite
        return toWrite
    }

    /// Consumer-only: reads up to `maxCount` floats. Returns count read.
    @inline(__always)
    func read(into dst: UnsafeMutablePointer<Float>, maxCount: Int) -> Int {
        OSMemoryBarrier()
        let w = writeIndex
        let r = readIndex
        let available = w &- r
        let toRead = min(maxCount, available)
        guard toRead > 0 else { return 0 }

        let start = r & capacityMask
        let firstPart = min(toRead, capacity - start)
        dst.update(from: buffer.advanced(by: start), count: firstPart)
        let secondPart = toRead - firstPart
        if secondPart > 0 {
            dst.advanced(by: firstPart).update(from: buffer, count: secondPart)
        }

        OSMemoryBarrier()
        readIndex = r &+ toRead
        return toRead
    }
}

/// Configuration for an AUHAL capture / recording session.
public struct AudioRecorderConfig: Sendable {
    public let deviceID: AudioDeviceID
    /// 1-based channel index for left (or mono) channel.
    public let channelLeft: Int
    /// 1-based channel index for right channel, or nil for mono.
    public let channelRight: Int?
    public let targetSampleRate: Int
    public let segmentSeconds: TimeInterval
    /// If nil, runs in monitor-only mode (live meters, no WAV written, no sleep assertion).
    public let outputDirectory: URL?

    public init(
        deviceID: AudioDeviceID,
        channelLeft: Int,
        channelRight: Int?,
        targetSampleRate: Int = 48000,
        segmentSeconds: TimeInterval = 1800,
        outputDirectory: URL?
    ) {
        self.deviceID = deviceID
        self.channelLeft = max(1, channelLeft)
        self.channelRight = channelRight.map { max(1, $0) }
        self.targetSampleRate = targetSampleRate
        self.segmentSeconds = segmentSeconds
        self.outputDirectory = outputDirectory
    }
}

/// Native CoreAudio AUHAL recorder supporting arbitrary 1-based input channels on any device
/// without modifying the system default input device.
public final class AudioRecorder: @unchecked Sendable {
    public enum RecorderError: Error, LocalizedError {
        case audioUnitNotFound
        case coreAudioError(String, OSStatus)
        case invalidChannelConfiguration(String)
        case alreadyRunning

        public var errorDescription: String? {
            switch self {
            case .audioUnitNotFound: return "AUHAL audio unit not found"
            case .coreAudioError(let step, let status): return "CoreAudio error during \(step): \(status)"
            case .invalidChannelConfiguration(let msg): return "Invalid channel configuration: \(msg)"
            case .alreadyRunning: return "Recorder is already running"
            }
        }
    }

    public var onMeterUpdate: ((MeterSnapshot) -> Void)?
    public var onSegmentRotated: ((URL) -> Void)?
    public var onError: ((Error) -> Void)?

    public private(set) var isRunning: Bool = false
    public private(set) var actualSampleRate: Int = 48000
    public private(set) var recordedChannels: Int = 2

    private var audioUnit: AudioUnit?
    private var renderBufferListRaw: UnsafeMutableRawPointer?
    private var renderChannelBuffers: [UnsafeMutablePointer<Float>] = []
    private var maxFramesPerSlice: UInt32 = 4096
    private var deviceChannelCount: Int = 0
    private var leftChannelIndex: Int = 0       // 0-based
    private var rightChannelIndex: Int? = nil   // 0-based

    // Preallocated scratch buffer used ONLY inside the real-time callback to interleave selected channels
    private var callbackInterleaveBuffer: UnsafeMutablePointer<Float>?
    private var callbackInterleaveCapacity: Int = 0

    // Lock-free ring buffer between AUHAL callback and disk writer
    private var ringBuffer: LockFreeFloatRingBuffer?
    private var writer: WAVSegmentWriter?
    private var ioQueue = DispatchQueue(label: "io.github.camsync.wavwriter", qos: .userInitiated)
    private var ioTimer: DispatchSourceTimer?
    private var meterTimer: DispatchSourceTimer?
    private var drainScratch: UnsafeMutablePointer<Float>?
    private let drainScratchFrames = 8192

    // Meter accumulators updated on audio thread, read & reset on meter timer (20 Hz).
    // Protected by an unfair lock with negligible contention (nanoseconds, try-lock in audio thread).
    private var meterLock = os_unfair_lock_s()
    private var accPeak: [Float] = [0, 0]
    private var accSumSq: [Double] = [0, 0]
    private var accFrames: Int = 0

    // Optional linear resampler state when hardware rate != targetSampleRate
    private var deviceSampleRate: Double = 48000
    private var needsResampling: Bool = false
    private var resamplePhase: Double = 0
    private var resampleLastFrame: [Float] = [0, 0]
    private var resampleOutBuffer: [Float] = []

    // Idle sleep prevention token
    private var sleepActivity: NSObjectProtocol?

    public init() {}

    deinit {
        _ = stop()
    }

    /// Starts capturing (and writing WAV segments if `config.outputDirectory != nil`).
    public func start(config: AudioRecorderConfig) throws {
        guard !isRunning else { throw RecorderError.alreadyRunning }

        let outChannels = config.channelRight == nil ? 1 : 2
        self.recordedChannels = outChannels

        // Attempt to match device nominal sample rate to targetSampleRate if different
        if let currentRate = AudioDeviceManager.nominalSampleRate(for: config.deviceID),
           Int(currentRate.rounded()) != config.targetSampleRate {
            _ = AudioDeviceManager.setNominalSampleRate(Double(config.targetSampleRate), for: config.deviceID)
        }

        // 1. Find and instantiate AUHAL
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &desc) else {
            throw RecorderError.audioUnitNotFound
        }

        var unit: AudioUnit?
        var status = AudioComponentInstanceNew(component, &unit)
        guard status == noErr, let au = unit else {
            throw RecorderError.coreAudioError("AudioComponentInstanceNew", status)
        }

        do {
            // 2. Enable input (bus 1), disable output (bus 0)
            var enableIO: UInt32 = 1
            status = AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enableIO, UInt32(MemoryLayout<UInt32>.size))
            guard status == noErr else { throw RecorderError.coreAudioError("EnableIO input", status) }

            var disableIO: UInt32 = 0
            status = AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &disableIO, UInt32(MemoryLayout<UInt32>.size))
            guard status == noErr else { throw RecorderError.coreAudioError("DisableIO output", status) }

            // 3. Bind to specific device WITHOUT touching system default
            var devID = config.deviceID
            status = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &devID, UInt32(MemoryLayout<AudioDeviceID>.size))
            guard status == noErr else { throw RecorderError.coreAudioError("SetCurrentDevice", status) }

            // 4. Query device hardware input stream format (input scope, bus 1)
            var hwFormat = AudioStreamBasicDescription()
            var propSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            status = AudioUnitGetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hwFormat, &propSize)
            guard status == noErr else { throw RecorderError.coreAudioError("GetStreamFormat(input)", status) }

            let hwChannels = Int(hwFormat.mChannelsPerFrame)
            guard hwChannels > 0 else {
                throw RecorderError.invalidChannelConfiguration("Device reports 0 input channels")
            }

            self.deviceChannelCount = hwChannels
            self.deviceSampleRate = hwFormat.mSampleRate > 0 ? hwFormat.mSampleRate : Double(config.targetSampleRate)
            self.leftChannelIndex = min(max(0, config.channelLeft - 1), hwChannels - 1)
            self.rightChannelIndex = config.channelRight.map { min(max(0, $0 - 1), hwChannels - 1) }

            // 5. Configure client format on output scope of bus 1: non-interleaved Float32 at hardware channel count & sample rate
            var clientFormat = AudioStreamBasicDescription(
                mSampleRate: self.deviceSampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: 4,
                mFramesPerPacket: 1,
                mBytesPerFrame: 4,
                mChannelsPerFrame: UInt32(hwChannels),
                mBitsPerChannel: 32,
                mReserved: 0
            )
            status = AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &clientFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
            guard status == noErr else { throw RecorderError.coreAudioError("SetStreamFormat(client)", status) }

            // 6. Query max frames per slice
            var maxFrames: UInt32 = 4096
            var maxFramesSize = UInt32(MemoryLayout<UInt32>.size)
            if AudioUnitGetProperty(au, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, &maxFramesSize) == noErr, maxFrames > 0 {
                self.maxFramesPerSlice = max(maxFrames, 4096)
            } else {
                self.maxFramesPerSlice = 4096
            }

            // 7. Allocate non-interleaved render buffers
            allocateRenderBuffers(channels: hwChannels, maxFrames: Int(self.maxFramesPerSlice))
            self.callbackInterleaveCapacity = Int(self.maxFramesPerSlice) * outChannels
            self.callbackInterleaveBuffer = .allocate(capacity: self.callbackInterleaveCapacity)

            // 8. Setup WAV writer + ring buffer if recording to disk
            self.actualSampleRate = config.targetSampleRate
            self.needsResampling = abs(self.deviceSampleRate - Double(config.targetSampleRate)) > 1.0
            self.resamplePhase = 0
            self.resampleLastFrame = [Float](repeating: 0, count: outChannels)

            if let outDir = config.outputDirectory {
                let segWriter = try WAVSegmentWriter(
                    outputDirectory: outDir,
                    sampleRate: config.targetSampleRate,
                    channels: outChannels,
                    segmentSeconds: config.segmentSeconds
                )
                segWriter.onSegmentRotated = { [weak self] url in
                    self?.onSegmentRotated?(url)
                }
                self.writer = segWriter
                // ~4 seconds of audio buffer in ring buffer
                let ringCap = Int(self.deviceSampleRate) * outChannels * 4
                self.ringBuffer = LockFreeFloatRingBuffer(minCapacity: ringCap)
                self.drainScratch = .allocate(capacity: drainScratchFrames * outChannels)

                self.sleepActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.idleSystemSleepDisabled, .userInitiated],
                    reason: "CamSync Audio Recording"
                )
            }

            // 9. Reset meters
            os_unfair_lock_lock(&meterLock)
            accPeak = [Float](repeating: 0, count: outChannels)
            accSumSq = [Double](repeating: 0, count: outChannels)
            accFrames = 0
            os_unfair_lock_unlock(&meterLock)

            // 10. Install input callback
            var callbackStruct = AURenderCallbackStruct(
                inputProc: auhalInputCallback,
                inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
            )
            status = AudioUnitSetProperty(au, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &callbackStruct, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
            guard status == noErr else { throw RecorderError.coreAudioError("SetInputCallback", status) }

            // 11. Initialize & Start AUHAL
            status = AudioUnitInitialize(au)
            guard status == noErr else { throw RecorderError.coreAudioError("AudioUnitInitialize", status) }

            self.audioUnit = au

            // Start disk drain timer (every 20 ms) if recording
            if self.writer != nil {
                let timer = DispatchSource.makeTimerSource(queue: ioQueue)
                timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20))
                timer.setEventHandler { [weak self] in
                    self?.drainRingBufferToDisk()
                }
                timer.resume()
                self.ioTimer = timer
            }

            // Start ~30 Hz meter publisher timer (every 33 ms)
            let mTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInteractive))
            mTimer.schedule(deadline: .now() + .milliseconds(33), repeating: .milliseconds(33))
            mTimer.setEventHandler { [weak self] in
                self?.publishMeters()
            }
            mTimer.resume()
            self.meterTimer = mTimer

            status = AudioOutputUnitStart(au)
            guard status == noErr else { throw RecorderError.coreAudioError("AudioOutputUnitStart", status) }

            self.isRunning = true
        } catch {
            AudioComponentInstanceDispose(au)
            cleanupResources()
            throw error
        }
    }

    /// The WAV file currently being written, if any.
    public var currentSegmentURL: URL? {
        ioQueue.sync { writer?.currentSegmentURL }
    }

    /// Closes the WAV segment being written right now (after draining buffered audio) and returns it.
    /// Recording continues seamlessly into a new segment. Returns nil when not recording to disk.
    public func rotateSegment() -> URL? {
        var url: URL?
        ioQueue.sync {
            guard self.writer != nil else { return }
            self.drainRingBufferToDisk()
            url = self.writer?.rotateNow()
        }
        return url
    }

    /// Stops capture, drains remaining ring buffer samples to disk, finalizes WAV segments, and returns all segment URLs.
    @discardableResult
    public func stop() -> [URL] {
        guard isRunning || audioUnit != nil else { return [] }
        isRunning = false

        if let au = audioUnit {
            AudioOutputUnitStop(au)
            AudioUnitUninitialize(au)
            AudioComponentInstanceDispose(au)
            audioUnit = nil
        }

        meterTimer?.cancel()
        meterTimer = nil

        ioTimer?.cancel()
        ioTimer = nil

        var urls: [URL] = []
        ioQueue.sync {
            self.drainRingBufferToDisk()
            if let w = self.writer {
                urls = w.finalize()
            }
            self.writer = nil
        }

        cleanupResources()
        return urls
    }

    // MARK: - Real-time Audio Callback

    fileprivate func handleInputCallback(
        ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        inTimeStamp: UnsafePointer<AudioTimeStamp>,
        inBusNumber: UInt32,
        inNumberFrames: UInt32
    ) -> OSStatus {
        guard let au = audioUnit,
              let ablRaw = renderBufferListRaw,
              let interleave = callbackInterleaveBuffer else {
            return noErr
        }

        let frames = Int(inNumberFrames)
        guard frames > 0, frames <= Int(maxFramesPerSlice) else { return noErr }

        let ablPtr = ablRaw.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let byteSize = UInt32(frames * MemoryLayout<Float>.size)
        for i in 0..<buffers.count {
            buffers[i].mDataByteSize = byteSize
            buffers[i].mData = UnsafeMutableRawPointer(renderChannelBuffers[i])
        }

        let status = AudioUnitRender(au, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, ablPtr)
        guard status == noErr else { return status }

        let leftBuf = renderChannelBuffers[leftChannelIndex]
        var localPeakL: Float = 0
        var localSumSqL: Double = 0

        if let rightIdx = rightChannelIndex {
            let rightBuf = renderChannelBuffers[rightIdx]
            var localPeakR: Float = 0
            var localSumSqR: Double = 0

            for f in 0..<frames {
                let l = leftBuf[f]
                let r = rightBuf[f]
                interleave[f * 2] = l
                interleave[f * 2 + 1] = r

                let al = fabsf(l)
                if al > localPeakL { localPeakL = al }
                localSumSqL += Double(l) * Double(l)

                let ar = fabsf(r)
                if ar > localPeakR { localPeakR = ar }
                localSumSqR += Double(r) * Double(r)
            }

            if let ring = ringBuffer {
                ring.write(interleave, count: frames * 2)
            }

            if os_unfair_lock_trylock(&meterLock) {
                if localPeakL > accPeak[0] { accPeak[0] = localPeakL }
                if localPeakR > accPeak[1] { accPeak[1] = localPeakR }
                accSumSq[0] += localSumSqL
                accSumSq[1] += localSumSqR
                accFrames += frames
                os_unfair_lock_unlock(&meterLock)
            }
        } else {
            // Mono
            for f in 0..<frames {
                let l = leftBuf[f]
                interleave[f] = l
                let al = fabsf(l)
                if al > localPeakL { localPeakL = al }
                localSumSqL += Double(l) * Double(l)
            }

            if let ring = ringBuffer {
                ring.write(interleave, count: frames)
            }

            if os_unfair_lock_trylock(&meterLock) {
                if localPeakL > accPeak[0] { accPeak[0] = localPeakL }
                accSumSq[0] += localSumSqL
                accFrames += frames
                os_unfair_lock_unlock(&meterLock)
            }
        }

        return noErr
    }

    // MARK: - Background Disk Drain & Meters

    private func drainRingBufferToDisk() {
        guard let ring = ringBuffer, let writer = writer, let scratch = drainScratch else { return }
        let ch = recordedChannels
        let maxSamples = drainScratchFrames * ch

        while true {
            let samplesRead = ring.read(into: scratch, maxCount: maxSamples)
            if samplesRead == 0 { break }
            let framesRead = samplesRead / ch
            do {
                if needsResampling {
                    writeResampled(scratch, frameCount: framesRead, channels: ch, writer: writer)
                } else {
                    try writer.appendInterleavedFloat(scratch, frameCount: framesRead)
                }
            } catch {
                onError?(error)
            }
            if samplesRead < maxSamples { break }
        }
    }

    private func writeResampled(_ src: UnsafePointer<Float>, frameCount: Int, channels: Int, writer: WAVSegmentWriter) {
        guard frameCount > 0 else { return }
        let ratio = deviceSampleRate / Double(actualSampleRate)
        let estOutFrames = Int(Double(frameCount) / ratio) + 4
        resampleOutBuffer.removeAll(keepingCapacity: true)
        if resampleOutBuffer.capacity < estOutFrames * channels {
            resampleOutBuffer.reserveCapacity(estOutFrames * channels)
        }

        var pos = resamplePhase
        while pos < Double(frameCount) {
            let idx = Int(pos)
            let frac = Float(pos - Double(idx))
            for c in 0..<channels {
                let s0: Float = idx == 0 ? resampleLastFrame[c] : src[(idx - 1) * channels + c]
                let s1: Float = src[idx * channels + c]
                resampleOutBuffer.append(s0 + (s1 - s0) * frac)
            }
            pos += ratio
        }
        resamplePhase = pos - Double(frameCount)
        for c in 0..<channels {
            resampleLastFrame[c] = src[(frameCount - 1) * channels + c]
        }

        let outFrames = resampleOutBuffer.count / channels
        if outFrames > 0 {
            resampleOutBuffer.withUnsafeBufferPointer { buf in
                try? writer.appendInterleavedFloat(buf.baseAddress!, frameCount: outFrames)
            }
        }
    }

    private func publishMeters() {
        let ch = recordedChannels
        os_unfair_lock_lock(&meterLock)
        let peaks = accPeak
        let sumSqs = accSumSq
        let frames = accFrames
        accPeak = [Float](repeating: 0, count: ch)
        accSumSq = [Double](repeating: 0, count: ch)
        accFrames = 0
        os_unfair_lock_unlock(&meterLock)

        var peakDB = [Float](repeating: -96, count: ch)
        var rmsDB = [Float](repeating: -96, count: ch)
        var clipped = false

        for c in 0..<ch {
            let p = peaks[c]
            let pDB: Float = p > 1e-5 ? max(-96.0, 20.0 * log10f(p)) : -96.0
            peakDB[c] = pDB
            if pDB >= -0.5 { clipped = true }

            if frames > 0 {
                let rms = sqrt(sumSqs[c] / Double(frames))
                rmsDB[c] = rms > 1e-5 ? max(-96.0, Float(20.0 * log10(rms))) : -96.0
            }
        }

        let snapshot = MeterSnapshot(peakDB: peakDB, rmsDB: rmsDB, clipped: clipped)
        onMeterUpdate?(snapshot)
    }

    // MARK: - Memory Management

    private func allocateRenderBuffers(channels: Int, maxFrames: Int) {
        freeRenderBuffers()

        let ablSize = MemoryLayout<AudioBufferList>.size + max(0, channels - 1) * MemoryLayout<AudioBuffer>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: ablSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        let ablPtr = raw.assumingMemoryBound(to: AudioBufferList.self)
        ablPtr.pointee.mNumberBuffers = UInt32(channels)

        var chBufs: [UnsafeMutablePointer<Float>] = []
        chBufs.reserveCapacity(channels)

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        for i in 0..<channels {
            let ptr = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
            ptr.initialize(repeating: 0, count: maxFrames)
            chBufs.append(ptr)
            buffers[i] = AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize: UInt32(maxFrames * MemoryLayout<Float>.size),
                mData: UnsafeMutableRawPointer(ptr)
            )
        }

        self.renderBufferListRaw = raw
        self.renderChannelBuffers = chBufs
    }

    private func freeRenderBuffers() {
        for ptr in renderChannelBuffers {
            ptr.deallocate()
        }
        renderChannelBuffers.removeAll()
        if let raw = renderBufferListRaw {
            raw.deallocate()
            renderBufferListRaw = nil
        }
    }

    private func cleanupResources() {
        freeRenderBuffers()
        if let buf = callbackInterleaveBuffer {
            buf.deallocate()
            callbackInterleaveBuffer = nil
        }
        if let scratch = drainScratch {
            scratch.deallocate()
            drainScratch = nil
        }
        ringBuffer = nil
        if let act = sleepActivity {
            ProcessInfo.processInfo.endActivity(act)
            sleepActivity = nil
        }
    }
}

private func auhalInputCallback(
    inRefCon: UnsafeMutableRawPointer,
    ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    inTimeStamp: UnsafePointer<AudioTimeStamp>,
    inBusNumber: UInt32,
    inNumberFrames: UInt32,
    ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    let recorder = Unmanaged<AudioRecorder>.fromOpaque(inRefCon).takeUnretainedValue()
    return recorder.handleInputCallback(
        ioActionFlags: ioActionFlags,
        inTimeStamp: inTimeStamp,
        inBusNumber: inBusNumber,
        inNumberFrames: inNumberFrames
    )
}
