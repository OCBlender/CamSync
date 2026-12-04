import Foundation
import Darwin

/// Crash-safe 24-bit PCM WAV segment writer.
///
/// Writes standard 44-byte RIFF/WAVE headers and updates RIFF/data chunk sizes via `pwrite`
/// approximately once per second so even a `kill -9` leaves a valid, playable WAV file.
/// Rotates into a new `yyyyMMdd_HHmmss.wav` segment when `segmentSeconds` is reached.
///
/// Segment names after the first one are derived from `first segment start + frames written`
/// rather than the wall clock, so long recordings never accumulate a gap between the
/// sample clock and the filename timestamps (which would split one continuous recording
/// into separate sessions during alignment).
public final class WAVSegmentWriter: @unchecked Sendable {
    public enum WriterError: Error, LocalizedError {
        case cannotCreateDirectory(String)
        case cannotOpenFile(String, Int32)
        case writeFailed(Int32)

        public var errorDescription: String? {
            switch self {
            case .cannotCreateDirectory(let msg): return "Cannot create recording directory: \(msg)"
            case .cannotOpenFile(let path, let err): return "Cannot open WAV file \(path): errno \(err)"
            case .writeFailed(let err): return "WAV write failed: errno \(err)"
            }
        }
    }

    public let outputDirectory: URL
    public let sampleRate: Int
    public let channels: Int
    public let segmentSeconds: TimeInterval
    public let headerUpdateInterval: TimeInterval

    private let bytesPerSample = 3 // 24-bit signed little-endian PCM
    private var blockAlign: Int { channels * bytesPerSample }
    private var segmentMaxFrames: Int64 {
        max(Int64(sampleRate), Int64((segmentSeconds * Double(sampleRate)).rounded()))
    }

    private var fd: Int32 = -1
    private var currentURL: URL?
    private var framesInCurrentSegment: Int64 = 0
    private var dataBytesInCurrentSegment: UInt64 = 0
    private var lastHeaderUpdateTime: CFAbsoluteTime = 0
    private var pcmScratch: [UInt8] = []
    private var createdURLs: [URL] = []
    private var sessionStartDate: Date?
    private var framesSinceSessionStart: Int64 = 0

    public var onSegmentRotated: ((URL) -> Void)?

    public init(
        outputDirectory: URL,
        sampleRate: Int,
        channels: Int,
        segmentSeconds: TimeInterval = 1800,
        headerUpdateInterval: TimeInterval = 1.0
    ) throws {
        self.outputDirectory = outputDirectory
        self.sampleRate = sampleRate
        self.channels = max(1, channels)
        self.segmentSeconds = max(1.0, segmentSeconds)
        self.headerUpdateInterval = max(0.2, headerUpdateInterval)

        do {
            try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        } catch {
            throw WriterError.cannotCreateDirectory(error.localizedDescription)
        }
    }

    deinit {
        _ = finalize()
    }

    /// Appends interleaved float32 samples (`frameCount * channels` floats).
    /// Must be called from a single serial I/O queue.
    public func appendInterleavedFloat(_ samples: UnsafePointer<Float>, frameCount: Int) throws {
        guard frameCount > 0 else { return }

        var offsetFrames = 0
        while offsetFrames < frameCount {
            if fd < 0 {
                try openNextSegment()
            }

            let remainingInSegment = Int(max(0, segmentMaxFrames - framesInCurrentSegment))
            if remainingInSegment == 0 {
                let finishedURL = closeCurrentSegment()
                if let finishedURL {
                    onSegmentRotated?(finishedURL)
                }
                try openNextSegment()
            }

            let framesToWrite = min(frameCount - offsetFrames, Int(segmentMaxFrames - framesInCurrentSegment))
            let sampleCount = framesToWrite * channels
            let byteCount = sampleCount * bytesPerSample

            if pcmScratch.count < byteCount {
                pcmScratch = [UInt8](repeating: 0, count: byteCount)
            }

            let src = samples.advanced(by: offsetFrames * channels)
            pcmScratch.withUnsafeMutableBytes { rawBuf in
                let dst = rawBuf.bindMemory(to: UInt8.self).baseAddress!
                var dstIdx = 0
                for i in 0..<sampleCount {
                    var v = src[i]
                    if v.isNaN { v = 0 }
                    if v > 1.0 { v = 1.0 }
                    else if v < -1.0 { v = -1.0 }
                    // Scale to signed 24-bit integer [-8388607, +8388607]
                    let scaled = Int32((v * 8388607.0).rounded())
                    let bits = UInt32(bitPattern: scaled)
                    dst[dstIdx]     = UInt8(bits & 0xFF)
                    dst[dstIdx + 1] = UInt8((bits >> 8) & 0xFF)
                    dst[dstIdx + 2] = UInt8((bits >> 16) & 0xFF)
                    dstIdx += 3
                }
            }

            try writeAll(fd: fd, buffer: pcmScratch, count: byteCount)
            framesInCurrentSegment += Int64(framesToWrite)
            framesSinceSessionStart += Int64(framesToWrite)
            dataBytesInCurrentSegment += UInt64(byteCount)
            offsetFrames += framesToWrite

            // Periodically patch RIFF/data sizes so kill -9 leaves a valid WAV.
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastHeaderUpdateTime >= headerUpdateInterval {
                patchHeaderSizes()
                lastHeaderUpdateTime = now
            }

            if framesInCurrentSegment >= segmentMaxFrames {
                let finishedURL = closeCurrentSegment()
                if let finishedURL {
                    onSegmentRotated?(finishedURL)
                }
            }
        }
    }

    /// Closes the current segment now (if it has any audio) so it can be uploaded / aligned;
    /// the next appended samples start a new, contiguous segment.
    /// Must be called from the same serial I/O queue as `appendInterleavedFloat`.
    @discardableResult
    public func rotateNow() -> URL? {
        guard fd >= 0, framesInCurrentSegment > 0 else { return nil }
        let finishedURL = closeCurrentSegment()
        if let finishedURL {
            onSegmentRotated?(finishedURL)
        }
        return finishedURL
    }

    /// Finalizes the active segment and returns all segment URLs created during this session.
    @discardableResult
    public func finalize() -> [URL] {
        _ = closeCurrentSegment()
        return createdURLs
    }

    public var currentSegmentURL: URL? { currentURL }
    public var allSegmentURLs: [URL] { createdURLs }

    // MARK: - Segment Management

    private func openNextSegment() throws {
        let url = uniqueSegmentURL()
        let newFD = url.path.withCString { cPath in
            Darwin.open(cPath, O_CREAT | O_RDWR | O_TRUNC, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        }
        guard newFD >= 0 else {
            throw WriterError.cannotOpenFile(url.path, errno)
        }

        let header = makeWAVHeader(dataBytes: 0)
        do {
            try writeAll(fd: newFD, buffer: header, count: header.count)
        } catch {
            Darwin.close(newFD)
            throw error
        }

        self.fd = newFD
        self.currentURL = url
        self.framesInCurrentSegment = 0
        self.dataBytesInCurrentSegment = 0
        self.lastHeaderUpdateTime = CFAbsoluteTimeGetCurrent()
        self.createdURLs.append(url)
    }

    private func closeCurrentSegment() -> URL? {
        guard fd >= 0 else { return nil }
        patchHeaderSizes()
        Darwin.fsync(fd)
        Darwin.close(fd)
        let closedURL = currentURL
        fd = -1
        currentURL = nil
        framesInCurrentSegment = 0
        dataBytesInCurrentSegment = 0
        return closedURL
    }

    private func patchHeaderSizes() {
        guard fd >= 0 else { return }
        let clampedDataBytes = UInt32(min(dataBytesInCurrentSegment, UInt64(UInt32.max - 36)))
        var riffSize = (36 &+ clampedDataBytes).littleEndian
        var dataSize = clampedDataBytes.littleEndian

        withUnsafeBytes(of: &riffSize) { buf in
            _ = Darwin.pwrite(fd, buf.baseAddress!, 4, 4)
        }
        withUnsafeBytes(of: &dataSize) { buf in
            _ = Darwin.pwrite(fd, buf.baseAddress!, 4, 40)
        }
    }

    private func makeWAVHeader(dataBytes: UInt32) -> [UInt8] {
        var header = [UInt8](repeating: 0, count: 44)
        let riffSize = 36 &+ dataBytes
        let byteRate = UInt32(sampleRate * blockAlign)
        let blockAlignU16 = UInt16(blockAlign)
        let channelsU16 = UInt16(channels)
        let bitsPerSampleU16 = UInt16(bytesPerSample * 8)

        func putASCII(_ str: String, at offset: Int) {
            for (i, b) in str.utf8.enumerated() {
                header[offset + i] = b
            }
        }
        func putUInt32(_ val: UInt32, at offset: Int) {
            let le = val.littleEndian
            header[offset]     = UInt8(le & 0xFF)
            header[offset + 1] = UInt8((le >> 8) & 0xFF)
            header[offset + 2] = UInt8((le >> 16) & 0xFF)
            header[offset + 3] = UInt8((le >> 24) & 0xFF)
        }
        func putUInt16(_ val: UInt16, at offset: Int) {
            let le = val.littleEndian
            header[offset]     = UInt8(le & 0xFF)
            header[offset + 1] = UInt8((le >> 8) & 0xFF)
        }

        putASCII("RIFF", at: 0)
        putUInt32(riffSize, at: 4)
        putASCII("WAVE", at: 8)
        putASCII("fmt ", at: 12)
        putUInt32(16, at: 16)                 // PCM fmt chunk size
        putUInt16(1, at: 20)                  // AudioFormat = 1 (PCM)
        putUInt16(channelsU16, at: 22)
        putUInt32(UInt32(sampleRate), at: 24)
        putUInt32(byteRate, at: 28)
        putUInt16(blockAlignU16, at: 32)
        putUInt16(bitsPerSampleU16, at: 34)
        putASCII("data", at: 36)
        putUInt32(dataBytes, at: 40)

        return header
    }

    private func writeAll(fd: Int32, buffer: [UInt8], count: Int) throws {
        try buffer.withUnsafeBytes { rawBuf in
            let base = rawBuf.baseAddress!
            var written = 0
            while written < count {
                let n = Darwin.write(fd, base.advanced(by: written), count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw WriterError.writeFailed(errno)
                }
                written += n
            }
        }
    }

    private func uniqueSegmentURL() -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let start: Date
        if let sessionStartDate {
            start = sessionStartDate.addingTimeInterval(Double(framesSinceSessionStart) / Double(sampleRate))
        } else {
            start = Date()
            sessionStartDate = start
        }
        let baseName = formatter.string(from: start)

        var candidate = outputDirectory.appendingPathComponent("\(baseName).wav")
        var suffix = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = outputDirectory.appendingPathComponent("\(baseName)_\(suffix).wav")
            suffix += 1
        }
        return candidate
    }
}
