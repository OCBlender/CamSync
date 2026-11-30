import Accelerate
import Foundation

/// Signal processing primitives implemented with Apple Accelerate / vDSP.
/// Faithfully ports the CamSync Python reference (`envelope`, `onset`, `ncc_search`, `bandlimit`, `fine_lag`).
public enum DSP {

    /// Smallest power of 2 >= `n` (minimum 2).
    public static func nextPow2(_ n: Int) -> Int {
        guard n > 1 else { return 2 }
        var p = 1
        while p < n { p <<= 1 }
        return p
    }

    // MARK: - Streaming Butterworth Band-pass Filter (200–4000 Hz)

    /// Cascaded 2nd-order Butterworth high-pass + 2nd-order Butterworth low-pass biquad filter.
    /// Maintains state across chunks so long streams have zero boundary artifacts.
    public final class BandpassFilter {
        private var setup: vDSP_biquad_SetupD?
        private var delay: [Double]

        public init(sampleRate: Double, lowHz: Double = 200.0, highHz: Double = 4000.0) {
            let q = 1.0 / sqrt(2.0) // 2nd-order Butterworth

            // Section 1: High-pass at lowHz
            let w0h = 2.0 * Double.pi * lowHz / sampleRate
            let cosH = cos(w0h)
            let alphaH = sin(w0h) / (2.0 * q)
            let a0h = 1.0 + alphaH
            let hpB0 = ((1.0 + cosH) / 2.0) / a0h
            let hpB1 = (-(1.0 + cosH)) / a0h
            let hpB2 = ((1.0 + cosH) / 2.0) / a0h
            let hpA1 = (-2.0 * cosH) / a0h
            let hpA2 = (1.0 - alphaH) / a0h

            // Section 2: Low-pass at highHz
            let w0l = 2.0 * Double.pi * highHz / sampleRate
            let cosL = cos(w0l)
            let alphaL = sin(w0l) / (2.0 * q)
            let a0l = 1.0 + alphaL
            let lpB0 = ((1.0 - cosL) / 2.0) / a0l
            let lpB1 = (1.0 - cosL) / a0l
            let lpB2 = ((1.0 - cosL) / 2.0) / a0l
            let lpA1 = (-2.0 * cosL) / a0l
            let lpA2 = (1.0 - alphaL) / a0l

            let coeffs: [Double] = [
                hpB0, hpB1, hpB2, hpA1, hpA2,
                lpB0, lpB1, lpB2, lpA1, lpA2,
            ]
            self.setup = vDSP_biquad_CreateSetupD(coeffs, 2)
            self.delay = [Double](repeating: 0, count: 2 * 2 + 2)
        }

        deinit {
            if let setup {
                vDSP_biquad_DestroySetupD(setup)
            }
        }

        public func process(_ input: [Float]) -> [Float] {
            guard !input.isEmpty, let setup else { return input }
            let n = input.count
            var x = [Double](repeating: 0, count: n)
            vDSP_vspdp(input, 1, &x, 1, vDSP_Length(n))
            var y = [Double](repeating: 0, count: n)
            vDSP_biquadD(setup, &delay, x, 1, &y, 1, vDSP_Length(n))
            var out = [Float](repeating: 0, count: n)
            vDSP_vdpsp(y, 1, &out, 1, vDSP_Length(n))
            return out
        }
    }

    // MARK: - Coarse Energy Envelope & Log-Onset

    /// Applies 200–4000 Hz band-pass and computes mean-square energy per `hop` samples (80 @ 16 kHz = 200 fps).
    public static func energyEnvelope(
        samples: [Float],
        sampleRate: Double = 16000.0,
        hop: Int = 80,
        lowHz: Double = 200.0,
        highHz: Double = 4000.0
    ) -> [Double] {
        guard samples.count >= hop, hop > 0 else { return [] }
        let filter = BandpassFilter(sampleRate: sampleRate, lowHz: lowHz, highHz: highHz)
        let filtered = filter.process(samples)
        let nHops = filtered.count / hop
        var env = [Double](repeating: 0, count: nHops)
        for h in 0..<nHops {
            let base = h * hop
            var sumSq: Double = 0
            for j in 0..<hop {
                let v = Double(filtered[base + j])
                sumSq += v * v
            }
            env[h] = sumSq / Double(hop)
        }
        return env
    }

    /// Energy envelope -> log-onset strength (level-invariant), matching Python `onset(e)`.
    public static func onset(_ e: [Double]) -> [Double] {
        let n = e.count
        guard n >= 2 else { return [Double](repeating: 0, count: n) }

        let floorVal = percentile(e, p: 10.0) * 0.1 + 1e-14
        var f = [Double](repeating: 0, count: n)
        for i in 0..<n {
            f[i] = log(e[i] + floorVal)
        }

        var d = [Double](repeating: 0, count: n)
        for i in 1..<n {
            let diff = f[i] - f[i - 1]
            d[i] = diff > 0 ? diff : 0.0
        }

        // 3-tap boxcar moving average (mode="same")
        var out = [Double](repeating: 0, count: n)
        let third = 1.0 / 3.0
        for i in 0..<n {
            let prev = i > 0 ? d[i - 1] : 0.0
            let curr = d[i]
            let next = i + 1 < n ? d[i + 1] : 0.0
            out[i] = (prev + curr + next) * third
        }
        return out
    }

    // MARK: - Double-Precision Real FFT Helpers (vDSP)

    /// Zero-pads `x` to `nfft` (power of 2) and computes forward real FFT in vDSP split-complex format.
    /// Note: vDSP forward `vDSP_fft_zripD` is scaled by 2x relative to standard DFT.
    private static func forwardRealFFT(_ x: [Double], nfft: Int, setup: FFTSetupD) -> (real: [Double], imag: [Double]) {
        let halfN = nfft / 2
        let log2n = vDSP_Length(log2(Double(nfft)).rounded())
        var real = [Double](repeating: 0, count: halfN)
        var imag = [Double](repeating: 0, count: halfN)

        let copyN = min(x.count, nfft)
        let pairCount = copyN / 2
        for i in 0..<pairCount {
            real[i] = x[2 * i]
            imag[i] = x[2 * i + 1]
        }
        if copyN & 1 == 1 {
            real[pairCount] = x[copyN - 1]
        }

        real.withUnsafeMutableBufferPointer { rBuf in
            imag.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPDoubleSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                vDSP_fft_zripD(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
            }
        }
        return (real, imag)
    }

    /// Computes inverse real FFT from vDSP split-complex format, applying `scale` to each output element.
    private static func inverseRealFFT(real: inout [Double], imag: inout [Double], nfft: Int, scale: Double, setup: FFTSetupD) -> [Double] {
        let halfN = nfft / 2
        let log2n = vDSP_Length(log2(Double(nfft)).rounded())

        real.withUnsafeMutableBufferPointer { rBuf in
            imag.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPDoubleSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                vDSP_fft_zripD(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Inverse))
            }
        }

        var out = [Double](repeating: 0, count: nfft)
        for i in 0..<halfN {
            out[2 * i] = real[i] * scale
            out[2 * i + 1] = imag[i] * scale
        }
        return out
    }

    /// Computes valid cross-correlation `corr[k] = sum_{j=0}^{m-1} s[k+j] * c[j]` for `k = 0...(n-m)` via FFT.
    public static func fftCrossCorrelate(signal s: [Double], template c: [Double]) -> [Double] {
        let n = s.count
        let m = c.count
        guard n >= m, m > 0 else { return [] }

        let nfft = max(4, nextPow2(n + m))
        let halfN = nfft / 2
        let log2n = vDSP_Length(log2(Double(nfft)).rounded())
        guard let setup = vDSP_create_fftsetupD(log2n, FFTRadix(kFFTRadix2)) else { return [] }
        defer { vDSP_destroy_fftsetupD(setup) }

        var (sR, sI) = forwardRealFFT(s, nfft: nfft, setup: setup)
        var (cR, cI) = forwardRealFFT(c, nfft: nfft, setup: setup)

        var outR = [Double](repeating: 0, count: halfN)
        var outI = [Double](repeating: 0, count: halfN)

        // S * conj(C): for k = 1..<halfN, (sR + i sI) * (cR - i cI)
        // vDSP_zvmulD with conjugate = -1 conjugates the FIRST operand (C).
        cR.withUnsafeMutableBufferPointer { cRBuf in
            cI.withUnsafeMutableBufferPointer { cIBuf in
                sR.withUnsafeMutableBufferPointer { sRBuf in
                    sI.withUnsafeMutableBufferPointer { sIBuf in
                        outR.withUnsafeMutableBufferPointer { oRBuf in
                            outI.withUnsafeMutableBufferPointer { oIBuf in
                                var cSplit = DSPDoubleSplitComplex(realp: cRBuf.baseAddress!, imagp: cIBuf.baseAddress!)
                                var sSplit = DSPDoubleSplitComplex(realp: sRBuf.baseAddress!, imagp: sIBuf.baseAddress!)
                                var oSplit = DSPDoubleSplitComplex(realp: oRBuf.baseAddress!, imagp: oIBuf.baseAddress!)
                                vDSP_zvmulD(&cSplit, 1, &sSplit, 1, &oSplit, 1, vDSP_Length(halfN), -1)
                            }
                        }
                    }
                }
            }
        }
        // DC (realp[0]) and Nyquist (imagp[0]) are purely real packed into index 0.
        outR[0] = sR[0] * cR[0]
        outI[0] = sI[0] * cI[0]

        // Forward scaled by 2x each -> product scaled by 4x; inverse scaled by N -> divide by 4*N.
        let full = inverseRealFFT(real: &outR, imag: &outI, nfft: nfft, scale: 1.0 / (4.0 * Double(nfft)), setup: setup)
        return Array(full[0..<(n - m + 1)])
    }

    // MARK: - FFT Band-Limit

    /// Zero-phase FFT brick-wall band-pass filter (`lo`..`hi` Hz), matching Python `bandlimit`.
    public static func bandlimit(_ x: [Double], sampleRate: Double = 48000.0, lo: Double = 200.0, hi: Double = 4000.0) -> [Double] {
        let n = x.count
        guard n > 0 else { return [] }

        let nfft = max(4, nextPow2(n))
        let halfN = nfft / 2
        let log2n = vDSP_Length(log2(Double(nfft)).rounded())
        guard let setup = vDSP_create_fftsetupD(log2n, FFTRadix(kFFTRadix2)) else { return x }
        defer { vDSP_destroy_fftsetupD(setup) }

        var (r, i) = forwardRealFFT(x, nfft: nfft, setup: setup)
        let df = sampleRate / Double(nfft)

        // DC (freq = 0)
        if 0.0 < lo || 0.0 > hi { r[0] = 0.0 }
        // Nyquist (freq = sampleRate / 2)
        let nyq = sampleRate * 0.5
        if nyq < lo || nyq > hi { i[0] = 0.0 }

        for k in 1..<halfN {
            let f = Double(k) * df
            if f < lo || f > hi {
                r[k] = 0.0
                i[k] = 0.0
            }
        }

        // Forward scaled by 2x, inverse by N -> divide by 2*N.
        let full = inverseRealFFT(real: &r, imag: &i, nfft: nfft, scale: 1.0 / (2.0 * Double(nfft)), setup: setup)
        return Array(full[0..<n])
    }

    // MARK: - Coarse NCC Search

    public struct NCCPeak: Equatable, Sendable {
        public let index: Int
        public let value: Double

        public init(index: Int, value: Double) {
            self.index = index
            self.value = value
        }
    }

    /// Searches for `clip` onset curve inside `session` onset curve using sliding-window normalized
    /// cross-correlation, allowing partial overlap at session edges.
    /// Faithfully ports Python `ncc_search`.
    public static func nccSearch(
        clip c: [Double],
        session s: [Double],
        fps: Double = 200.0,
        minOverlap: Double = 0.5,
        topK: Int = 3
    ) -> (peaks: [NCCPeak], ratio: Double) {
        let m = c.count
        guard m > 0 else { return ([NCCPeak(index: 0, value: 0.0)], 0.0) }

        let pad = Int(Double(m) * (1.0 - minOverlap))
        var s2 = [Double](repeating: 0, count: pad + s.count + pad)
        if !s.isEmpty {
            s2.replaceSubrange(pad..<(pad + s.count), with: s)
        }
        let n = s2.count
        guard n >= m else { return ([NCCPeak(index: 0, value: 0.0)], 0.0) }

        var meanC: Double = 0
        vDSP_meanvD(c, 1, &meanC, vDSP_Length(m))
        var c0 = [Double](repeating: 0, count: m)
        var negMean = -meanC
        vDSP_vsaddD(c, 1, &negMean, &c0, 1, vDSP_Length(m))
        var sumSqC: Double = 0
        vDSP_svesqD(c0, 1, &sumSqC, vDSP_Length(m))
        let cn = sqrt(sumSqC) + 1e-12

        let corr = fftCrossCorrelate(signal: s2, template: c0)
        let outLen = n - m + 1

        // Prefix sums for sliding window mean and variance
        var cs = [Double](repeating: 0, count: n + 1)
        var cs2 = [Double](repeating: 0, count: n + 1)
        for i in 0..<n {
            let v = s2[i]
            cs[i + 1] = cs[i] + v
            cs2[i + 1] = cs2[i] + v * v
        }

        let invM = 1.0 / Double(m)
        var std = [Double](repeating: 0, count: outLen)
        var posStds: [Double] = []
        posStds.reserveCapacity(outLen)
        for i in 0..<outLen {
            let ws = cs[i + m] - cs[i]
            let wq = cs2[i + m] - cs2[i]
            let variance = wq - ws * ws * invM
            let sd = variance > 0 ? sqrt(variance) : 0.0
            std[i] = sd
            if sd > 0 {
                posStds.append(sd)
            }
        }

        let medStd = posStds.isEmpty ? 1.0 : median(posStds)
        let threshold = 1e-3 * medStd

        var ncc = [Double](repeating: 0, count: outLen)
        for i in 0..<outLen {
            if std[i] > threshold {
                ncc[i] = corr[i] / (cn * std[i] + 1e-12)
            }
        }

        let excl = Int(fps) // ±1 second exclusion
        var work = ncc
        var peaks: [NCCPeak] = []
        peaks.reserveCapacity(topK)

        for _ in 0..<topK {
            var bestVal = -Double.infinity
            var bestIdx = 0
            for i in 0..<outLen {
                if work[i] > bestVal {
                    bestVal = work[i]
                    bestIdx = i
                }
            }
            peaks.append(NCCPeak(index: bestIdx - pad, value: bestVal))
            let lo = max(0, bestIdx - excl)
            let hi = min(outLen, bestIdx + excl)
            for i in lo..<hi {
                work[i] = -1.0
            }
        }

        let secondVal = peaks.count > 1 ? peaks[1].value : 0.0
        let ratio = peaks[0].value / max(secondVal, 1e-3)
        return (peaks, ratio)
    }

    // MARK: - Fine Sample-Accurate Lag

    /// Finds `clip` inside `session` at sample precision (48 kHz) with 200–4000 Hz band-limit
    /// and `abs()` peak selection for polarity invariance.
    /// Faithfully ports Python `fine_lag`.
    public static func fineLag(
        clip cIn: [Float],
        session sIn: [Float],
        sampleRate: Double = 48000.0
    ) -> (lag: Int, correlation: Double) {
        let m = cIn.count
        let n = sIn.count
        guard m > 0, n >= m else { return (0, 0.0) }

        var cD = [Double](repeating: 0, count: m)
        vDSP_vspdp(cIn, 1, &cD, 1, vDSP_Length(m))
        var sD = [Double](repeating: 0, count: n)
        vDSP_vspdp(sIn, 1, &sD, 1, vDSP_Length(n))

        var c = bandlimit(cD, sampleRate: sampleRate, lo: 200.0, hi: 4000.0)
        let s = bandlimit(sD, sampleRate: sampleRate, lo: 200.0, hi: 4000.0)

        var meanC: Double = 0
        vDSP_meanvD(c, 1, &meanC, vDSP_Length(m))
        var negMean = -meanC
        vDSP_vsaddD(c, 1, &negMean, &c, 1, vDSP_Length(m))

        var sumSqC: Double = 0
        vDSP_svesqD(c, 1, &sumSqC, vDSP_Length(m))
        let normC = sqrt(sumSqC)

        let corr = fftCrossCorrelate(signal: s, template: c)
        let outLen = n - m + 1

        var cs2 = [Double](repeating: 0, count: n + 1)
        for i in 0..<n {
            let v = s[i]
            cs2[i + 1] = cs2[i] + v * v
        }

        var bestIdx = 0
        var bestAbs = -1.0
        var bestVal = 0.0
        for i in 0..<outLen {
            let winEnergy = max(cs2[i + m] - cs2[i], 1e-20)
            let val = corr[i] / (normC * sqrt(winEnergy) + 1e-20)
            let av = abs(val)
            if av > bestAbs {
                bestAbs = av
                bestVal = val
                bestIdx = i
            }
        }
        return (bestIdx, bestVal)
    }

    // MARK: - Statistics Helpers

    public static func percentile(_ values: [Double], p: Double) -> Double {
        guard !values.isEmpty else { return 0.0 }
        let sorted = values.sorted()
        if sorted.count == 1 { return sorted[0] }
        let rank = (p / 100.0) * Double(sorted.count - 1)
        let lo = Int(floor(rank))
        let hi = min(sorted.count - 1, lo + 1)
        let frac = rank - Double(lo)
        return sorted[lo] * (1.0 - frac) + sorted[hi] * frac
    }

    public static func median(_ values: [Double]) -> Double {
        percentile(values, p: 50.0)
    }
}
