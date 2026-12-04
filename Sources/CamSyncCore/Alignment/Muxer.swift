import AVFoundation
import CoreMedia
import Foundation

public enum MuxError: Error, LocalizedError {
    case missingVideoTrack(URL)
    case writerFailed(String)
    case readerFailed(String)
    case sampleBufferFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .missingVideoTrack(let url):
            return "No video track found in \(url.lastPathComponent)"
        case .writerFailed(let msg):
            return "AVAssetWriter failed: \(msg)"
        case .readerFailed(let msg):
            return "AVAssetReader failed: \(msg)"
        case .sampleBufferFailed(let status):
            return "Failed creating CMSampleBuffer (status \(status))"
        }
    }
}

/// Muxes source video (bitstream passthrough), aligned Mac audio (float32 or pcm24 with linear gain),
/// optional camera audio passthrough, timecode track, and metadata into an atomic `.MOV`.
public enum Muxer {

    public static func mux(
        clip: ClipInfo,
        session: RecordingSession,
        offsetSeconds: Double,
        rate: Double,
        gainDB: Double,
        audioFormat: CamSyncSettings.AudioFormat,
        keepCameraAudio: Bool,
        outputURL: URL
    ) async throws {
        let fm = FileManager.default
        let outDir = outputURL.deletingLastPathComponent()
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)

        let stem = outputURL.deletingPathExtension().lastPathComponent
        let partialURL = outDir.appendingPathComponent(".\(stem).partial.mov")
        try? fm.removeItem(at: partialURL)

        let asset = AVURLAsset(url: clip.url)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else {
            throw MuxError.missingVideoTrack(clip.url)
        }
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        let tcTracks = (try? await asset.loadTracks(withMediaType: .timecode)) ?? []

        let videoFormatDescs = try await videoTrack.load(.formatDescriptions)
        let videoTransform = try await videoTrack.load(.preferredTransform)
        let videoTimeScale = try await videoTrack.load(.naturalTimeScale)
        let videoNominalFPS = try await videoTrack.load(.nominalFrameRate)
        let assetDuration = try await asset.load(.duration)

        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: partialURL, fileType: .mov)

        // Copy container creation date metadata
        var containerMeta: [AVMetadataItem] = []
        if let date = clip.creationDate {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime]
            let item = AVMutableMetadataItem()
            item.keySpace = .quickTimeMetadata
            item.key = AVMetadataKey.quickTimeMetadataKeyCreationDate as NSString
            item.value = iso.string(from: date) as NSString
            containerMeta.append(item)
        }
        writer.metadata = containerMeta

        // 1. Video track (passthrough)
        let videoReaderOut = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
        videoReaderOut.alwaysCopiesSampleData = false
        guard reader.canAdd(videoReaderOut) else {
            throw MuxError.readerFailed("Cannot add video reader output")
        }
        reader.add(videoReaderOut)

        let videoWriterIn = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: nil,
            sourceFormatHint: videoFormatDescs.first
        )
        videoWriterIn.expectsMediaDataInRealTime = false
        videoWriterIn.transform = videoTransform
        if videoTimeScale > 0 {
            videoWriterIn.mediaTimeScale = videoTimeScale
        }
        guard writer.canAdd(videoWriterIn) else {
            throw MuxError.writerFailed("Cannot add video writer input")
        }
        writer.add(videoWriterIn)

        // 2. Audio track 1: Mac recording (LPCM float32 or pcm24, unclipped for float32)
        let sr = Double(session.sampleRate)
        let macFormatDesc = try makePCMFormatDescription(sampleRate: sr, channels: 2, format: audioFormat)
        let macAudioIn = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: nil,
            sourceFormatHint: macFormatDesc
        )
        macAudioIn.expectsMediaDataInRealTime = false
        macAudioIn.marksOutputTrackAsEnabled = true
        macAudioIn.metadata = [makeTrackTitleMetadata("Mac")]
        guard writer.canAdd(macAudioIn) else {
            throw MuxError.writerFailed("Cannot add Mac audio writer input")
        }
        writer.add(macAudioIn)

        // 3. Audio track 2: Camera scratch audio passthrough (optional)
        var camAudioReaderOut: AVAssetReaderTrackOutput?
        var camAudioWriterIn: AVAssetWriterInput?
        if keepCameraAudio, let camTrack = audioTracks.first {
            let camDescs = try await camTrack.load(.formatDescriptions)
            let rOut = AVAssetReaderTrackOutput(track: camTrack, outputSettings: nil)
            rOut.alwaysCopiesSampleData = false
            if reader.canAdd(rOut) {
                let wIn = AVAssetWriterInput(
                    mediaType: .audio,
                    outputSettings: nil,
                    sourceFormatHint: camDescs.first
                )
                wIn.expectsMediaDataInRealTime = false
                wIn.marksOutputTrackAsEnabled = false
                wIn.metadata = [makeTrackTitleMetadata("Camera")]
                if writer.canAdd(wIn) {
                    reader.add(rOut)
                    writer.add(wIn)
                    camAudioReaderOut = rOut
                    camAudioWriterIn = wIn
                }
            }
        }

        // 4. Timecode track (passthrough if source has one; otherwise synthesize if timecodeString is known)
        var tcReaderOut: AVAssetReaderTrackOutput?
        var tcWriterIn: AVAssetWriterInput?
        var syntheticTCBuffer: CMSampleBuffer?

        if let tcTrack = tcTracks.first {
            let tcDescs = try await tcTrack.load(.formatDescriptions)
            let rOut = AVAssetReaderTrackOutput(track: tcTrack, outputSettings: nil)
            rOut.alwaysCopiesSampleData = false
            if reader.canAdd(rOut) {
                let wIn = AVAssetWriterInput(
                    mediaType: .timecode,
                    outputSettings: nil,
                    sourceFormatHint: tcDescs.first
                )
                wIn.expectsMediaDataInRealTime = false
                if writer.canAdd(wIn) {
                    reader.add(rOut)
                    writer.add(wIn)
                    if videoWriterIn.canAddTrackAssociation(withTrackOf: wIn, type: AVAssetTrack.AssociationType.timecode.rawValue) {
                        videoWriterIn.addTrackAssociation(withTrackOf: wIn, type: AVAssetTrack.AssociationType.timecode.rawValue)
                    }
                    tcReaderOut = rOut
                    tcWriterIn = wIn
                }
            }
        } else if let tcStr = clip.timecodeString,
                  let (tcDesc, tcSample) = makeSyntheticTimecode(
                    tcString: tcStr,
                    nominalFPS: videoNominalFPS,
                    duration: assetDuration
                  ) {
            let wIn = AVAssetWriterInput(
                mediaType: .timecode,
                outputSettings: nil,
                sourceFormatHint: tcDesc
            )
            wIn.expectsMediaDataInRealTime = false
            if writer.canAdd(wIn) {
                writer.add(wIn)
                if videoWriterIn.canAddTrackAssociation(withTrackOf: wIn, type: AVAssetTrack.AssociationType.timecode.rawValue) {
                    videoWriterIn.addTrackAssociation(withTrackOf: wIn, type: AVAssetTrack.AssociationType.timecode.rawValue)
                }
                tcWriterIn = wIn
                syntheticTCBuffer = tcSample
            }
        }

        guard writer.startWriting() else {
            throw MuxError.writerFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        guard reader.startReading() else {
            writer.cancelWriting()
            try? fm.removeItem(at: partialURL)
            throw MuxError.readerFailed(reader.error?.localizedDescription ?? "startReading failed")
        }

        // Write all tracks concurrently on dedicated serial queues to avoid AVAssetWriter deadlocks
        let totalAudioFrames = Int(round(clip.duration * sr))
        let linearGain: Float = abs(gainDB) >= 0.05 ? Float(pow(10.0, gainDB / 20.0)) : 1.0

        final class SharedErrorBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _error: Error?
            func set(_ err: Error) {
                lock.lock()
                if _error == nil { _error = err }
                lock.unlock()
            }
            var error: Error? {
                lock.lock()
                defer { lock.unlock() }
                return _error
            }
        }
        struct UncheckedBox<T>: @unchecked Sendable {
            let value: T
        }
        let errorBox = SharedErrorBox()
        let vInBox = UncheckedBox(value: videoWriterIn)
        let vOutBox = UncheckedBox(value: videoReaderOut)
        let mInBox = UncheckedBox(value: macAudioIn)
        let cInBox = camAudioWriterIn.map { UncheckedBox(value: $0) }
        let cOutBox = camAudioReaderOut.map { UncheckedBox(value: $0) }
        let tInBox = tcWriterIn.map { UncheckedBox(value: $0) }
        let tOutBox = tcReaderOut.map { UncheckedBox(value: $0) }
        let synthTCBox = syntheticTCBuffer.map { UncheckedBox(value: $0) }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let group = DispatchGroup()

            // Video pump
            group.enter()
            let videoQueue = DispatchQueue(label: "camsync.mux.video")
            vInBox.value.requestMediaDataWhenReady(on: videoQueue) {
                while vInBox.value.isReadyForMoreMediaData {
                    if let sample = vOutBox.value.copyNextSampleBuffer() {
                        if !vInBox.value.append(sample) {
                            vInBox.value.markAsFinished()
                            group.leave()
                            return
                        }
                    } else {
                        vInBox.value.markAsFinished()
                        group.leave()
                        return
                    }
                }
            }

            // Mac audio pump (streaming 2-second chunks with 5 ms crossfade)
            group.enter()
            let macQueue = DispatchQueue(label: "camsync.mux.macAudio")
            let chunkSize = 2 * session.sampleRate
            let xf = 240
            let aSamples = offsetSeconds * sr
            var fadeIn = [Float](repeating: 0, count: xf)
            var fadeOut = [Float](repeating: 0, count: xf)
            for i in 0..<xf {
                let t = Float(i) / Float(max(1, xf - 1))
                fadeIn[i] = t
                fadeOut[i] = 1.0 - t
            }
            var currentFrame = 0
            var prevTail: [Float]? = nil
            var macFinished = false

            mInBox.value.requestMediaDataWhenReady(on: macQueue) {
                if macFinished { return }
                while mInBox.value.isReadyForMoreMediaData {
                    if currentFrame >= totalAudioFrames {
                        mInBox.value.markAsFinished()
                        macFinished = true
                        group.leave()
                        return
                    }
                    let n = min(chunkSize, totalAudioFrames - currentFrame)
                    let s0 = Int((aSamples + rate * Double(currentFrame)).rounded())
                    do {
                        var seg = try session.readStereoInterleaved(start: s0, count: n + xf)
                        if let tail = prevTail, xf > 0 {
                            let blend = min(xf, n)
                            for i in 0..<blend {
                                let fi = fadeIn[i]
                                let fo = fadeOut[i]
                                let idx = i * 2
                                seg[idx] = seg[idx] * fi + tail[idx] * fo
                                seg[idx + 1] = seg[idx + 1] * fi + tail[idx + 1] * fo
                            }
                        }
                        prevTail = Array(seg[(n * 2)..<((n + xf) * 2)])
                        var block = Array(seg[0..<(n * 2)])
                        if linearGain != 1.0 {
                            for i in 0..<block.count {
                                block[i] *= linearGain
                            }
                        }
                        let sampleBuf = try Self.makePCMSampleBuffer(
                            stereoFloat: block,
                            frameCount: n,
                            sampleOffset: currentFrame,
                            sampleRate: session.sampleRate,
                            format: audioFormat,
                            formatDesc: macFormatDesc
                        )
                        if !mInBox.value.append(sampleBuf) {
                            mInBox.value.markAsFinished()
                            macFinished = true
                            group.leave()
                            return
                        }
                        currentFrame += n
                    } catch {
                        errorBox.set(error)
                        mInBox.value.markAsFinished()
                        macFinished = true
                        group.leave()
                        return
                    }
                }
            }

            // Camera audio pump (optional)
            if let camOut = cOutBox, let camIn = cInBox {
                group.enter()
                let camQueue = DispatchQueue(label: "camsync.mux.camAudio")
                camIn.value.requestMediaDataWhenReady(on: camQueue) {
                    while camIn.value.isReadyForMoreMediaData {
                        if let sample = camOut.value.copyNextSampleBuffer() {
                            if !camIn.value.append(sample) {
                                camIn.value.markAsFinished()
                                group.leave()
                                return
                            }
                        } else {
                            camIn.value.markAsFinished()
                            group.leave()
                            return
                        }
                    }
                }
            }

            // Timecode pump (optional)
            if let tcIn = tInBox {
                group.enter()
                let tcQueue = DispatchQueue(label: "camsync.mux.timecode")
                if let tcOut = tOutBox {
                    tcIn.value.requestMediaDataWhenReady(on: tcQueue) {
                        while tcIn.value.isReadyForMoreMediaData {
                            if let sample = tcOut.value.copyNextSampleBuffer() {
                                if !tcIn.value.append(sample) {
                                    tcIn.value.markAsFinished()
                                    group.leave()
                                    return
                                }
                            } else {
                                tcIn.value.markAsFinished()
                                group.leave()
                                return
                            }
                        }
                    }
                } else if let synthBuf = synthTCBox {
                    var sent = false
                    tcIn.value.requestMediaDataWhenReady(on: tcQueue) {
                        if !sent && tcIn.value.isReadyForMoreMediaData {
                            sent = true
                            _ = tcIn.value.append(synthBuf.value)
                            tcIn.value.markAsFinished()
                            group.leave()
                        }
                    }
                } else {
                    tcIn.value.markAsFinished()
                    group.leave()
                }
            }

            group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                continuation.resume()
            }
        }

        if let err = errorBox.error {
            reader.cancelReading()
            writer.cancelWriting()
            try? fm.removeItem(at: partialURL)
            throw err
        }

        if reader.status == .failed {
            writer.cancelWriting()
            try? fm.removeItem(at: partialURL)
            throw MuxError.readerFailed(reader.error?.localizedDescription ?? "Reader failed")
        }

        await writer.finishWriting()
        if writer.status != .completed {
            let msg = writer.error?.localizedDescription ?? "Writer status \(writer.status.rawValue)"
            try? fm.removeItem(at: partialURL)
            throw MuxError.writerFailed(msg)
        }

        // Keep the camera's shooting metadata (S-Log / colour space / embedded LUT) for players & NLEs.
        _ = try? SonyMetadata.appendNRTMeta(from: clip.url, to: partialURL)

        // Atomic move to final destination
        if fm.fileExists(atPath: outputURL.path) {
            try fm.removeItem(at: outputURL)
        }
        try fm.moveItem(at: partialURL, to: outputURL)

        // Copy source modification date (resolve symlinks so we get the real file's mtime)
        let resolvedSrcPath = clip.url.resolvingSymlinksInPath().path
        if let attrs = try? fm.attributesOfItem(atPath: resolvedSrcPath),
           let mtime = attrs[.modificationDate] as? Date {
            try? fm.setAttributes([.modificationDate: mtime], ofItemAtPath: outputURL.path)
        }
    }

    // MARK: - Helpers

    private static func makeTrackTitleMetadata(_ title: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.keySpace = .quickTimeUserData
        item.key = AVMetadataKey.quickTimeUserDataKeyTrackName as NSString
        item.value = title as NSString
        return item
    }

    private static func makePCMFormatDescription(
        sampleRate: Double,
        channels: UInt32,
        format: CamSyncSettings.AudioFormat
    ) throws -> CMAudioFormatDescription {
        var asbd = AudioStreamBasicDescription()
        asbd.mSampleRate = sampleRate
        asbd.mFormatID = kAudioFormatLinearPCM
        asbd.mChannelsPerFrame = channels
        asbd.mFramesPerPacket = 1

        switch format {
        case .float32:
            asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
            asbd.mBitsPerChannel = 32
            asbd.mBytesPerFrame = 4 * channels
            asbd.mBytesPerPacket = 4 * channels
        case .pcm24:
            asbd.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
            asbd.mBitsPerChannel = 24
            asbd.mBytesPerFrame = 3 * channels
            asbd.mBytesPerPacket = 3 * channels
        }

        var desc: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &desc
        )
        guard status == noErr, let formatDesc = desc else {
            throw MuxError.sampleBufferFailed(status)
        }
        return formatDesc
    }

    private static func makePCMSampleBuffer(
        stereoFloat: [Float],
        frameCount: Int,
        sampleOffset: Int,
        sampleRate: Int,
        format: CamSyncSettings.AudioFormat,
        formatDesc: CMAudioFormatDescription
    ) throws -> CMSampleBuffer {
        let rawBytes: Data
        switch format {
        case .float32:
            rawBytes = stereoFloat.withUnsafeBytes { Data($0) }
        case .pcm24:
            let sampleCount = frameCount * 2
            var bytes = [UInt8](repeating: 0, count: sampleCount * 3)
            for i in 0..<sampleCount {
                let clamped = max(-1.0, min(1.0, stereoFloat[i]))
                let v = Int32(max(-8388608.0, min(8388607.0, (clamped * 8388607.0).rounded())))
                bytes[i * 3] = UInt8(truncatingIfNeeded: v)
                bytes[i * 3 + 1] = UInt8(truncatingIfNeeded: v >> 8)
                bytes[i * 3 + 2] = UInt8(truncatingIfNeeded: v >> 16)
            }
            rawBytes = Data(bytes)
        }

        var blockBuf: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: rawBytes.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: rawBytes.count,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuf
        )
        guard status == kCMBlockBufferNoErr, let block = blockBuf else {
            throw MuxError.sampleBufferFailed(status)
        }

        status = rawBytes.withUnsafeBytes { src in
            CMBlockBufferReplaceDataBytes(
                with: src.baseAddress!,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: rawBytes.count
            )
        }
        guard status == kCMBlockBufferNoErr else {
            throw MuxError.sampleBufferFailed(status)
        }

        var sampleBuf: CMSampleBuffer?
        let pts = CMTime(value: Int64(sampleOffset), timescale: CMTimeScale(sampleRate))
        status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDesc,
            sampleCount: frameCount,
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuf
        )
        guard status == noErr, let sb = sampleBuf else {
            throw MuxError.sampleBufferFailed(status)
        }
        return sb
    }

    /// Synthesizes a 32-bit QuickTime `tmcd` sample buffer from a `"HH:MM:SS:FF"` or `"HH:MM:SS;FF"` string.
    private static func makeSyntheticTimecode(
        tcString: String,
        nominalFPS: Float,
        duration: CMTime
    ) -> (CMTimeCodeFormatDescription, CMSampleBuffer)? {
        let isDrop = tcString.contains(";")
        let parts = tcString.replacingOccurrences(of: ";", with: ":").split(separator: ":").compactMap { Int($0) }
        guard parts.count == 4 else { return nil }
        let (hh, mm, ss, ff) = (parts[0], parts[1], parts[2], parts[3])

        let fps = nominalFPS > 0 ? Double(nominalFPS) : 30.0
        let quanta = UInt32(max(1, Int(round(fps))))
        let frameDur: CMTime
        if abs(fps - 59.94) < 0.1 {
            frameDur = CMTime(value: 1001, timescale: 60000)
        } else if abs(fps - 29.97) < 0.1 {
            frameDur = CMTime(value: 1001, timescale: 30000)
        } else if abs(fps - 23.976) < 0.1 {
            frameDur = CMTime(value: 1001, timescale: 24000)
        } else {
            frameDur = CMTime(value: 1, timescale: CMTimeScale(quanta))
        }

        var flags: UInt32 = kCMTimeCodeFlag_24HourMax
        if isDrop { flags |= kCMTimeCodeFlag_DropFrame }

        var frameNumber = ((hh * 60 + mm) * 60 + ss) * Int(quanta) + ff
        if isDrop && (quanta == 30 || quanta == 60) {
            let drop = quanta == 60 ? 4 : 2
            let totalMins = hh * 60 + mm
            frameNumber -= drop * (totalMins - totalMins / 10)
        }

        var tcDesc: CMTimeCodeFormatDescription?
        let s1 = CMTimeCodeFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            timeCodeFormatType: kCMTimeCodeFormatType_TimeCode32,
            frameDuration: frameDur,
            frameQuanta: quanta,
            flags: flags,
            extensions: nil,
            formatDescriptionOut: &tcDesc
        )
        guard s1 == noErr, let desc = tcDesc else { return nil }

        var bigEndianFrame = Int32(frameNumber).bigEndian
        var blockBuf: CMBlockBuffer?
        let s2 = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: 4,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: 4,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuf
        )
        guard s2 == kCMBlockBufferNoErr, let block = blockBuf else { return nil }
        _ = withUnsafeBytes(of: &bigEndianFrame) { ptr in
            CMBlockBufferReplaceDataBytes(with: ptr.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: 4)
        }

        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sampleSize = 4
        var sb: CMSampleBuffer?
        let s3 = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: desc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sb
        )
        guard s3 == noErr, let sample = sb else { return nil }
        return (desc, sample)
    }
}
