import AVFoundation
import CoreMedia
import Foundation

public struct ClipInfo: Sendable {
    public let url: URL
    public let name: String
    public let duration: Double
    public let creationDate: Date?
    public let hasAudio: Bool
    public let videoCodec: String?
    public let hasTimecodeTrack: Bool
    public let timecodeString: String?

    public init(
        url: URL,
        name: String,
        duration: Double,
        creationDate: Date?,
        hasAudio: Bool,
        videoCodec: String?,
        hasTimecodeTrack: Bool,
        timecodeString: String?
    ) {
        self.url = url
        self.name = name
        self.duration = duration
        self.creationDate = creationDate
        self.hasAudio = hasAudio
        self.videoCodec = videoCodec
        self.hasTimecodeTrack = hasTimecodeTrack
        self.timecodeString = timecodeString
    }

    /// Probes a video file using AVURLAsset (no external ffprobe dependency).
    public static func probe(url: URL) async throws -> ClipInfo {
        let asset = AVURLAsset(url: url)

        let cmDuration = try await asset.load(.duration)
        let duration = cmDuration.isNumeric && cmDuration.seconds.isFinite ? cmDuration.seconds : 0.0

        var creationDate: Date?
        if let creationItem = try? await asset.load(.creationDate) {
            if let d = try? await creationItem.load(.dateValue) {
                creationDate = d
            } else if let s = try? await creationItem.load(.stringValue) {
                creationDate = parseISO8601(s)
            }
        }
        if creationDate == nil {
            if let common = try? await asset.load(.commonMetadata) {
                for item in common where item.commonKey == .commonKeyCreationDate {
                    if let d = try? await item.load(.dateValue) {
                        creationDate = d
                        break
                    } else if let s = try? await item.load(.stringValue), let d = parseISO8601(s) {
                        creationDate = d
                        break
                    }
                }
            }
        }

        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        let hasAudio = !audioTracks.isEmpty

        let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        var videoCodec: String?
        if let vTrack = videoTracks.first,
           let descs = try? await vTrack.load(.formatDescriptions),
           let desc = descs.first {
            let subType = CMFormatDescriptionGetMediaSubType(desc)
            videoCodec = codecName(for: subType)
        }

        let tcTracks = (try? await asset.loadTracks(withMediaType: .timecode)) ?? []
        let hasTimecodeTrack = !tcTracks.isEmpty
        var timecodeString: String?
        if let tcTrack = tcTracks.first {
            timecodeString = readTimecodeString(from: asset, track: tcTrack)
        }
        if timecodeString == nil {
            timecodeString = await extractMetadataTimecode(from: asset)
        }

        return ClipInfo(
            url: url,
            name: url.lastPathComponent,
            duration: duration,
            creationDate: creationDate,
            hasAudio: hasAudio,
            videoCodec: videoCodec,
            hasTimecodeTrack: hasTimecodeTrack,
            timecodeString: timecodeString
        )
    }

    private static func codecName(for fourCC: FourCharCode) -> String {
        switch fourCC {
        case kCMVideoCodecType_HEVC, 0x68657631 /* hev1 */:
            return "hevc"
        case kCMVideoCodecType_H264, 0x61766333 /* avc3 */:
            return "h264"
        case kCMVideoCodecType_AppleProRes422,
             kCMVideoCodecType_AppleProRes422HQ,
             kCMVideoCodecType_AppleProRes422LT,
             kCMVideoCodecType_AppleProRes422Proxy,
             kCMVideoCodecType_AppleProRes4444,
             kCMVideoCodecType_AppleProRes4444XQ:
            return "prores"
        default:
            let chars: [CChar] = [
                CChar(truncatingIfNeeded: (fourCC >> 24) & 0xFF),
                CChar(truncatingIfNeeded: (fourCC >> 16) & 0xFF),
                CChar(truncatingIfNeeded: (fourCC >> 8) & 0xFF),
                CChar(truncatingIfNeeded: fourCC & 0xFF),
                0
            ]
            return String(cString: chars).trimmingCharacters(in: .whitespaces)
        }
    }

    private static func readTimecodeString(from asset: AVAsset, track: AVAssetTrack) -> String? {
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        defer { reader.cancelReading() }

        guard let sample = output.copyNextSampleBuffer(),
              let formatDesc = CMSampleBufferGetFormatDescription(sample),
              let blockBuf = CMSampleBufferGetDataBuffer(sample) else {
            return nil
        }

        var length = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(blockBuf, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &dataPtr) == kCMBlockBufferNoErr,
              let ptr = dataPtr else {
            return nil
        }

        let subType = CMFormatDescriptionGetMediaSubType(formatDesc)
        let frameQuanta = Int(CMTimeCodeFormatDescriptionGetFrameQuanta(formatDesc))
        let flags = CMTimeCodeFormatDescriptionGetTimeCodeFlags(formatDesc)
        let isDropFrame = (flags & kCMTimeCodeFlag_DropFrame) != 0
        let sep = isDropFrame ? ";" : ":"

        let frameNumber: Int64
        if subType == kCMTimeCodeFormatType_TimeCode32 && length >= 4 {
            let raw = ptr.withMemoryRebound(to: Int32.self, capacity: 1) { Int32(bigEndian: $0.pointee) }
            frameNumber = Int64(raw)
        } else if subType == kCMTimeCodeFormatType_TimeCode64 && length >= 8 {
            let raw = ptr.withMemoryRebound(to: Int64.self, capacity: 1) { Int64(bigEndian: $0.pointee) }
            frameNumber = raw
        } else {
            return nil
        }

        guard frameQuanta > 0 else { return nil }
        var f = max(0, frameNumber)
        if isDropFrame && (frameQuanta == 30 || frameQuanta == 60) {
            let dropFrames: Int64 = frameQuanta == 60 ? 4 : 2
            let framesPerMin = Int64(frameQuanta) * 60 - dropFrames
            let framesPer10Min = framesPerMin * 10 + dropFrames
            let d = f / framesPer10Min
            let m = f % framesPer10Min
            f += dropFrames * 9 * d
            if m >= dropFrames {
                f += dropFrames * ((m - dropFrames) / framesPerMin)
            }
        }
        let fq = Int64(frameQuanta)
        let frames = f % fq
        let totalSec = f / fq
        let secs = totalSec % 60
        let totalMin = totalSec / 60
        let mins = totalMin % 60
        let hours = (totalMin / 60) % 24
        return String(format: "%02lld:%02lld:%02lld%@%02lld", hours, mins, secs, sep, frames)
    }

    private static func extractMetadataTimecode(from asset: AVAsset) async -> String? {
        if let meta = try? await asset.load(.metadata) {
            for item in meta {
                let keyPart = item.key.map { String(describing: $0) } ?? ""
                let keyStr = (item.identifier?.rawValue ?? "") + " " + keyPart
                if keyStr.lowercased().contains("timecode"),
                   let val = try? await item.load(.stringValue), !val.isEmpty {
                    return val
                }
            }
        }
        return nil
    }

    private static func parseISO8601(_ str: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: str) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: str) { return d }
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return df.date(from: String(str.prefix(19)))
    }
}
