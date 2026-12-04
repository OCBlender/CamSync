import Foundation

/// Decides which WAV segments are "unused" — i.e. no camera clip lies within the allowed
/// clock window of them — so always-on recording doesn't fill the disk.
///
/// Rules (see `plan`):
/// - A segment is *useful* when any camera clip `[creation, creation + duration]`, widened by
///   `windowSec` on both sides, overlaps it. That is exactly the range alignment searches, so a
///   segment that is not useful can never be matched to any clip currently in the camera folder.
/// - Unused local segments are deleted only once an identical copy (same size) exists in the
///   upload folder; with no upload folder they are kept for `retentionDays`.
/// - Unused segments in the upload folder are deleted after `retentionDays`, which leaves time
///   for late camera clips (card imported later, FTP outage) to arrive and still be aligned.
/// - If the camera folder can't be read, nothing is deleted.
public enum RecordingCleanup {
    public struct Segment: Sendable {
        public let url: URL
        public let start: TimeInterval
        public let duration: Double
        public let size: Int64
        public var end: TimeInterval { start + duration }

        public init(url: URL, start: TimeInterval, duration: Double, size: Int64) {
            self.url = url
            self.start = start
            self.duration = duration
            self.size = size
        }
    }

    public struct ClipRange: Sendable, Codable {
        public let start: TimeInterval
        public let end: TimeInterval

        public init(start: TimeInterval, end: TimeInterval) {
            self.start = start
            self.end = end
        }
    }

    public struct Plan: Sendable {
        public var deleteLocal: [URL] = []
        public var deleteRemote: [URL] = []
        public var keptUseful = 0
        public var keptPending = 0
        /// Set when nothing could be decided (e.g. camera folder unreadable).
        public var skippedReason: String?
    }

    // MARK: - Segments

    /// Parses `yyyyMMdd_HHmmss*.wav` files in `dir` (top level only). Files in `excluding` (paths) are skipped.
    public static func segments(in dir: URL, excluding: Set<String> = []) -> [Segment] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var out: [Segment] = []
        for url in entries where url.pathExtension.lowercased() == "wav" {
            if excluding.contains(url.standardizedFileURL.path) { continue }
            guard let date = RecordingSession.parseRecordingTime(from: url.lastPathComponent),
                  let reader = try? WAVReader(url: url) else { continue }
            let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            out.append(Segment(url: url, start: date.timeIntervalSince1970, duration: reader.duration, size: size))
        }
        return out.sorted { $0.start < $1.start }
    }

    // MARK: - Camera clips

    /// Creation time + duration of every camera clip modified on/after `modifiedSince`.
    /// Probe results are cached on disk (keyed by path, size and mtime) so repeated quits stay fast on a NAS.
    /// Returns nil if the camera folder can't be listed.
    public static func clipRanges(
        cameraDir: URL,
        ngFolderName: String,
        modifiedSince: Date,
        cacheURL: URL? = CamSyncSettings.supportDir.appendingPathComponent("clip_ranges_cache.json")
    ) async -> [ClipRange]? {
        guard let urls = AlignmentJob.listVideoURLs(in: cameraDir, ngFolderName: ngFolderName) else { return nil }

        var cache: [String: ClipRange] = [:]
        if let cacheURL, let data = try? Data(contentsOf: cacheURL) {
            cache = (try? JSONDecoder().decode([String: ClipRange].self, from: data)) ?? [:]
        }
        var nextCache: [String: ClipRange] = [:]
        var ranges: [ClipRange] = []

        for url in urls {
            let rv = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let mtime = rv?.contentModificationDate ?? Date()
            // A clip file is written during or after shooting, so its mtime is never earlier than its start.
            guard mtime >= modifiedSince else { continue }
            let key = "\(url.path)|\(rv?.fileSize ?? 0)|\(Int(mtime.timeIntervalSince1970))"
            if let hit = cache[key] {
                nextCache[key] = hit
                ranges.append(hit)
                continue
            }
            guard let info = try? await ClipInfo.probe(url: url), let created = info.creationDate else { continue }
            let r = ClipRange(start: created.timeIntervalSince1970, end: created.timeIntervalSince1970 + info.duration)
            nextCache[key] = r
            ranges.append(r)
        }

        if let cacheURL, let data = try? JSONEncoder().encode(nextCache) {
            try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cacheURL, options: .atomic)
        }
        return ranges
    }

    public static func isUseful(_ seg: Segment, clips: [ClipRange], marginSec: Double) -> Bool {
        clips.contains { c in
            seg.start <= c.end + marginSec && seg.end >= c.start - marginSec
        }
    }

    // MARK: - Plan

    public static func plan(
        localDir: URL,
        uploadDir: URL?,
        cameraDir: URL?,
        ngFolderName: String,
        windowSec: Double,
        retentionDays: Int,
        excluding: Set<String> = [],
        now: Date = Date(),
        clipCacheURL: URL? = CamSyncSettings.supportDir.appendingPathComponent("clip_ranges_cache.json")
    ) async -> Plan {
        var plan = Plan()
        // Upload folder pointing at the local folder would make every file its own "NAS copy".
        let uploadDir = uploadDir.flatMap {
            $0.standardizedFileURL.resolvingSymlinksInPath().path == localDir.standardizedFileURL.resolvingSymlinksInPath().path ? nil : $0
        }
        guard let cameraDir else {
            plan.skippedReason = "camera folder not set"
            return plan
        }

        let local = segments(in: localDir, excluding: excluding)
        let remote = uploadDir.map { segments(in: $0, excluding: excluding) } ?? []
        let all = local + remote
        guard let oldest = all.map(\.start).min() else { return plan }

        let since = Date(timeIntervalSince1970: oldest - windowSec - 86400)
        guard let clips = await clipRanges(cameraDir: cameraDir, ngFolderName: ngFolderName, modifiedSince: since, cacheURL: clipCacheURL) else {
            plan.skippedReason = "camera folder unreadable"
            return plan
        }

        let retentionSec = Double(max(0, retentionDays)) * 86400
        let remoteSizes = Dictionary(remote.map { ($0.url.lastPathComponent, $0.size) }, uniquingKeysWith: { a, _ in a })

        for seg in local {
            if isUseful(seg, clips: clips, marginSec: windowSec) {
                plan.keptUseful += 1
            } else if uploadDir != nil {
                if let rs = remoteSizes[seg.url.lastPathComponent], rs == seg.size, rs > 0 {
                    plan.deleteLocal.append(seg.url)
                } else {
                    plan.keptPending += 1 // not safely on the NAS yet
                }
            } else if now.timeIntervalSince1970 - seg.end > retentionSec {
                plan.deleteLocal.append(seg.url)
            } else {
                plan.keptPending += 1
            }
        }

        for seg in remote {
            if isUseful(seg, clips: clips, marginSec: windowSec) {
                plan.keptUseful += 1
            } else if now.timeIntervalSince1970 - seg.end > retentionSec {
                plan.deleteRemote.append(seg.url)
            } else {
                plan.keptPending += 1
            }
        }
        return plan
    }
}
