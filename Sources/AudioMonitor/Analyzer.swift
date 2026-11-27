import Accelerate
import Foundation

/// Runs once per display frame on the render thread. All buffers are preallocated.
final class Analyzer {
    let ring: RingBuffer
    var sampleRate: Double = 48_000 { didSet { spectrumMap.invalidate(); spectrogramMap.invalidate() } }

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
    let bands: UnsafeMutablePointer<Float> // displayed dB per band (spectrum, smoothed)
    private(set) var bandCount = 0
    private var spectrumMap = BandMap()

    var slopeDbPerOctave: Float = 4.5 { didSet { spectrumMap.invalidate(); spectrogramMap.invalidate() } }
    var spectrumReleaseDbPerSec: Float = 50

    // MARK: Spectrogram state
    static let maxSpectrogramRows = 1024
    /// Latest spectrogram column, one byte per row (low → high frequency), 0…255 over the dB range.
    let spectrogramColumn: UnsafeMutablePointer<UInt8>
    private(set) var spectrogramRows = 0
    private var spectrogramMap = BandMap()
    var spectrogramMinDb: Float = -90
    var spectrogramMaxDb: Float = 0

    // MARK: Oscilloscope state
    static let maxScopeFrames = 1 << 15
    /// Contiguous interleaved stereo copy of the latest audio; display starts at `scopeStart`.
    let scopeBuffer: UnsafeMutablePointer<Float>
    private(set) var scopeStart = 0
    private(set) var scopeFrames = 0
    /// Align the display to a rising zero crossing of the mid signal (stable periodic waveforms).
    var scopeTrigger = true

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
        spectrogramColumn = .allocate(capacity: Self.maxSpectrogramRows)
        spectrogramColumn.initialize(repeating: 0, count: Self.maxSpectrogramRows)
        scopeBuffer = .allocate(capacity: Self.maxScopeFrames * 2)
        scopeBuffer.initialize(repeating: 0, count: Self.maxScopeFrames * 2)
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
        spectrogramColumn.deallocate()
        scopeBuffer.deallocate()
    }

    @inline(__always) private func db(_ x: Float) -> Float {
        x > 1e-6 ? 20 * log10f(x) : Self.floorDb
    }

    /// `bandCount`: spectrum bars to compute (0 = spectrum hidden).
    /// `spectrogramRows`: rows of the spectrogram column to compute (0 = spectrogram hidden).
    /// `scopeFrames`: oscilloscope window in frames (0 = oscilloscope hidden).
    func update(dt: Float, now: Double, bandCount wanted: Int, spectrogramRows rows: Int = 0, scopeFrames window: Int = 0) {
        if window > 0 { updateScope(window: window) } else { scopeFrames = 0 }
        updateMeters(dt: dt, now: now)
        bandCount = min(wanted, Self.maxBands)
        spectrogramRows = min(rows, Self.maxSpectrogramRows)
        var bandsMax = Self.floorDb
        if (bandCount > 0 || spectrogramRows > 0) && computePowerSpectrum() {
            if bandCount > 0 { bandsMax = updateSpectrum(dt: dt) }
            if spectrogramRows > 0 { updateSpectrogramColumn() }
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

    // MARK: Oscilloscope

    private func updateScope(window requested: Int) {
        let window = min(requested, Self.maxScopeFrames / 2)
        // Search back far enough to find a crossing of a 20 Hz wave, but never more than the buffer holds.
        let search = scopeTrigger ? min(Self.maxScopeFrames - window, max(window, Int(sampleRate / 20))) : 0
        var copied = 0
        ring.withLatest(frames: window + search) { p, n in
            (scopeBuffer + copied * 2).update(from: p, count: n * 2)
            copied += n
        }
        guard copied >= window else { scopeFrames = 0; return } // not enough audio yet
        scopeFrames = window
        let latestStart = copied - window
        scopeStart = latestStart
        guard scopeTrigger, latestStart > 16 else { return }

        // Peak of the searched region sets a small hysteresis so noise cannot trigger.
        var peak: Float = 0
        vDSP_maxmgv(scopeBuffer, 1, &peak, vDSP_Length(copied * 2))
        let threshold = 0.02 * peak
        @inline(__always) func mid(_ i: Int) -> Float { scopeBuffer[2 * i] + scopeBuffer[2 * i + 1] }

        // Latest rising zero crossing whose full window still fits before the newest sample.
        var i = latestStart
        while i > 16 {
            if mid(i - 1) < 0 && mid(i) >= 0 {
                var armed = false
                for k in (i - 16)..<i where mid(k) < -threshold { armed = true; break }
                if armed { scopeStart = i; return }
            }
            i -= 1
        }
    }

    // MARK: Spectrum

    /// One FFT of the latest 4096 frames → `power` (dB per bin). False until enough audio exists.
    private func computePowerSpectrum() -> Bool {
        let n = fftSize
        // Latest n frames → mono (L+R); window applies the 0.5.
        var offset = 0
        ring.withLatest(frames: n) { p, cnt in
            vDSP_vadd(p, 2, p + 1, 2, mono + offset, 1, vDSP_Length(cnt))
            offset += cnt
        }
        guard offset == n else { return false }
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
        return true
    }

    private func updateSpectrum(dt: Float) -> Float {
        let count = bandCount
        if spectrumMap.count != count {
            spectrumMap.build(count: count, sampleRate: sampleRate, fftSize: fftSize, slope: slopeDbPerOctave)
            bands.update(repeating: Self.floorDb, count: count)
        }
        let attack = min(1, dt * 60)
        let release = spectrumReleaseDbPerSec * dt
        var maxDb = Self.floorDb
        for i in 0..<count {
            let v = spectrumMap.value(i, power)
            let d = bands[i]
            let out = v > d ? d + (v - d) * attack : max(v, d - release)
            bands[i] = max(out, Self.floorDb)
            maxDb = max(maxDb, out)
        }
        return maxDb
    }

    /// Unsmoothed: the spectrogram's own time axis does the "smoothing".
    private func updateSpectrogramColumn() {
        let rows = spectrogramRows
        if spectrogramMap.count != rows {
            spectrogramMap.build(count: rows, sampleRate: sampleRate, fftSize: fftSize, slope: slopeDbPerOctave)
        }
        let scale = 255 / (spectrogramMaxDb - spectrogramMinDb)
        for i in 0..<rows {
            let v = (spectrogramMap.value(i, power) - spectrogramMinDb) * scale
            spectrogramColumn[i] = UInt8(min(255, max(0, v)))
        }
    }
}

/// Maps FFT bins to log-spaced bands from 20 Hz to 20 kHz (with spectral tilt).
private struct BandMap {
    private(set) var count = -1
    private var lo = [Int](), hi = [Int](), frac = [Float](), narrow = [Bool](), tilt = [Float]()

    mutating func invalidate() { count = -1 }

    mutating func build(count: Int, sampleRate: Double, fftSize: Int, slope: Float) {
        let half = fftSize / 2
        let binHz = Float(sampleRate) / Float(fftSize)
        lo = .init(repeating: 1, count: count)
        hi = .init(repeating: 1, count: count)
        frac = .init(repeating: 0, count: count)
        narrow = .init(repeating: false, count: count)
        tilt = .init(repeating: 0, count: count)
        for i in 0..<count {
            let f0 = 20 * powf(1000, Float(i) / Float(count))
            let f1 = 20 * powf(1000, Float(i + 1) / Float(count))
            let fc = sqrtf(f0 * f1)
            let b0 = f0 / binHz, b1 = f1 / binHz
            if b1 - b0 < 1 { // narrower than one FFT bin: interpolate
                let c = min(max(fc / binHz, 1), Float(half - 2))
                narrow[i] = true
                lo[i] = Int(c)
                frac[i] = c - Float(Int(c))
            } else { // wider: take the loudest bin
                let l = min(max(1, Int(ceilf(b0))), half - 1)
                lo[i] = l
                hi[i] = min(half - 1, max(l, Int(floorf(b1))))
            }
            tilt[i] = slope * log2f(fc / 1000)
        }
        self.count = count
    }

    @inline(__always)
    func value(_ i: Int, _ power: UnsafeMutablePointer<Float>) -> Float {
        let l = lo[i]
        var v: Float
        if narrow[i] {
            v = power[l] + (power[l + 1] - power[l]) * frac[i]
        } else {
            v = 0
            vDSP_maxv(power + l, 1, &v, vDSP_Length(hi[i] - l + 1))
        }
        return v + tilt[i]
    }
}
