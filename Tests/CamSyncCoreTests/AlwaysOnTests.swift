import Foundation
import XCTest
@testable import CamSyncCore

/// Always-on recording: contiguous segment naming, on-demand rotation and unused-segment cleanup.
final class AlwaysOnTests: XCTestCase {
    private func tempDir(_ tag: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("camsync_\(tag)_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ writer: WAVSegmentWriter, seconds: Double, sampleRate: Int = 48000) throws {
        let frames = Int(seconds * Double(sampleRate))
        var buf = [Float](repeating: 0, count: frames * 2)
        for i in 0..<frames { buf[2 * i] = Float(sin(Double(i) * 0.01)) * 0.1; buf[2 * i + 1] = buf[2 * i] }
        try buf.withUnsafeBufferPointer { try writer.appendInterleavedFloat($0.baseAddress!, frameCount: frames) }
    }

    func testSegmentNamesFollowSampleClockAndChainIntoOneSession() throws {
        let dir = try tempDir("names")
        defer { try? FileManager.default.removeItem(at: dir) }

        let writer = try WAVSegmentWriter(outputDirectory: dir, sampleRate: 48000, channels: 2, segmentSeconds: 2.0)
        // Writing faster than real time: wall-clock names would all collide in the same second.
        try write(writer, seconds: 7.0)
        let urls = writer.finalize()
        XCTAssertEqual(urls.count, 4)

        let times = urls.compactMap { RecordingSession.parseRecordingTime(from: $0.lastPathComponent)?.timeIntervalSince1970 }
        XCTAssertEqual(times.count, 4)
        for i in 1..<times.count {
            let step = times[i] - times[i - 1]
            XCTAssertTrue(step >= 1 && step <= 3, "segment \(i) step \(step)s should track the 2 s of audio")
        }

        let sessions = RecordingSession.loadSessions(from: [dir])
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.totalFrames, 7 * 48000)
    }

    func testRotateNowClosesSegmentAndRecordingContinues() throws {
        let dir = try tempDir("rotate")
        defer { try? FileManager.default.removeItem(at: dir) }

        let writer = try WAVSegmentWriter(outputDirectory: dir, sampleRate: 48000, channels: 2, segmentSeconds: 300)
        var rotated: [URL] = []
        writer.onSegmentRotated = { rotated.append($0) }

        try write(writer, seconds: 1.5)
        let first = writer.rotateNow()
        XCTAssertNotNil(first)
        XCTAssertEqual(rotated, first.map { [$0] })
        XCTAssertNil(writer.rotateNow(), "nothing written since last rotation")

        try write(writer, seconds: 2.25)
        let urls = writer.finalize()
        XCTAssertEqual(urls.count, 2)
        XCTAssertEqual(try WAVReader(url: urls[0]).frameCount, 72000)

        let sessions = RecordingSession.loadSessions(from: [dir])
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.totalFrames, 72000 + 108000)
    }

    func testIsUsefulUsesClipRangeWidenedByWindow() {
        let seg = RecordingCleanup.Segment(url: URL(fileURLWithPath: "/x.wav"), start: 1000, duration: 300, size: 1)
        let inside = RecordingCleanup.ClipRange(start: 1100, end: 1160)
        let nearAfter = RecordingCleanup.ClipRange(start: 1400, end: 1460)   // 100 s after segment end
        let farAfter = RecordingCleanup.ClipRange(start: 2000, end: 2060)

        XCTAssertTrue(RecordingCleanup.isUseful(seg, clips: [inside], marginSec: 0))
        XCTAssertFalse(RecordingCleanup.isUseful(seg, clips: [nearAfter], marginSec: 60))
        XCTAssertTrue(RecordingCleanup.isUseful(seg, clips: [nearAfter], marginSec: 120))
        XCTAssertFalse(RecordingCleanup.isUseful(seg, clips: [farAfter], marginSec: 120))
        XCTAssertFalse(RecordingCleanup.isUseful(seg, clips: [], marginSec: 3600))
    }

    func testCleanupPlanDeletesOnlyUploadedLocalAndExpiredRemote() async throws {
        let local = try tempDir("local")
        let remote = try tempDir("remote")
        let camera = try tempDir("camera") // readable, no clips -> every segment is unused
        defer { for d in [local, remote, camera] { try? FileManager.default.removeItem(at: d) } }

        let now = Date()
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd_HHmmss"
        func name(_ ago: TimeInterval) -> String { df.string(from: now.addingTimeInterval(-ago)) + ".wav" }

        func makeWAV(in dir: URL, _ file: String, seconds: Double) throws -> URL {
            let w = try WAVSegmentWriter(outputDirectory: dir, sampleRate: 48000, channels: 2, segmentSeconds: 3600)
            try write(w, seconds: seconds)
            let src = w.finalize()[0]
            let dst = dir.appendingPathComponent(file)
            try FileManager.default.moveItem(at: src, to: dst)
            return dst
        }

        let uploaded = name(3600)          // local + identical NAS copy -> delete local, keep NAS (young)
        let notUploaded = name(1800)       // local only -> keep (not safely on NAS yet)
        let oldRemote = name(10 * 86400)   // NAS only, 10 days old -> delete
        let sizeMismatch = name(900)       // NAS copy has a different size -> keep local
        _ = try makeWAV(in: local, uploaded, seconds: 0.5)
        _ = try makeWAV(in: remote, uploaded, seconds: 0.5)
        _ = try makeWAV(in: local, notUploaded, seconds: 0.5)
        _ = try makeWAV(in: remote, oldRemote, seconds: 0.5)
        _ = try makeWAV(in: local, sizeMismatch, seconds: 0.5)
        _ = try makeWAV(in: remote, sizeMismatch, seconds: 0.25)

        let plan = await RecordingCleanup.plan(
            localDir: local, uploadDir: remote, cameraDir: camera, ngFolderName: "_ng",
            windowSec: 600, retentionDays: 7, now: now, clipCacheURL: nil
        )
        XCTAssertNil(plan.skippedReason)
        XCTAssertEqual(plan.deleteLocal.map(\.lastPathComponent), [uploaded])
        XCTAssertEqual(plan.deleteRemote.map(\.lastPathComponent), [oldRemote])

        // Unreadable camera folder -> never delete anything.
        let blind = await RecordingCleanup.plan(
            localDir: local, uploadDir: remote, cameraDir: camera.appendingPathComponent("missing"),
            ngFolderName: "_ng", windowSec: 600, retentionDays: 7, now: now, clipCacheURL: nil
        )
        XCTAssertNotNil(blind.skippedReason)
        XCTAssertTrue(blind.deleteLocal.isEmpty && blind.deleteRemote.isEmpty)

        // Upload folder == local folder must not count files as their own NAS copy.
        let same = await RecordingCleanup.plan(
            localDir: local, uploadDir: local, cameraDir: camera, ngFolderName: "_ng",
            windowSec: 600, retentionDays: 7, now: now, clipCacheURL: nil
        )
        XCTAssertTrue(same.deleteLocal.isEmpty)
    }

    func testSettingsDefaultsForAlwaysOn() throws {
        let s = try JSONDecoder().decode(CamSyncSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(s.alwaysRecord)
        XCTAssertEqual(s.unusedRetentionDays, 7)
        XCTAssertEqual(s.segmentMinutes, 5)
    }
}
