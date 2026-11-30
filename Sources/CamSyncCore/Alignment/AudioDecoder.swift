import AVFoundation
import CoreMedia
import Foundation

public enum AudioDecodeError: Error, LocalizedError {
    case noAudioTrack(URL)
    case readerFailed(URL, String)

    public var errorDescription: String? {
        switch self {
        case .noAudioTrack(let url):
            return "No audio track in \(url.lastPathComponent)"
        case .readerFailed(let url, let msg):
            return "Failed to decode audio from \(url.lastPathComponent): \(msg)"
        }
    }
}

/// Decodes clip audio via AVAssetReader into mono Float32 arrays at arbitrary sample rate and time range.
public enum AudioDecoder {
    public static func decodeMono(
        url: URL,
        sampleRate: Double,
        startTime: Double = 0.0,
        duration: Double? = nil
    ) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else {
            throw AudioDecodeError.noAudioTrack(url)
        }

        let reader = try AVAssetReader(asset: asset)
        let timescale: CMTimeScale = 48000
        let reqStart = max(0.0, startTime)
        if reqStart > 0 || duration != nil {
            let cmStart = CMTime(seconds: reqStart, preferredTimescale: timescale)
            let cmDur: CMTime
            if let dur = duration {
                cmDur = CMTime(seconds: max(0.0, dur), preferredTimescale: timescale)
            } else {
                cmDur = .positiveInfinity
            }
            reader.timeRange = CMTimeRange(start: cmStart, duration: cmDur)
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw AudioDecodeError.readerFailed(url, "Cannot add audio track output")
        }
        reader.add(output)

        guard reader.startReading() else {
            throw AudioDecodeError.readerFailed(url, reader.error?.localizedDescription ?? "startReading failed")
        }

        var samples: [Float] = []
        if let dur = duration, dur > 0 {
            samples.reserveCapacity(Int(ceil(dur * sampleRate)) + 4096)
        }

        var firstPTSChecked = false
        while let sampleBuffer = output.copyNextSampleBuffer() {
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let byteLength = CMBlockBufferGetDataLength(blockBuffer)
            let floatCount = byteLength / MemoryLayout<Float>.size
            if floatCount == 0 { continue }

            var chunk = [Float](repeating: 0, count: floatCount)
            chunk.withUnsafeMutableBytes { dst in
                _ = CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: byteLength, destination: dst.baseAddress!)
            }

            if !firstPTSChecked && reqStart > 0 {
                firstPTSChecked = true
                let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                if pts.isNumeric {
                    let delta = reqStart - pts.seconds
                    if delta > 0.0001 {
                        let trim = min(chunk.count, Int(round(delta * sampleRate)))
                        if trim < chunk.count {
                            samples.append(contentsOf: chunk[trim...])
                        }
                        continue
                    }
                }
            }
            samples.append(contentsOf: chunk)
        }

        if reader.status == .failed {
            throw AudioDecodeError.readerFailed(url, reader.error?.localizedDescription ?? "Unknown reader error")
        }

        if let dur = duration, dur > 0 {
            let targetCount = Int(round(dur * sampleRate))
            if samples.count > targetCount {
                samples.removeSubrange(targetCount..<samples.count)
            }
        }

        return samples
    }

    /// Decodes interleaved stereo Float32 audio from any AVAsset (used by `camsync-cli loudness`).
    public static func decodeStereoInterleaved(
        url: URL,
        sampleRate: Double = 48000.0
    ) async throws -> (samples: [Float], channels: Int) {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else {
            throw AudioDecodeError.noAudioTrack(url)
        }

        var outChannels = 2
        if let descs = try? await track.load(.formatDescriptions),
           let desc = descs.first,
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc) {
            outChannels = asbd.pointee.mChannelsPerFrame == 1 ? 1 : 2
        }

        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: outChannels,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw AudioDecodeError.readerFailed(url, "Cannot add audio track output")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw AudioDecodeError.readerFailed(url, reader.error?.localizedDescription ?? "startReading failed")
        }

        var samples: [Float] = []
        while let sampleBuffer = output.copyNextSampleBuffer() {
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let byteLength = CMBlockBufferGetDataLength(blockBuffer)
            let floatCount = byteLength / MemoryLayout<Float>.size
            if floatCount == 0 { continue }

            let startIdx = samples.count
            samples.append(contentsOf: repeatElement(Float(0), count: floatCount))
            samples.withUnsafeMutableBufferPointer { buf in
                _ = CMBlockBufferCopyDataBytes(
                    blockBuffer,
                    atOffset: 0,
                    dataLength: byteLength,
                    destination: buf.baseAddress!.advanced(by: startIdx)
                )
            }
        }
        if reader.status == .failed {
            throw AudioDecodeError.readerFailed(url, reader.error?.localizedDescription ?? "Unknown reader error")
        }
        return (samples, outChannels)
    }
}
