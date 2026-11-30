import Foundation

public enum WAVError: Error, LocalizedError {
    case cannotOpen(URL, Int32)
    case invalidHeader(URL, String)
    case unsupportedFormat(URL, bitsPerSample: Int, formatTag: UInt16)
    case readFailed(URL, Int32)

    public var errorDescription: String? {
        switch self {
        case .cannotOpen(let url, let code):
            return "Cannot open WAV \(url.lastPathComponent): \(String(cString: strerror(code)))"
        case .invalidHeader(let url, let reason):
            return "Invalid WAV header in \(url.lastPathComponent): \(reason)"
        case .unsupportedFormat(let url, let bits, let tag):
            return "Unsupported WAV format in \(url.lastPathComponent): \(bits)-bit, tag=\(tag)"
        case .readFailed(let url, let code):
            return "Failed reading WAV \(url.lastPathComponent): \(String(cString: strerror(code)))"
        }
    }
}

/// Thread-safe random-access WAV reader supporting RIFF/RF64, 16/24/32-int and 32-float,
/// mono/stereo/multi-channel, and tolerant of unfinished/truncated headers.
public final class WAVReader: @unchecked Sendable {
    public let url: URL
    public let formatTag: UInt16
    public let channels: Int
    public let sampleRate: Int
    public let blockAlign: Int
    public let bitsPerSample: Int
    public let dataOffset: Int64
    public let frameCount: Int

    public var duration: Double {
        sampleRate > 0 ? Double(frameCount) / Double(sampleRate) : 0
    }

    private let fd: Int32

    public init(url: URL) throws {
        self.url = url
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else {
            throw WAVError.cannotOpen(url, errno)
        }
        self.fd = fd

        var closed = false
        func fail(_ error: Error) throws -> Never {
            if !closed {
                close(fd)
                closed = true
            }
            throw error
        }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            try fail(WAVError.readFailed(url, errno))
        }
        let fileSize = Int64(st.st_size)
        guard fileSize >= 12 else {
            try fail(WAVError.invalidHeader(url, "File too small"))
        }

        func readExact(offset: Int64, length: Int) -> Data? {
            guard length >= 0, offset >= 0, offset + Int64(length) <= fileSize else { return nil }
            var data = Data(count: length)
            var totalRead = 0
            let ok = data.withUnsafeMutableBytes { rawBuf -> Bool in
                guard let base = rawBuf.baseAddress else { return false }
                while totalRead < length {
                    let n = pread(fd, base.advanced(by: totalRead), length - totalRead, offset + Int64(totalRead))
                    if n <= 0 { return false }
                    totalRead += n
                }
                return true
            }
            return ok ? data : nil
        }

        guard let header = readExact(offset: 0, length: 12) else {
            try fail(WAVError.invalidHeader(url, "Cannot read RIFF header"))
        }

        let riffID = String(data: header[0..<4], encoding: .ascii)
        let waveID = String(data: header[8..<12], encoding: .ascii)
        guard (riffID == "RIFF" || riffID == "RF64"), waveID == "WAVE" else {
            try fail(WAVError.invalidHeader(url, "Not a RIFF/RF64 WAVE file"))
        }

        var parsedFmt: (tag: UInt16, channels: Int, sampleRate: Int, blockAlign: Int, bits: Int)?
        var ds64DataSize: UInt64?
        var parsedDataOffset: Int64?
        var parsedDataSize: UInt64 = 0

        var cursor: Int64 = 12
        while cursor + 8 <= fileSize {
            guard let chunkHdr = readExact(offset: cursor, length: 8) else { break }
            cursor += 8
            let cid = String(data: chunkHdr[0..<4], encoding: .ascii) ?? ""
            let csz = Int64(Self.readUInt32LE(chunkHdr, at: 4))
            let paddedSize = csz + (csz & 1)

            if cid == "ds64" {
                guard csz >= 16, let body = readExact(offset: cursor, length: Int(min(csz, 64))) else {
                    try fail(WAVError.invalidHeader(url, "Truncated ds64 chunk"))
                }
                ds64DataSize = Self.readUInt64LE(body, at: 8)
                cursor += paddedSize
            } else if cid == "fmt " {
                guard csz >= 16, let body = readExact(offset: cursor, length: Int(min(csz, 128))) else {
                    try fail(WAVError.invalidHeader(url, "Truncated fmt chunk"))
                }
                var tag = Self.readUInt16LE(body, at: 0)
                let nch = Int(Self.readUInt16LE(body, at: 2))
                let sr = Int(Self.readUInt32LE(body, at: 4))
                let block = Int(Self.readUInt16LE(body, at: 12))
                let bits = Int(Self.readUInt16LE(body, at: 14))
                if tag == 0xFFFE && csz >= 26 && body.count >= 26 {
                    tag = Self.readUInt16LE(body, at: 24)
                }
                parsedFmt = (tag, nch, sr, block, bits)
                cursor += paddedSize
            } else if cid == "data" {
                parsedDataOffset = cursor
                parsedDataSize = UInt64(csz)
                break
            } else {
                cursor += paddedSize
            }
        }

        guard let fmt = parsedFmt, let dataOff = parsedDataOffset else {
            try fail(WAVError.invalidHeader(url, "Missing fmt or data chunk"))
        }
        guard fmt.channels > 0, fmt.blockAlign > 0, fmt.sampleRate > 0 else {
            try fail(WAVError.invalidHeader(url, "Invalid format parameters"))
        }
        let validFormat = (fmt.bits == 16 && fmt.tag == 1)
            || (fmt.bits == 24 && fmt.tag == 1)
            || (fmt.bits == 32 && (fmt.tag == 1 || fmt.tag == 3))
        guard validFormat else {
            try fail(WAVError.unsupportedFormat(url, bitsPerSample: fmt.bits, formatTag: fmt.tag))
        }

        let avail = UInt64(max(0, fileSize - dataOff))
        var effectiveDataSize = parsedDataSize
        if riffID == "RF64", let ds64 = ds64DataSize, ds64 > 0 {
            effectiveDataSize = ds64
        }
        if effectiveDataSize == 0 || effectiveDataSize == 0xFFFFFFFF || effectiveDataSize > avail {
            effectiveDataSize = avail
        }

        self.formatTag = fmt.tag
        self.channels = fmt.channels
        self.sampleRate = fmt.sampleRate
        self.blockAlign = fmt.blockAlign
        self.bitsPerSample = fmt.bits
        self.dataOffset = dataOff
        self.frameCount = Int(effectiveDataSize / UInt64(fmt.blockAlign))
    }

    deinit {
        close(fd)
    }

    /// Reads interleaved Float32 samples for frame range `[start, start + count)`.
    /// Clamps to `[0, frameCount)` and returns `actualFrames * channels` floats.
    public func read(start: Int, count: Int) throws -> [Float] {
        guard count > 0, frameCount > 0 else { return [] }
        let clampedStart = max(0, start)
        let clampedEnd = min(frameCount, start + count)
        guard clampedEnd > clampedStart else { return [] }

        let actualFrames = clampedEnd - clampedStart
        let byteCount = actualFrames * blockAlign
        let fileOffset = dataOffset + Int64(clampedStart) * Int64(blockAlign)

        var raw = [UInt8](repeating: 0, count: byteCount)
        var totalRead = 0
        try raw.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress else { return }
            while totalRead < byteCount {
                let n = pread(fd, base.advanced(by: totalRead), byteCount - totalRead, fileOffset + Int64(totalRead))
                if n < 0 {
                    throw WAVError.readFailed(url, errno)
                }
                if n == 0 {
                    break
                }
                totalRead += n
            }
        }

        let readFrames = totalRead / blockAlign
        let sampleCount = readFrames * channels
        guard sampleCount > 0 else { return [] }

        var out = [Float](repeating: 0, count: sampleCount)
        raw.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            switch (bitsPerSample, formatTag) {
            case (16, _):
                let ptr = base.assumingMemoryBound(to: Int16.self)
                let scale: Float = 1.0 / 32768.0
                for i in 0..<sampleCount {
                    out[i] = Float(Int16(littleEndian: ptr[i])) * scale
                }
            case (24, _):
                let ptr = base.assumingMemoryBound(to: UInt8.self)
                let scale: Float = 1.0 / 8388608.0
                for i in 0..<sampleCount {
                    let b0 = Int32(ptr[i * 3])
                    let b1 = Int32(ptr[i * 3 + 1]) << 8
                    let b2 = Int32(ptr[i * 3 + 2]) << 16
                    let signed = ((b0 | b1 | b2) << 8) >> 8
                    out[i] = Float(signed) * scale
                }
            case (32, 3):
                let ptr = base.assumingMemoryBound(to: UInt32.self)
                for i in 0..<sampleCount {
                    out[i] = Float(bitPattern: UInt32(littleEndian: ptr[i]))
                }
            case (32, _):
                let ptr = base.assumingMemoryBound(to: Int32.self)
                let scale: Float = 1.0 / 2147483648.0
                for i in 0..<sampleCount {
                    out[i] = Float(Int32(littleEndian: ptr[i])) * scale
                }
            default:
                break
            }
        }
        return out
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[data.startIndex + offset])
            | (UInt16(data[data.startIndex + offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[data.startIndex + offset])
            | (UInt32(data[data.startIndex + offset + 1]) << 8)
            | (UInt32(data[data.startIndex + offset + 2]) << 16)
            | (UInt32(data[data.startIndex + offset + 3]) << 24)
    }

    private static func readUInt64LE(_ data: Data, at offset: Int) -> UInt64 {
        let lo = UInt64(readUInt32LE(data, at: offset))
        let hi = UInt64(readUInt32LE(data, at: offset + 4))
        return lo | (hi << 32)
    }
}
