import Foundation

public struct SessionSegment: Sendable {
    public let reader: WAVReader
    public let startFrame: Int

    public init(reader: WAVReader, startFrame: Int) {
        self.reader = reader
        self.startFrame = startFrame
    }
}

/// Groups contiguous WAV segments (whose filename timestamps + durations chain within `maxGapSeconds`)
/// into a single continuous virtual audio stream with zero-padded random access.
public final class RecordingSession: @unchecked Sendable {
    public let startTime: TimeInterval
    public let sampleRate: Int
    public private(set) var segments: [SessionSegment] = []
    public private(set) var totalFrames: Int = 0

    public var startDate: Date { Date(timeIntervalSince1970: startTime) }
    public var endTime: TimeInterval { startTime + Double(totalFrames) / Double(sampleRate) }
    public var endDate: Date { Date(timeIntervalSince1970: endTime) }
    public var duration: TimeInterval { Double(totalFrames) / Double(sampleRate) }
    public var name: String { segments.first?.reader.url.lastPathComponent ?? "" }

    public init(startTime: TimeInterval, sampleRate: Int = 48000) {
        self.startTime = startTime
        self.sampleRate = sampleRate
    }

    public func append(_ reader: WAVReader) {
        segments.append(SessionSegment(reader: reader, startFrame: totalFrames))
        totalFrames += reader.frameCount
    }

    /// Reads interleaved stereo Float32 samples `[L0, R0, L1, R1, ...]` for `[start, start + count)`.
    /// Out-of-bounds frames are zero-padded; mono segments are duplicated to L and R.
    public func readStereoInterleaved(start: Int, count: Int) throws -> [Float] {
        guard count > 0 else { return [] }
        var out = [Float](repeating: 0, count: count * 2)
        let reqEnd = start + count

        for seg in segments {
            let segStart = seg.startFrame
            let segEnd = segStart + seg.reader.frameCount
            let a = max(start, segStart)
            let b = min(reqEnd, segEnd)
            if a >= b { continue }

            let framesToRead = b - a
            let samples = try seg.reader.read(start: a - segStart, count: framesToRead)
            let ch = seg.reader.channels
            let actualFrames = samples.count / ch
            let dstBase = a - start

            if ch == 1 {
                for i in 0..<actualFrames {
                    let v = samples[i]
                    let idx = (dstBase + i) * 2
                    out[idx] = v
                    out[idx + 1] = v
                }
            } else if ch == 2 {
                let dstOffset = dstBase * 2
                let copyCount = actualFrames * 2
                out.withUnsafeMutableBufferPointer { dst in
                    samples.withUnsafeBufferPointer { src in
                        dst.baseAddress!.advanced(by: dstOffset)
                            .update(from: src.baseAddress!, count: copyCount)
                    }
                }
            } else {
                for i in 0..<actualFrames {
                    let idx = (dstBase + i) * 2
                    out[idx] = samples[i * ch]
                    out[idx + 1] = samples[i * ch + 1]
                }
            }
        }
        return out
    }

    /// Reads mono Float32 samples (average of L & R) for `[start, start + count)`.
    /// Out-of-bounds frames are zero-padded.
    public func readMono(start: Int, count: Int) throws -> [Float] {
        guard count > 0 else { return [] }
        var out = [Float](repeating: 0, count: count)
        let reqEnd = start + count

        for seg in segments {
            let segStart = seg.startFrame
            let segEnd = segStart + seg.reader.frameCount
            let a = max(start, segStart)
            let b = min(reqEnd, segEnd)
            if a >= b { continue }

            let framesToRead = b - a
            let samples = try seg.reader.read(start: a - segStart, count: framesToRead)
            let ch = seg.reader.channels
            let actualFrames = samples.count / ch
            let dstBase = a - start

            if ch == 1 {
                for i in 0..<actualFrames {
                    out[dstBase + i] = samples[i]
                }
            } else {
                for i in 0..<actualFrames {
                    out[dstBase + i] = 0.5 * (samples[i * ch] + samples[i * ch + 1])
                }
            }
        }
        return out
    }

    /// Computes a 200 fps band-pass (200–4000 Hz) energy envelope directly from the session in streaming chunks.
    /// - Parameters:
    ///   - startHop: first envelope index to compute (hop = sampleRate / fps frames); default = session start.
    ///   - endHop: one past the last envelope index; default = session end. Lets long (all-day) sessions be
    ///     analysed only around the camera timestamp instead of reading every sample.
    public func computeEnvelope(fps: Double = 200.0, startHop: Int = 0, endHop: Int? = nil) throws -> [Double] {
        let hop = Int(round(Double(sampleRate) / fps))
        guard hop > 0, totalFrames >= hop else { return [] }

        let allHops = totalFrames / hop
        let h0 = max(0, min(startHop, allHops))
        let h1 = max(h0, min(endHop ?? allHops, allHops))
        let endFrame = h1 * hop
        var env = [Double]()
        env.reserveCapacity(h1 - h0)

        let filter = DSP.BandpassFilter(sampleRate: Double(sampleRate), lowHz: 200.0, highHz: 4000.0)
        // Process in chunks that are exact multiples of `hop` (~10 seconds per chunk)
        let hopsPerChunk = 2000
        let chunkFrames = hopsPerChunk * hop
        var pos = h0 * hop

        while pos + hop <= endFrame {
            let remainingHops = (endFrame - pos) / hop
            let nHops = min(hopsPerChunk, remainingHops)
            let nFrames = nHops * hop
            let mono = try readMono(start: pos, count: nFrames)
            let filtered = filter.process(mono)

            for h in 0..<nHops {
                let base = h * hop
                var sumSq: Double = 0
                for j in 0..<hop {
                    let v = Double(filtered[base + j])
                    sumSq += v * v
                }
                env.append(sumSq / Double(hop))
            }
            pos += chunkFrames
        }
        return env
    }

    /// Parses local timestamp `yyyyMMdd_HHmmss` from a recording filename.
    public static func parseRecordingTime(from filename: String, timeZone: TimeZone = .current) -> Date? {
        guard let regex = try? NSRegularExpression(pattern: #"(\d{8})_(\d{6})"#) else { return nil }
        let range = NSRange(filename.startIndex..<filename.endIndex, in: filename)
        guard let match = regex.firstMatch(in: filename, range: range),
              let r1 = Range(match.range(at: 1), in: filename),
              let r2 = Range(match.range(at: 2), in: filename) else {
            return nil
        }
        let stamp = String(filename[r1]) + String(filename[r2])
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = timeZone
        df.dateFormat = "yyyyMMddHHmmss"
        return df.date(from: stamp)
    }

    /// Scans one or more directories for WAV recordings and groups contiguous files into sessions.
    public static func loadSessions(
        from audioDirs: [URL],
        expectedSampleRate: Int = 48000,
        maxGapSeconds: Double = 3.0,
        timeZone: TimeZone = .current,
        onLog: ((String) -> Void)? = nil
    ) -> [RecordingSession] {
        let fm = FileManager.default
        var seenPaths = Set<String>()
        var wavURLs: [URL] = []

        for dir in audioDirs {
            guard let entries = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for url in entries {
                guard url.pathExtension.lowercased() == "wav" else { continue }
                let std = url.standardizedFileURL.path
                if seenPaths.insert(std).inserted {
                    wavURLs.append(url)
                }
            }
        }
        wavURLs.sort { $0.lastPathComponent < $1.lastPathComponent }

        var items: [(TimeInterval, WAVReader)] = []
        for url in wavURLs {
            guard let date = parseRecordingTime(from: url.lastPathComponent, timeZone: timeZone) else {
                onLog?("Skipping WAV (no timestamp in filename): \(url.lastPathComponent)")
                continue
            }
            do {
                let reader = try WAVReader(url: url)
                if reader.sampleRate != expectedSampleRate {
                    onLog?("Skipping WAV (sample rate \(reader.sampleRate), expected \(expectedSampleRate)): \(url.lastPathComponent)")
                    continue
                }
                items.append((date.timeIntervalSince1970, reader))
            } catch {
                onLog?("Skipping WAV (cannot open): \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }

        return groupRecordings(items, expectedSampleRate: expectedSampleRate, maxGapSeconds: maxGapSeconds)
    }

    /// Groups pre-parsed `(startTime, WAVReader)` pairs into contiguous sessions.
    public static func groupRecordings(
        _ items: [(TimeInterval, WAVReader)],
        expectedSampleRate: Int = 48000,
        maxGapSeconds: Double = 3.0
    ) -> [RecordingSession] {
        let sorted = items.sorted { $0.0 < $1.0 }
        var sessions: [RecordingSession] = []
        for (t, reader) in sorted {
            if let last = sessions.last, abs(t - last.endTime) <= maxGapSeconds {
                last.append(reader)
            } else {
                let s = RecordingSession(startTime: t, sampleRate: expectedSampleRate)
                s.append(reader)
                sessions.append(s)
            }
        }
        return sessions
    }
}
