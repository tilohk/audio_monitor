import Accelerate
import Foundation

/// Runs once per display frame on the render thread. All buffers are preallocated.
final class Analyzer {
    let ring: RingBuffer
    var sampleRate: Double = 48_000 { didSet { mappedBandCount = -1 } }

    static let floorDb: Float = -120

    // MARK: Meter state (L, R)
    private(set) var peak = SIMD2<Float>(repeating: floorDb)   // displayed sample peak
    private(set) var hold = SIMD2<Float>(repeating: floorDb)   // peak hold marker
    private(set) var rms = SIMD2<Float>(repeating: floorDb)    // 300 ms RMS
    private(set) var clipped = false
    /// Stereo phase correlation over the RMS window, smoothed: +1 mono, 0 uncorrelated, -1 out of phase.
    private(set) var correlation: Float = 0
    private var holdTime = SIMD2<Double>(repeating: 0)
    private var clipUntil: Double = 0

    var peakReleaseDbPerSec: Float = 24
    var holdSeconds: Double = 1.5
    var rmsWindowSeconds: Double = 0.3

    // MARK: Spectrum state
    let fftSize = 4096
    private let log2n: vDSP_Length = 12
    private let setup: FFTSetup
    private let window: UnsafeMutablePointer<Float>
    private let mono: UnsafeMutablePointer<Float>
    private let re: UnsafeMutablePointer<Float>
    private let im: UnsafeMutablePointer<Float>
    private let power: UnsafeMutablePointer<Float> // dB per bin after conversion
    private var powerRef: Float

    static let maxBands = 2048
    let bands: UnsafeMutablePointer<Float> // displayed dB per band
    private(set) var bandCount = 0
    private var mappedBandCount = -1
    private var bandLo = [Int](), bandHi = [Int](), bandFrac = [Float](), bandNarrow = [Bool](), bandTilt = [Float]()

    var slopeDbPerOctave: Float = 4.5 { didSet { mappedBandCount = -1 } }
    var spectrumReleaseDbPerSec: Float = 50

    private(set) var isSilent = true

    init(ring: RingBuffer) {
        self.ring = ring
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        let n = fftSize
        window = .allocate(capacity: n)
        mono = .allocate(capacity: n)
        re = .allocate(capacity: n / 2)
        im = .allocate(capacity: n / 2)
        power = .allocate(capacity: n / 2)
        bands = .allocate(capacity: Self.maxBands)
        bands.initialize(repeating: Self.floorDb, count: Self.maxBands)
        mono.initialize(repeating: 0, count: n)

        // Hann window, with the 0.5 of the (L+R)/2 mono downmix folded in.
        vDSP_hann_window(window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        var half: Float = 0.5
        vDSP_vsmul(window, 1, &half, window, 1, vDSP_Length(n))
        // A full-scale sine then gives a bin magnitude of n/2 from vDSP_fft_zrip → 0 dBFS.
        powerRef = Float(n / 2) * Float(n / 2)
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
        [window, mono, re, im, power, bands].forEach { $0.deallocate() }
    }

    @inline(__always) private func db(_ x: Float) -> Float {
        x > 1e-6 ? 20 * log10f(x) : Self.floorDb
    }

    func update(dt: Float, now: Double, bandCount wanted: Int) {
        updateMeters(dt: dt, now: now)
        var bandsMax = Self.floorDb
        if wanted > 0 {
            bandsMax = updateSpectrum(dt: dt, count: min(wanted, Self.maxBands))
        } else {
            bandCount = 0
        }
        isSilent = max(peak.x, peak.y) < -100 && max(hold.x, hold.y) < -100 && bandsMax < -100
    }

    // MARK: Meters

    private func updateMeters(dt: Float, now: Double) {
        let raw = ring.takePeaks()
        if max(raw.x, raw.y) >= 0.99999 { clipUntil = now + 3 }
        clipped = now < clipUntil

        let newPeak = SIMD2(db(raw.x), db(raw.y))
        for c in 0..<2 {
            peak[c] = newPeak[c] >= peak[c] ? newPeak[c] : max(newPeak[c], peak[c] - peakReleaseDbPerSec * dt)
            if newPeak[c] >= hold[c] {
                hold[c] = newPeak[c]
                holdTime[c] = now
            } else if now - holdTime[c] > holdSeconds {
                hold[c] = max(peak[c], hold[c] - 40 * dt)
            }
        }

        let frames = Int(sampleRate * rmsWindowSeconds)
        var sumL: Float = 0, sumR: Float = 0, sumLR: Float = 0, count = 0
        ring.withLatest(frames: frames) { p, n in
            var a: Float = 0, b: Float = 0, c: Float = 0
            vDSP_svesq(p, 2, &a, vDSP_Length(n))
            vDSP_svesq(p + 1, 2, &b, vDSP_Length(n))
            vDSP_dotpr(p, 2, p + 1, 2, &c, vDSP_Length(n))
            sumL += a; sumR += b; sumLR += c; count += n
        }
        if count > 0 {
            rms = SIMD2(db(sqrtf(sumL / Float(count))), db(sqrtf(sumR / Float(count))))
        }
        // Below ~-80 dBFS the correlation is meaningless: drift back to neutral instead of jumping.
        let energy = sumL * sumR
        let target: Float = energy > Float(count * count) * 1e-16 ? min(1, max(-1, sumLR / sqrtf(energy))) : 0
        correlation += (target - correlation) * min(1, dt * 10)
    }

    // MARK: Spectrum

    private func rebuildBandMap(count: Int) {
        let half = fftSize / 2
        let binHz = Float(sampleRate) / Float(fftSize)
        bandLo = .init(repeating: 1, count: count)
        bandHi = .init(repeating: 1, count: count)
        bandFrac = .init(repeating: 0, count: count)
        bandNarrow = .init(repeating: false, count: count)
        bandTilt = .init(repeating: 0, count: count)
        for i in 0..<count {
            let f0 = 20 * powf(1000, Float(i) / Float(count))
            let f1 = 20 * powf(1000, Float(i + 1) / Float(count))
            let fc = sqrtf(f0 * f1)
            let b0 = f0 / binHz, b1 = f1 / binHz
            if b1 - b0 < 1 { // narrower than one FFT bin: interpolate
                let c = min(max(fc / binHz, 1), Float(half - 2))
                bandNarrow[i] = true
                bandLo[i] = Int(c)
                bandFrac[i] = c - Float(Int(c))
            } else { // wider: take the loudest bin
                let lo = min(max(1, Int(ceilf(b0))), half - 1)
                bandLo[i] = lo
                bandHi[i] = min(half - 1, max(lo, Int(floorf(b1))))
            }
            bandTilt[i] = slopeDbPerOctave * log2f(fc / 1000)
        }
        bands.update(repeating: Self.floorDb, count: count)
        mappedBandCount = count
    }

    private func updateSpectrum(dt: Float, count: Int) -> Float {
        let n = fftSize
        if count != mappedBandCount { rebuildBandMap(count: count) }
        bandCount = count

        // Latest n frames → mono (L+R); window applies the 0.5.
        var offset = 0
        ring.withLatest(frames: n) { p, cnt in
            vDSP_vadd(p, 2, p + 1, 2, mono + offset, 1, vDSP_Length(cnt))
            offset += cnt
        }
        guard offset == n else { return Self.floorDb } // not enough audio yet
        vDSP_vmul(mono, 1, window, 1, mono, 1, vDSP_Length(n))

        var split = DSPSplitComplex(realp: re, imagp: im)
        mono.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) {
            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2))
        }
        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
        im[0] = 0 // Nyquist is packed here; we don't display it
        vDSP_zvmags(&split, 1, power, 1, vDSP_Length(n / 2))
        var eps: Float = 1e-20
        vDSP_vsadd(power, 1, &eps, power, 1, vDSP_Length(n / 2))
        vDSP_vdbcon(power, 1, &powerRef, power, 1, vDSP_Length(n / 2), 0)

        let attack = min(1, dt * 60)
        let release = spectrumReleaseDbPerSec * dt
        var maxDb = Self.floorDb
        for i in 0..<count {
            var v: Float
            let lo = bandLo[i]
            if bandNarrow[i] {
                v = power[lo] + (power[lo + 1] - power[lo]) * bandFrac[i]
            } else {
                v = 0
                vDSP_maxv(power + lo, 1, &v, vDSP_Length(bandHi[i] - lo + 1))
            }
            v += bandTilt[i]
            let d = bands[i]
            let out = v > d ? d + (v - d) * attack : max(v, d - release)
            bands[i] = max(out, Self.floorDb)
            maxDb = max(maxDb, out)
        }
        return maxDb
    }
}
