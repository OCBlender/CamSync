import Accelerate
import Foundation

/// EBU R128 / ITU-R BS.1770-4 integrated loudness meter (K-weighting + 400 ms gated blocks).
public final class LoudnessMeter {
    public let sampleRate: Double
    public let channels: Int

    private let stepSamples: Int      // 100 ms (75% overlap step)
    private let blockSubBlocks = 4    // 4 x 100 ms = 400 ms gating block
    private var setups: [vDSP_biquad_SetupD] = []
    private var delays: [[Double]] = []

    // Streaming accumulator for the current 100 ms sub-block
    private var subBlockAccum: [Double]
    private var subBlockCount: Int = 0
    // Per 100 ms sub-block weighted sum of squares (across all channels)
    private var subBlockEnergies: [Double] = []

    public init(sampleRate: Double = 48000.0, channels: Int = 2) {
        self.sampleRate = sampleRate
        self.channels = max(1, min(channels, 2))
        self.stepSamples = max(1, Int(round(0.1 * sampleRate)))
        self.subBlockAccum = [Double](repeating: 0, count: self.channels)

        let coeffs = Self.kWeightingCoefficients(sampleRate: sampleRate)
        for _ in 0..<self.channels {
            if let setup = vDSP_biquad_CreateSetupD(coeffs, 2) {
                setups.append(setup)
            }
            delays.append([Double](repeating: 0, count: 2 * 2 + 2))
        }
    }

    deinit {
        for s in setups {
            vDSP_biquad_DestroySetupD(s)
        }
    }

    /// Feeds interleaved Float32 samples (length must be a multiple of `channels`).
    public func process(interleaved: [Float]) {
        let frames = interleaved.count / channels
        guard frames > 0, setups.count == channels else { return }

        // De-interleave, K-weight filter each channel, and accumulate 100 ms sub-block energies
        var filtered = [[Double]](repeating: [Double](repeating: 0, count: frames), count: channels)
        for ch in 0..<channels {
            var x = [Double](repeating: 0, count: frames)
            if channels == 1 {
                vDSP_vspdp(interleaved, 1, &x, 1, vDSP_Length(frames))
            } else {
                for i in 0..<frames {
                    x[i] = Double(interleaved[i * channels + ch])
                }
            }
            vDSP_biquadD(setups[ch], &delays[ch], x, 1, &filtered[ch], 1, vDSP_Length(frames))
        }

        var idx = 0
        while idx < frames {
            let need = stepSamples - subBlockCount
            let take = min(need, frames - idx)
            let end = idx + take

            for ch in 0..<channels {
                var sumSq: Double = 0
                filtered[ch].withUnsafeBufferPointer { buf in
                    vDSP_svesqD(buf.baseAddress!.advanced(by: idx), 1, &sumSq, vDSP_Length(take))
                }
                subBlockAccum[ch] += sumSq
            }

            subBlockCount += take
            idx = end

            if subBlockCount == stepSamples {
                // Channel weights: 1.0 for L and R (and mono) per ITU-R BS.1770-4
                var weightedSum = 0.0
                for ch in 0..<channels {
                    weightedSum += subBlockAccum[ch]
                    subBlockAccum[ch] = 0.0
                }
                subBlockEnergies.append(weightedSum)
                subBlockCount = 0
            }
        }
    }

    /// Returns EBU R128 integrated loudness in LUFS, or `nil` if below absolute gate (-70 LUFS) / too short.
    public func integratedLUFS() -> Double? {
        guard subBlockEnergies.count >= blockSubBlocks else { return nil }
        let blockSamples = Double(stepSamples * blockSubBlocks)
        let blockCount = subBlockEnergies.count - blockSubBlocks + 1

        var blockMeanSq = [Double]()
        blockMeanSq.reserveCapacity(blockCount)
        var blockLoudness = [Double]()
        blockLoudness.reserveCapacity(blockCount)

        // Stage 1: Absolute gate (-70 LUFS)
        var absGatedSum = 0.0
        var absGatedCount = 0

        for j in 0..<blockCount {
            let e = subBlockEnergies[j] + subBlockEnergies[j + 1] + subBlockEnergies[j + 2] + subBlockEnergies[j + 3]
            let z = e / blockSamples
            let l = z > 0 ? (-0.691 + 10.0 * log10(z)) : -Double.infinity
            blockMeanSq.append(z)
            blockLoudness.append(l)

            if l > -70.0 {
                absGatedSum += z
                absGatedCount += 1
            }
        }

        guard absGatedCount > 0, absGatedSum > 0 else { return nil }

        // Stage 2: Relative gate (-10 LU below ungated average of absolute-gated blocks)
        let gammaR = -0.691 + 10.0 * log10(absGatedSum / Double(absGatedCount)) - 10.0

        var relGatedSum = 0.0
        var relGatedCount = 0
        for j in 0..<blockCount {
            if blockLoudness[j] > -70.0 && blockLoudness[j] > gammaR {
                relGatedSum += blockMeanSq[j]
                relGatedCount += 1
            }
        }

        guard relGatedCount > 0, relGatedSum > 0 else { return nil }
        return -0.691 + 10.0 * log10(relGatedSum / Double(relGatedCount))
    }

    /// ITU-R BS.1770-4 K-weighting biquad coefficients (Stage 1 high-shelf + Stage 2 RLB high-pass).
    /// Exact reference coefficients at 48 kHz; bilinear-transformed analytical design for other sample rates.
    public static func kWeightingCoefficients(sampleRate: Double) -> [Double] {
        if abs(sampleRate - 48000.0) < 1.0 {
            return [
                // Stage 1: Pre-filter (high shelf)
                1.53512485958697, -2.69169618940638, 1.19839281085285,
                -1.69065929318241, 0.73248077421585,
                // Stage 2: RLB high-pass
                1.0, -2.0, 1.0,
                -1.99004745483398, 0.99007225036621,
            ]
        }

        // Analytical design for arbitrary sample rates (Mansbridge / ITU-R BS.1770-4)
        let db = 3.999843853973347
        let f0 = 1681.974450955533
        let q = 0.7071752369554196
        let k1 = tan(Double.pi * f0 / sampleRate)
        let vh = pow(10.0, db / 20.0)
        let vb = pow(vh, 0.4996667741545416)
        let a0_1 = 1.0 + k1 / q + k1 * k1
        let b0_1 = (vh + vb * k1 / q + k1 * k1) / a0_1
        let b1_1 = 2.0 * (k1 * k1 - vh) / a0_1
        let b2_1 = (vh - vb * k1 / q + k1 * k1) / a0_1
        let a1_1 = 2.0 * (k1 * k1 - 1.0) / a0_1
        let a2_1 = (1.0 - k1 / q + k1 * k1) / a0_1

        let f0_2 = 38.13547087602444
        let q2 = 0.5003270373238773
        let k2 = tan(Double.pi * f0_2 / sampleRate)
        let a0_2 = 1.0 + k2 / q2 + k2 * k2
        let a1_2 = 2.0 * (k2 * k2 - 1.0) / a0_2
        let a2_2 = (1.0 - k2 / q2 + k2 * k2) / a0_2

        return [
            b0_1, b1_1, b2_1, a1_1, a2_1,
            1.0, -2.0, 1.0, a1_2, a2_2,
        ]
    }

    /// Convenience helper to measure integrated loudness of a WAV or media file.
    public static func measureFile(url: URL) async throws -> Double? {
        if url.pathExtension.lowercased() == "wav", let wav = try? WAVReader(url: url) {
            let meter = LoudnessMeter(sampleRate: Double(wav.sampleRate), channels: min(wav.channels, 2))
            let chunkFrames = wav.sampleRate * 4
            var pos = 0
            while pos < wav.frameCount {
                let n = min(chunkFrames, wav.frameCount - pos)
                let raw = try wav.read(start: pos, count: n)
                if wav.channels <= 2 {
                    meter.process(interleaved: raw)
                } else {
                    let frames = raw.count / wav.channels
                    var stereo = [Float](repeating: 0, count: frames * 2)
                    for i in 0..<frames {
                        stereo[i * 2] = raw[i * wav.channels]
                        stereo[i * 2 + 1] = raw[i * wav.channels + 1]
                    }
                    meter.process(interleaved: stereo)
                }
                pos += n
            }
            return meter.integratedLUFS()
        }

        let (samples, channels) = try await AudioDecoder.decodeStereoInterleaved(url: url, sampleRate: 48000.0)
        let meter = LoudnessMeter(sampleRate: 48000.0, channels: channels)
        meter.process(interleaved: samples)
        return meter.integratedLUFS()
    }
}
