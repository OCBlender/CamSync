import Foundation
import XCTest
@testable import CamSyncCore

final class AlignmentUnitTests: XCTestCase {

    // MARK: - Helpers to generate synthetic WAV files

    private func writeWAV(
        to url: URL,
        sampleRate: Int = 48000,
        channels: Int = 2,
        bitsPerSample: Int = 24,
        isFloat: Bool = false,
        rf64: Bool = false,
        unfinishedDataSize: UInt32? = nil,
        samples: [Float] // interleaved
    ) throws {
        let bytesPerSample = bitsPerSample / 8
        let blockAlign = channels * bytesPerSample
        let byteRate = sampleRate * blockAlign
        let dataByteCount = samples.count * bytesPerSample

        var pcm = Data(capacity: dataByteCount)
        switch (bitsPerSample, isFloat) {
        case (16, false):
            for s in samples {
                let v = Int16(max(-32768, min(32767, Int(round(Double(s) * 32768.0))))).littleEndian
                withUnsafeBytes(of: v) { pcm.append(contentsOf: $0) }
            }
        case (24, false):
            for s in samples {
                let v = Int32(max(-8388608, min(8388607, Int(round(Double(s) * 8388608.0)))))
                pcm.append(UInt8(truncatingIfNeeded: v))
                pcm.append(UInt8(truncatingIfNeeded: v >> 8))
                pcm.append(UInt8(truncatingIfNeeded: v >> 16))
            }
        case (32, true):
            for s in samples {
                let bits = s.bitPattern.littleEndian
                withUnsafeBytes(of: bits) { pcm.append(contentsOf: $0) }
            }
        case (32, false):
            for s in samples {
                let v = Int32(max(Double(Int32.min), min(Double(Int32.max), round(Double(s) * 2147483648.0)))).littleEndian
                withUnsafeBytes(of: v) { pcm.append(contentsOf: $0) }
            }
        default:
            fatalError("Unsupported test format")
        }

        func appendU16(_ d: inout Data, _ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        func appendU32(_ d: inout Data, _ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        func appendU64(_ d: inout Data, _ v: UInt64) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }

        var data = Data()
        if rf64 {
            data.append(contentsOf: "RF64".utf8)
            appendU32(&data, 0xFFFFFFFF)
            data.append(contentsOf: "WAVE".utf8)
            // ds64 chunk (28 bytes)
            data.append(contentsOf: "ds64".utf8)
            appendU32(&data, 28)
            appendU64(&data, UInt64(36 + 36 + dataByteCount))
            appendU64(&data, UInt64(dataByteCount))
            appendU64(&data, UInt64(samples.count / channels))
            appendU32(&data, 0)
        } else {
            data.append(contentsOf: "RIFF".utf8)
            appendU32(&data, UInt32(36 + dataByteCount))
            data.append(contentsOf: "WAVE".utf8)
        }

        // fmt chunk
        data.append(contentsOf: "fmt ".utf8)
        appendU32(&data, 16)
        appendU16(&data, isFloat ? 3 : 1)
        appendU16(&data, UInt16(channels))
        appendU32(&data, UInt32(sampleRate))
        appendU32(&data, UInt32(byteRate))
        appendU16(&data, UInt16(blockAlign))
        appendU16(&data, UInt16(bitsPerSample))

        // data chunk
        data.append(contentsOf: "data".utf8)
        if let customSize = unfinishedDataSize {
            appendU32(&data, customSize)
        } else if rf64 {
            appendU32(&data, 0xFFFFFFFF)
        } else {
            appendU32(&data, UInt32(dataByteCount))
        }
        data.append(pcm)
        try data.write(to: url)
    }

    // MARK: - WAVReader Tests

    func testWAVReaderFormatsAndUnfinishedHeader() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("camsync_wav_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let frames = 256
        var stereo: [Float] = []
        for i in 0..<frames {
            stereo.append(sin(Float(i) * 0.1) * 0.5)
            stereo.append(cos(Float(i) * 0.13) * 0.4)
        }

        // 16-bit int
        let u16 = tmp.appendingPathComponent("t16.wav")
        try writeWAV(to: u16, channels: 2, bitsPerSample: 16, samples: stereo)
        let r16 = try WAVReader(url: u16)
        XCTAssertEqual(r16.frameCount, frames)
        let s16 = try r16.read(start: 10, count: 20)
        XCTAssertEqual(s16.count, 40)
        XCTAssertEqual(s16[0], stereo[20], accuracy: 1e-4)

        // 24-bit int + unfinished header (data size = 0)
        let u24 = tmp.appendingPathComponent("t24_unfinished.wav")
        try writeWAV(to: u24, channels: 2, bitsPerSample: 24, unfinishedDataSize: 0, samples: stereo)
        let r24 = try WAVReader(url: u24)
        XCTAssertEqual(r24.frameCount, frames)
        let s24 = try r24.read(start: 50, count: 10)
        XCTAssertEqual(s24[1], stereo[101], accuracy: 1e-6)

        // 32-bit float RF64 with > 0 dBFS peak (unclipped!)
        var loud = stereo
        loud[4] = 2.25
        let u32f = tmp.appendingPathComponent("t32f_rf64.wav")
        try writeWAV(to: u32f, channels: 2, bitsPerSample: 32, isFloat: true, rf64: true, samples: loud)
        let r32f = try WAVReader(url: u32f)
        XCTAssertEqual(r32f.frameCount, frames)
        let s32f = try r32f.read(start: 2, count: 4)
        XCTAssertEqual(s32f[0], 2.25, accuracy: 1e-6)

        // 32-bit int mono
        let mono = (0..<frames).map { sin(Float($0) * 0.05) * 0.8 }
        let u32i = tmp.appendingPathComponent("t32i_mono.wav")
        try writeWAV(to: u32i, channels: 1, bitsPerSample: 32, isFloat: false, samples: mono)
        let r32i = try WAVReader(url: u32i)
        XCTAssertEqual(r32i.channels, 1)
        let s32i = try r32i.read(start: 0, count: frames)
        XCTAssertEqual(s32i[100], mono[100], accuracy: 1e-6)
    }

    // MARK: - RecordingSession Grouping & Cross-Boundary Read Tests

    func testSessionGroupingAndBoundaryRead() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("camsync_sess_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Segment 1: 10:00:00, duration 2.0 s (96000 frames), value 0.25
        // Segment 2: 10:00:02, duration 2.0 s (96000 frames), value -0.50 -> chains into session 1 (gap 0 s <= 3 s)
        // Segment 3: 10:05:00, duration 1.0 s (48000 frames), value 0.75  -> separate session 2 (gap 296 s > 3 s)
        let f1 = tmp.appendingPathComponent("20261130_100000.wav")
        let f2 = tmp.appendingPathComponent("20261130_100002.wav")
        let f3 = tmp.appendingPathComponent("20261130_100500.wav")

        try writeWAV(to: f1, channels: 1, bitsPerSample: 16, samples: [Float](repeating: 0.25, count: 96000))
        try writeWAV(to: f2, channels: 2, bitsPerSample: 24, samples: [Float](repeating: -0.50, count: 96000 * 2))
        try writeWAV(to: f3, channels: 2, bitsPerSample: 16, samples: [Float](repeating: 0.75, count: 48000 * 2))

        let sessions = RecordingSession.loadSessions(from: [tmp])
        XCTAssertEqual(sessions.count, 2)
        XCTAssertEqual(sessions[0].segments.count, 2)
        XCTAssertEqual(sessions[0].totalFrames, 192000)
        XCTAssertEqual(sessions[1].segments.count, 1)
        XCTAssertEqual(sessions[1].totalFrames, 48000)

        // Read across segment boundary (95998..96002)
        let boundary = try sessions[0].readStereoInterleaved(start: 95998, count: 4)
        XCTAssertEqual(boundary.count, 8)
        XCTAssertEqual(boundary[0], 0.25, accuracy: 1e-4)  // frame 95998 L (mono duplicated)
        XCTAssertEqual(boundary[1], 0.25, accuracy: 1e-4)  // frame 95998 R
        XCTAssertEqual(boundary[4], -0.50, accuracy: 1e-4) // frame 96000 L
        XCTAssertEqual(boundary[5], -0.50, accuracy: 1e-4) // frame 96000 R

        // Read before start (zero-padded)
        let pad = try sessions[0].readMono(start: -2, count: 4)
        XCTAssertEqual(pad[0], 0.0, accuracy: 1e-6)
        XCTAssertEqual(pad[1], 0.0, accuracy: 1e-6)
        XCTAssertEqual(pad[2], 0.25, accuracy: 1e-4)
        XCTAssertEqual(pad[3], 0.25, accuracy: 1e-4)
    }

    // MARK: - DSP Tests (FFT Cross-Correlation, Bandlimit, NCC, Fine Lag)

    func testFFTCrossCorrelationMatchesBruteForce() {
        let s: [Double] = [0.2, -0.5, 1.3, 0.7, -0.9, 0.4, 2.1, -1.1, 0.6, 0.3, -0.2, 0.8]
        let c: [Double] = [0.7, -0.9, 0.4, 2.1]
        let fftCorr = DSP.fftCrossCorrelate(signal: s, template: c)
        XCTAssertEqual(fftCorr.count, s.count - c.count + 1)

        for k in 0..<fftCorr.count {
            var brute = 0.0
            for j in 0..<c.count {
                brute += s[k + j] * c[j]
            }
            XCTAssertEqual(fftCorr[k], brute, accuracy: 1e-10, "Mismatch at lag \(k)")
        }
    }

    func testFineLagExactAndInvertedPolarity() {
        // Generate deterministic broadband pseudo-random signal at 48 kHz
        let sr = 48000.0
        let totalN = 48000 * 3
        var rngState: UInt64 = 0x123456789ABCDEF
        func nextRand() -> Float {
            rngState = rngState &* 6364136223846793005 &+ 1442695040888963407
            let u = Double((rngState >> 33) & 0x7FFFFFFF) / Double(0x7FFFFFFF)
            return Float(u * 2.0 - 1.0)
        }
        let session = (0..<totalN).map { _ in nextRand() }
        let trueLag = 12345
        let clipLen = 48000
        let clip = Array(session[trueLag..<(trueLag + clipLen)])
        let invertedClip = clip.map { -$0 }

        let (lag1, corr1) = DSP.fineLag(clip: clip, session: session, sampleRate: sr)
        XCTAssertEqual(lag1, trueLag)
        XCTAssertGreaterThan(corr1, 0.99)

        let (lag2, corr2) = DSP.fineLag(clip: invertedClip, session: session, sampleRate: sr)
        XCTAssertEqual(lag2, trueLag)
        XCTAssertLessThan(corr2, -0.99)
    }

    func testCoarseNCCSearchFindsOffset() {
        // Build a 20-second synthetic session with distinct percussive impulses, extract a 6-second clip at t=7.5s
        let sr = 16000.0
        let nSess = Int(20.0 * sr)
        var sess = [Float](repeating: 0, count: nSess)
        var rng: UInt64 = 42
        func rand() -> Float {
            rng = rng &* 6364136223846793005 &+ 1
            return Float(Double((rng >> 33) & 0x7FFFFFFF) / Double(0x7FFFFFFF) * 2.0 - 1.0)
        }
        // Add random bursts at irregular intervals
        let burstTimes = [0.5, 1.8, 3.2, 5.1, 7.9, 8.4, 9.7, 10.2, 11.6, 12.1, 13.0, 15.4, 17.8]
        for bt in burstTimes {
            let start = Int(bt * sr)
            for j in 0..<2400 where start + j < nSess {
                let env = exp(-Float(j) / 600.0)
                sess[start + j] += rand() * env * 0.8
            }
        }

        let offsetSec = 7.5
        let startIdx = Int(offsetSec * sr)
        let clip = Array(sess[startIdx..<(startIdx + Int(6.0 * sr))])

        let sessOnset = DSP.onset(DSP.energyEnvelope(samples: sess, sampleRate: sr, hop: 80))
        let clipOnset = DSP.onset(DSP.energyEnvelope(samples: clip, sampleRate: sr, hop: 80))
        let (peaks, ratio) = DSP.nccSearch(clip: clipOnset, session: sessOnset, fps: 200.0)

        let estSec = Double(peaks[0].index) / 200.0
        XCTAssertEqual(estSec, offsetSec, accuracy: 0.02)
        XCTAssertGreaterThan(peaks[0].value, 0.8)
        XCTAssertGreaterThan(ratio, 1.5)
    }

    // MARK: - EBU R128 Loudness Tests

    func testR128Loudness1kHzSineCalibration() {
        // Per ITU-R BS.1770-4 / EBU Tech 3341:
        // A 1 kHz stereo sine wave with peak amplitude 0 dBFS (1.0) has RMS = -3.01 dBFS per channel.
        // Summed across 2 channels (L + R): 10*log10(0.5 + 0.5) = 0 dB -> ~ -0.691 LUFS (plus ~+0.69 dB K-weighting at 1 kHz ≈ 0.0 LUFS).
        // At -20 dBFS peak (amplitude 0.1), stereo 1 kHz sine should measure ~ -20.0 LUFS (±0.2 LU).
        let sr = 48000.0
        let frames = Int(5.0 * sr)
        let amp: Float = 0.1 // -20 dBFS peak
        var stereo = [Float](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            let s = amp * sin(Float(2.0 * Double.pi * 1000.0 * Double(i) / sr))
            stereo[i * 2] = s
            stereo[i * 2 + 1] = s
        }
        let meter = LoudnessMeter(sampleRate: sr, channels: 2)
        meter.process(interleaved: stereo)
        let lufs = meter.integratedLUFS()
        XCTAssertNotNil(lufs)
        // ITU-R BS.1770-4 reference for stereo 1 kHz sine at 0.1 peak (-20 dBFS): ~ -20.03 LUFS
        XCTAssertEqual(lufs ?? -99, -20.0, accuracy: 0.25)

        // Pure silence should return nil
        let silentMeter = LoudnessMeter(sampleRate: sr, channels: 2)
        silentMeter.process(interleaved: [Float](repeating: 0, count: 48000 * 2))
        XCTAssertNil(silentMeter.integratedLUFS())
    }
}
