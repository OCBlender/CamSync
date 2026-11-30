import Darwin
import Foundation

public enum ClipStatus: Equatable, Sendable {
    case ok
    case okCoarseOnly
    case ng(String)
    case lowConfidence
    case noCameraAudio
    case noMatchingRecording
    case failed(String)

    public var displayString: String {
        switch self {
        case .ok: return "OK"
        case .okCoarseOnly: return "OK(仅粗对齐)"
        case .ng(let hit): return "NG(\(hit))"
        case .lowConfidence: return "低置信度"
        case .noCameraAudio: return "无相机音频"
        case .noMatchingRecording: return "无对应录音"
        case .failed(let msg): return "失败(\(msg))"
        }
    }

    public var isSuccess: Bool {
        switch self {
        case .ok, .okCoarseOnly, .ng: return true
        default: return false
        }
    }
}

public struct ClipResult: Sendable {
    public let name: String
    public let status: ClipStatus
    public let duration: Double
    public let offsetSeconds: Double?
    public let driftPPM: Double
    public let peak: Double?
    public let fine: Double?
    public let lufs: Double?
    public let gainDB: Double?
    public let outputURL: URL?
    public let transcript: String?
    public let seconds: Double

    public init(
        name: String,
        status: ClipStatus,
        duration: Double,
        offsetSeconds: Double?,
        driftPPM: Double,
        peak: Double?,
        fine: Double?,
        lufs: Double?,
        gainDB: Double?,
        outputURL: URL?,
        transcript: String?,
        seconds: Double
    ) {
        self.name = name
        self.status = status
        self.duration = duration
        self.offsetSeconds = offsetSeconds
        self.driftPPM = driftPPM
        self.peak = peak
        self.fine = fine
        self.lufs = lufs
        self.gainDB = gainDB
        self.outputURL = outputURL
        self.transcript = transcript
        self.seconds = seconds
    }
}

public enum AlignmentEvent: Sendable {
    case started(total: Int)
    case clipStarted(index: Int, total: Int, name: String)
    case clipFinished(index: Int, total: Int, result: ClipResult)
    case finished(ok: Int, ng: Int, failed: Int)
    case log(String)
}

/// Orchestrates batch alignment of camera clips against Mac WAV recording sessions.
public final class AlignmentJob: @unchecked Sendable {
    // Algorithm constants (matching Python reference align.py)
    private static let sr: Double = 48000.0
    private static let featSR: Double = 16000.0
    private static let hop: Int = 80
    private static let fps: Double = 200.0
    private static let coarseWin: Double = 120.0
    private static let fineWin: Double = 20.0
    private static let minPeak: Double = 0.20
    private static let minRatio: Double = 1.30
    private static let minFine: Double = 0.10
    private static let maxDrift: Double = 300e-6

    private static let videoExtensions: Set<String> = ["mp4", "mov", "mxf"]
    private static let ignoreDirs: Set<String> = ["@eaDir", "#recycle", "@tmp", "_synced", "_audio"]

    public let settings: CamSyncSettings
    public let audioDirs: [URL]
    public let ngDetector: NGDetecting?

    private let cancelLock = NSLock()
    private var _isCancelled = false

    public init(
        settings: CamSyncSettings,
        audioDirs: [URL]? = nil,
        ngDetector: NGDetecting? = SpeechNGDetector()
    ) {
        self.settings = settings
        if let audioDirs, !audioDirs.isEmpty {
            self.audioDirs = audioDirs
        } else {
            self.audioDirs = [URL(fileURLWithPath: settings.localRecordingDir)]
        }
        self.ngDetector = ngDetector
    }

    public func cancel() {
        cancelLock.lock()
        _isCancelled = true
        cancelLock.unlock()
    }

    private var isCancelled: Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return _isCancelled
    }

    public func run(
        only: String? = nil,
        force: Bool = false,
        dryRun: Bool = false,
        onEvent: @escaping @Sendable (AlignmentEvent) -> Void
    ) async throws -> [ClipResult] {
        let fm = FileManager.default
        let cameraDir = URL(fileURLWithPath: settings.cameraDir)
        let outDir = URL(fileURLWithPath: settings.outputDir)
        let ngDir = outDir.appendingPathComponent(settings.ngFolderName, isDirectory: true)

        let sessions = RecordingSession.loadSessions(
            from: audioDirs,
            expectedSampleRate: settings.sampleRate
        ) { msg in
            onEvent(.log(msg))
        }

        if sessions.isEmpty {
            onEvent(.log("No valid WAV recording sessions found."))
            onEvent(.finished(ok: 0, ng: 0, failed: 0))
            return []
        }

        // Discover video clips
        guard let dirEntries = try? fm.contentsOfDirectory(
            at: cameraDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            onEvent(.log("Cannot read camera directory: \(cameraDir.path)"))
            onEvent(.finished(ok: 0, ng: 0, failed: 0))
            return []
        }

        let videoURLs = dirEntries
            .filter { url in
                let name = url.lastPathComponent
                if name.hasPrefix(".") || Self.ignoreDirs.contains(name) || name == settings.ngFolderName {
                    return false
                }
                guard Self.videoExtensions.contains(url.pathExtension.lowercased()) else { return false }
                let resolved = url.resolvingSymlinksInPath()
                let isFile = (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
                guard isFile else { return false }
                if let only, !Self.matchesGlob(name: name, pattern: only) {
                    return false
                }
                return true
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var clips: [ClipInfo] = []
        for url in videoURLs {
            if isCancelled { break }
            do {
                let info = try await ClipInfo.probe(url: url)
                clips.append(info)
            } catch {
                onEvent(.log("Skipping (probe failed): \(url.lastPathComponent): \(error.localizedDescription)"))
            }
        }

        let windowSec = settings.windowMinutes * 60.0
        var todo: [(clip: ClipInfo, cands: [RecordingSession], outURL: URL, outNGURL: URL)] = []
        var skippedNoRec = 0
        var skippedDone = 0

        for clip in clips {
            let cands: [RecordingSession]
            if let camDate = clip.creationDate {
                let camT = camDate.timeIntervalSince1970
                cands = sessions.filter { camT >= $0.startTime - windowSec && camT <= $0.endTime + windowSec }
            } else {
                cands = []
            }

            if cands.isEmpty {
                skippedNoRec += 1
                continue
            }

            let stem = clip.url.deletingPathExtension().lastPathComponent + ".MOV"
            let outURL = outDir.appendingPathComponent(stem)
            let outNGURL = ngDir.appendingPathComponent(stem)

            if (fm.fileExists(atPath: outURL.path) || fm.fileExists(atPath: outNGURL.path)) && !force && !dryRun {
                skippedDone += 1
                continue
            }

            todo.append((clip, cands, outURL, outNGURL))
        }

        if todo.isEmpty {
            onEvent(.log("Nothing to process (scanned \(clips.count), skipped already-done \(skippedDone), no matching recording \(skippedNoRec))."))
            onEvent(.finished(ok: 0, ng: 0, failed: 0))
            return []
        }

        onEvent(.log("== Processing \(todo.count) clip(s) (scanned \(clips.count), skipped done \(skippedDone), no recording \(skippedNoRec))"))
        onEvent(.started(total: todo.count))

        if !dryRun {
            try fm.createDirectory(at: outDir, withIntermediateDirectories: true)
        }

        // Cache session onset curves in memory for this batch
        var sessionOnsets: [ObjectIdentifier: [Double]] = [:]

        var results: [ClipResult] = []
        var csvRows: [CSVRow] = []

        for (idx, item) in todo.enumerated() {
            if isCancelled {
                onEvent(.log("Alignment cancelled."))
                break
            }

            let clip = item.clip
            onEvent(.clipStarted(index: idx + 1, total: todo.count, name: clip.name))
            let t0 = Date()

            var status: ClipStatus = .failed("Unknown")
            var offsetSec: Double? = nil
            var driftPPM: Double = 0.0
            var peakVal: Double? = nil
            var ratioVal: Double? = nil
            var fineVal: Double? = nil
            var lufsVal: Double? = nil
            var gainVal: Double? = nil
            var finalOutURL: URL? = nil
            var transcript: String? = nil
            var matchedSession: RecordingSession? = nil
            var errorMsg: String? = nil

            do {
                if !clip.hasAudio {
                    status = .noCameraAudio
                } else {
                    let alignRes = try await alignClip(
                        clip: clip,
                        candidates: item.cands,
                        sessionOnsets: &sessionOnsets
                    )
                    matchedSession = alignRes.session
                    offsetSec = alignRes.offsetA
                    driftPPM = alignRes.driftPPM
                    peakVal = alignRes.peak
                    ratioVal = alignRes.ratio
                    fineVal = alignRes.fine
                    status = alignRes.status

                    if status.isSuccess && !dryRun {
                        let sess = alignRes.session
                        let totalFrames = Int(round(clip.duration * Double(sess.sampleRate)))

                        // Loudness measurement (streaming, no temp WAV)
                        var gainDB = 0.0
                        if let target = settings.targetLUFS, target < 0 {
                            let meter = LoudnessMeter(sampleRate: Double(sess.sampleRate), channels: 2)
                            try AudioRenderer.forEachChunk(
                                session: sess,
                                offsetSeconds: alignRes.offsetA,
                                rate: alignRes.rateB,
                                totalFrames: totalFrames
                            ) { _, block in
                                meter.process(interleaved: block)
                            }
                            if let measured = meter.integratedLUFS(), measured > -60.0 {
                                lufsVal = measured
                                gainDB = max(-12.0, min(settings.maxGainDB, target - measured))
                                gainVal = gainDB
                            }
                        }

                        // NG detection on aligned Mac audio tail
                        var destURL = item.outURL
                        if settings.ngEnabled, let detector = ngDetector {
                            let tailAudio = try AudioRenderer.renderMonoTail(
                                session: sess,
                                offsetSeconds: alignRes.offsetA,
                                rate: alignRes.rateB,
                                clipDuration: clip.duration,
                                tailSeconds: settings.ngTailSeconds
                            )
                            let ngRes = try await detector.detect(
                                audio: tailAudio,
                                sampleRate: Double(sess.sampleRate),
                                phrases: settings.ngPhrases,
                                locale: settings.ngLocale
                            )
                            if !ngRes.transcript.isEmpty {
                                transcript = ngRes.transcript
                            }
                            if let hit = ngRes.hit {
                                destURL = item.outNGURL
                                status = .ng(hit)
                            }
                        }

                        try await Muxer.mux(
                            clip: clip,
                            session: sess,
                            offsetSeconds: alignRes.offsetA,
                            rate: alignRes.rateB,
                            gainDB: gainDB,
                            audioFormat: settings.audioFormat,
                            keepCameraAudio: settings.keepCameraAudio,
                            outputURL: destURL
                        )
                        finalOutURL = destURL
                    }
                }
            } catch {
                status = .failed(error.localizedDescription)
                errorMsg = String(error.localizedDescription.prefix(300))
            }

            let elapsed = Date().timeIntervalSince(t0)
            let result = ClipResult(
                name: clip.name,
                status: status,
                duration: clip.duration,
                offsetSeconds: offsetSec,
                driftPPM: driftPPM,
                peak: peakVal,
                fine: fineVal,
                lufs: lufsVal,
                gainDB: gainVal,
                outputURL: finalOutURL,
                transcript: transcript,
                seconds: elapsed
            )
            results.append(result)
            onEvent(.clipFinished(index: idx + 1, total: todo.count, result: result))

            let macTimeStr: String
            let camClockErrStr: String
            if let sess = matchedSession, let off = offsetSec {
                let macT = sess.startTime + off
                macTimeStr = Self.formatTimeHMS(macT)
                if let camDate = clip.creationDate {
                    camClockErrStr = String(format: "%+.1f", camDate.timeIntervalSince1970 - macT)
                } else {
                    camClockErrStr = ""
                }
            } else {
                macTimeStr = ""
                camClockErrStr = ""
            }

            csvRows.append(CSVRow(
                clip: clip.name,
                status: status.displayString,
                duration: String(format: "%.2f", clip.duration),
                session: matchedSession?.name ?? "",
                offsetS: offsetSec.map { String(format: "%.5f", $0) } ?? "",
                macTime: macTimeStr,
                camClockErr: camClockErrStr,
                peak: peakVal.map { String(format: "%.3f", $0) } ?? "",
                ratio: ratioVal.map { String(format: "%.2f", $0) } ?? "",
                fine: fineVal.map { String(format: "%.3f", $0) } ?? "",
                driftPPM: String(format: "%+.1f", driftPPM),
                lufs: lufsVal.map { String(format: "%.1f", $0) } ?? "",
                gainDB: gainVal.map { String(format: "%+.1f", $0) } ?? "",
                ngText: transcript.map { String($0.prefix(80)) } ?? "",
                seconds: String(format: "%.1f", elapsed),
                output: finalOutURL?.path ?? "",
                error: errorMsg ?? ""
            ))
        }

        if !dryRun && !csvRows.isEmpty {
            let reportURL = outDir.appendingPathComponent("sync_report.csv")
            try Self.appendCSVReport(rows: csvRows, to: reportURL)
        }

        var okCount = 0
        var ngCount = 0
        var failCount = 0
        for r in results {
            switch r.status {
            case .ok, .okCoarseOnly: okCount += 1
            case .ng: ngCount += 1
            default: failCount += 1
            }
        }
        onEvent(.finished(ok: okCount, ng: ngCount, failed: failCount))
        return results
    }

    // MARK: - Core Alignment Algorithm (ported from align.py)

    private struct AlignOutcome {
        let session: RecordingSession
        let status: ClipStatus
        let offsetA: Double
        let rateB: Double
        let peak: Double
        let ratio: Double
        let fine: Double?
        let driftPPM: Double
    }

    private func alignClip(
        clip: ClipInfo,
        candidates: [RecordingSession],
        sessionOnsets: inout [ObjectIdentifier: [Double]]
    ) async throws -> AlignOutcome {
        let win = min(clip.duration, Self.coarseWin)
        let clip16k = try await AudioDecoder.decodeMono(
            url: clip.url,
            sampleRate: Self.featSR,
            startTime: 0.0,
            duration: win
        )
        let clipEnv = DSP.energyEnvelope(samples: clip16k, sampleRate: Self.featSR, hop: Self.hop)
        let clipOnset = DSP.onset(clipEnv)

        var bestSess: RecordingSession = candidates[0]
        var bestPeaks: [DSP.NCCPeak] = [DSP.NCCPeak(index: 0, value: 0.0)]
        var bestRatio: Double = 0.0
        var hasBest = false

        for sess in candidates {
            let key = ObjectIdentifier(sess)
            let sessOnset: [Double]
            if let cached = sessionOnsets[key] {
                sessOnset = cached
            } else {
                let env = try sess.computeEnvelope(fps: Self.fps)
                let ons = DSP.onset(env)
                sessionOnsets[key] = ons
                sessOnset = ons
            }
            let (peaks, ratio) = DSP.nccSearch(clip: clipOnset, session: sessOnset, fps: Self.fps)
            if !hasBest || peaks[0].value > bestPeaks[0].value {
                bestSess = sess
                bestPeaks = peaks
                bestRatio = ratio
                hasBest = true
            }
        }

        let k = bestPeaks[0].index
        var peak = bestPeaks[0].value
        var offsetA = Double(k) / Self.fps
        var rateB = 1.0
        let coarseOK = (peak >= Self.minPeak && bestRatio >= Self.minRatio)

        if peak < 0.12 {
            return AlignOutcome(
                session: bestSess,
                status: .lowConfidence,
                offsetA: offsetA,
                rateB: 1.0,
                peak: peak,
                ratio: bestRatio,
                fine: nil,
                driftPPM: 0.0
            )
        }

        // Ambiguous coarse match: verify top-3 peaks with 48 kHz fine correlation
        if !coarseOK {
            let c0 = try await AudioDecoder.decodeMono(
                url: clip.url,
                sampleRate: Self.sr,
                startTime: 0.0,
                duration: min(clip.duration, 30.0)
            )
            var bestFine: (peakVal: Double, corr: Double, offset: Double)? = nil
            for p in bestPeaks where p.value >= 0.12 {
                let R = 0.08
                let s0 = Int(round((Double(p.index) / Self.fps - R) * Self.sr))
                let sa = try bestSess.readMono(start: s0, count: c0.count + Int(2.0 * R * Self.sr))
                let (lag, v) = DSP.fineLag(clip: c0, session: sa, sampleRate: Self.sr)
                if bestFine == nil || abs(v) > abs(bestFine!.corr) {
                    bestFine = (p.value, v, Double(s0 + lag) / Self.sr)
                }
            }
            guard let bf = bestFine, abs(bf.corr) >= 0.15 else {
                return AlignOutcome(
                    session: bestSess,
                    status: .lowConfidence,
                    offsetA: offsetA,
                    rateB: 1.0,
                    peak: peak,
                    ratio: bestRatio,
                    fine: bestFine.map { abs($0.corr) } ?? 0.0,
                    driftPPM: 0.0
                )
            }
            offsetA = bf.offset
            peak = bf.peakVal
        }

        // Fine alignment: single window for short clips, start+end two-window drift estimate for >= 60 s
        let wins: [(start: Double, length: Double)]
        if clip.duration >= 60.0 {
            wins = [
                (0.0, Self.fineWin),
                (clip.duration - Self.fineWin - 0.5, Self.fineWin),
            ]
        } else {
            wins = [(0.0, min(clip.duration, 30.0))]
        }

        var meas: [(ws: Double, offset: Double, corr: Double)] = []
        for (ws, length) in wins {
            let c = try await AudioDecoder.decodeMono(
                url: clip.url,
                sampleRate: Self.sr,
                startTime: ws,
                duration: length
            )
            guard !c.isEmpty else { continue }
            let R = 0.06 + Self.maxDrift * ws
            let s0 = Int(round((offsetA + ws - R) * Self.sr))
            let s = try bestSess.readMono(start: s0, count: c.count + Int(2.0 * R * Self.sr))
            let (lag, v) = DSP.fineLag(clip: c, session: s, sampleRate: Self.sr)
            meas.append((ws, Double(s0 + lag) / Self.sr, v))
        }

        let good = meas.filter { abs($0.corr) >= Self.minFine }
        if good.count == 2 {
            let (w1, o1, _) = good[0]
            let (w2, o2, _) = good[1]
            let b = (o2 - o1) / (w2 - w1)
            if abs(b - 1.0) <= Self.maxDrift {
                rateB = b
                // Cross-correlation over a drifted window [w1, w1+L] peaks at the window midpoint (w1 + L/2).
                offsetA = o1 - b * w1 - (b - 1.0) * (Self.fineWin * 0.5)
            } else {
                offsetA = o1 - w1
            }
        } else if let g0 = good.first {
            offsetA = g0.offset - g0.ws
        }

        let fineMin = meas.map { abs($0.corr) }.min()
        let driftPPM = (rateB - 1.0) * 1e6
        let finalStatus: ClipStatus
        if !good.isEmpty {
            finalStatus = .ok
        } else if coarseOK {
            finalStatus = .okCoarseOnly
        } else {
            finalStatus = .lowConfidence
        }

        return AlignOutcome(
            session: bestSess,
            status: finalStatus,
            offsetA: offsetA,
            rateB: rateB,
            peak: peak,
            ratio: bestRatio,
            fine: fineMin,
            driftPPM: driftPPM
        )
    }

    // MARK: - Helpers

    private static func matchesGlob(name: String, pattern: String) -> Bool {
        fnmatch(pattern, name, 0) == 0
    }

    private static func formatTimeHMS(_ epoch: TimeInterval) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = .current
        df.dateFormat = "HH:mm:ss"
        return df.string(from: Date(timeIntervalSince1970: epoch))
    }

    private struct CSVRow {
        let clip: String
        let status: String
        let duration: String
        let session: String
        let offsetS: String
        let macTime: String
        let camClockErr: String
        let peak: String
        let ratio: String
        let fine: String
        let driftPPM: String
        let lufs: String
        let gainDB: String
        let ngText: String
        let seconds: String
        let output: String
        let error: String
    }

    private static func csvEscape(_ s: String) -> String {
        if s.contains(",") || s.contains("\"") || s.contains("\n") || s.contains("\r") {
            return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return s
    }

    private static func appendCSVReport(rows: [CSVRow], to url: URL) throws {
        let fm = FileManager.default
        let exists = fm.fileExists(atPath: url.path)
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = .current
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let now = df.string(from: Date())

        var text = ""
        if !exists {
            text += "\u{FEFF}" // UTF-8 BOM for Excel compatibility (matching utf-8-sig in align.py)
            text += "run_at,clip,status,duration,session,offset_s,mac_time,cam_clock_err,peak,ratio,fine,drift_ppm,lufs,gain_db,ng_text,seconds,output,error\n"
        }
        for r in rows {
            let cols = [
                now, r.clip, r.status, r.duration, r.session, r.offsetS, r.macTime,
                r.camClockErr, r.peak, r.ratio, r.fine, r.driftPPM, r.lufs, r.gainDB,
                r.ngText, r.seconds, r.output, r.error
            ].map(csvEscape)
            text += cols.joined(separator: ",") + "\n"
        }

        let data = Data(text.utf8)
        if exists {
            let fh = try FileHandle(forWritingTo: url)
            defer { try? fh.close() }
            try fh.seekToEnd()
            try fh.write(contentsOf: data)
        } else {
            try data.write(to: url, options: .atomic)
        }
    }
}
