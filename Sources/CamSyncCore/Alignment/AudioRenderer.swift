import Foundation

/// Renders aligned Mac audio from a `RecordingSession` according to `sessionTime = offsetSeconds + rate * clipTime`,
/// using 2-second chunks with 5 ms linear crossfades to absorb clock drift smoothly.
public enum AudioRenderer {

    /// Streams aligned stereo Float32 chunks (`[L0, R0, L1, R1, ...]`) to `handler(frameOffset, interleavedChunk)`.
    public static func forEachChunk(
        session: RecordingSession,
        offsetSeconds: Double,
        rate: Double,
        totalFrames: Int,
        chunkFrames: Int? = nil,
        crossfadeFrames: Int = 240,
        handler: (_ frameOffset: Int, _ stereoInterleaved: [Float]) throws -> Void
    ) throws {
        guard totalFrames > 0 else { return }
        let sr = Double(session.sampleRate)
        let chunk = chunkFrames ?? (2 * session.sampleRate)
        let xf = max(0, crossfadeFrames)
        let aSamples = offsetSeconds * sr

        var fadeIn = [Float](repeating: 0, count: xf)
        var fadeOut = [Float](repeating: 0, count: xf)
        if xf > 1 {
            let denom = Float(xf - 1)
            for i in 0..<xf {
                let t = Float(i) / denom
                fadeIn[i] = t
                fadeOut[i] = 1.0 - t
            }
        } else if xf == 1 {
            fadeIn[0] = 0.0
            fadeOut[0] = 1.0
        }

        var tail: [Float]? = nil
        var o0 = 0
        while o0 < totalFrames {
            let n = min(chunk, totalFrames - o0)
            let s0 = Int((aSamples + rate * Double(o0)).rounded())
            var seg = try session.readStereoInterleaved(start: s0, count: n + xf)

            if let prevTail = tail, xf > 0 {
                let blendFrames = min(xf, n)
                for i in 0..<blendFrames {
                    let fi = fadeIn[i]
                    let fo = fadeOut[i]
                    let idx = i * 2
                    seg[idx] = seg[idx] * fi + prevTail[idx] * fo
                    seg[idx + 1] = seg[idx + 1] * fi + prevTail[idx + 1] * fo
                }
            }

            if xf > 0 {
                let tailStart = n * 2
                let tailEnd = (n + xf) * 2
                tail = Array(seg[tailStart..<tailEnd])
            }

            let block = Array(seg[0..<(n * 2)])
            try handler(o0, block)
            o0 += n
        }
    }

    /// Renders the full aligned stereo Float32 buffer into memory (suitable for tests and short clips).
    public static func renderStereo(
        session: RecordingSession,
        offsetSeconds: Double,
        rate: Double,
        totalFrames: Int,
        chunkFrames: Int? = nil,
        crossfadeFrames: Int = 240
    ) throws -> [Float] {
        var out: [Float] = []
        out.reserveCapacity(totalFrames * 2)
        try forEachChunk(
            session: session,
            offsetSeconds: offsetSeconds,
            rate: rate,
            totalFrames: totalFrames,
            chunkFrames: chunkFrames,
            crossfadeFrames: crossfadeFrames
        ) { _, block in
            out.append(contentsOf: block)
        }
        return out
    }

    /// Extracts mono Float32 tail audio (last `tailSeconds`) directly from the aligned session range.
    public static func renderMonoTail(
        session: RecordingSession,
        offsetSeconds: Double,
        rate: Double,
        clipDuration: Double,
        tailSeconds: Double
    ) throws -> [Float] {
        let sr = Double(session.sampleRate)
        let startClipSec = max(0.0, clipDuration - tailSeconds)
        let durSec = max(0.0, clipDuration - startClipSec)
        let frames = Int(round(durSec * sr))
        guard frames > 0 else { return [] }
        let s0 = Int(round((offsetSeconds + rate * startClipSec) * sr))
        return try session.readMono(start: s0, count: frames)
    }
}
