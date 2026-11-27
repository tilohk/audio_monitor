import Foundation

/// Scrolling waveform history: a ring of columns, each holding peak, RMS and a color derived from
/// how the column's energy splits between lows (< 200 Hz), mids and highs (> 2.5 kHz).
///
/// Fed from the ring buffer on the render thread: each frame processes only the samples that
/// arrived since the previous frame (~800 at 60 fps), so the cost is a few µs. No allocation.
final class WaveformHistory {
    static let columnCount = 1024

    let peak = UnsafeMutablePointer<Float>.allocate(capacity: columnCount)
    let rms = UnsafeMutablePointer<Float>.allocate(capacity: columnCount)
    let color = UnsafeMutablePointer<SIMD3<Float>>.allocate(capacity: columnCount)
    /// Next column to write = oldest column.
    private(set) var head = 0

    var seconds: Double = 10

    // Band colors (low / mid / high) and perceptual weights: lows carry far more energy in music,
    // so mids and highs are boosted or almost everything would look red.
    static let lowColor = SIMD3<Float>(1.00, 0.22, 0.20)
    static let midColor = SIMD3<Float>(0.30, 0.95, 0.40)
    static let highColor = SIMD3<Float>(0.30, 0.55, 1.00)
    private let weights = SIMD3<Float>(1, 2, 4)

    private var readPos = -1
    private var sampleRate: Double = 0
    private var lowpass = Biquad(), highpass = Biquad()

    // Current (unfinished) column
    private var count = 0
    private var columnPeak: Float = 0
    private var columnSquares: Float = 0
    private var bandEnergy = SIMD3<Float>.zero

    init() {
        peak.initialize(repeating: 0, count: Self.columnCount)
        rms.initialize(repeating: 0, count: Self.columnCount)
        color.initialize(repeating: .zero, count: Self.columnCount)
    }

    deinit {
        peak.deallocate()
        rms.deallocate()
        color.deallocate()
    }

    func update(ring: RingBuffer, sampleRate rate: Double) {
        if rate != sampleRate {
            sampleRate = rate
            lowpass = Biquad.lowpass(frequency: 200, sampleRate: rate)
            highpass = Biquad.highpass(frequency: 2500, sampleRate: rate)
        }
        let end = ring.framesWritten
        if readPos < 0 || readPos > end { readPos = end }
        let columnFrames = max(1, Int(sampleRate * seconds / Double(Self.columnCount)))

        ring.withFrames(from: readPos, to: end) { p, n in
            for i in 0..<n {
                let l = p[2 &* i], r = p[2 &* i &+ 1]
                let m = 0.5 * (l + r)
                columnPeak = max(columnPeak, max(abs(l), abs(r)))
                columnSquares += 0.5 * (l * l + r * r)
                let lo = lowpass.process(m)
                let hi = highpass.process(m)
                let mid = m - lo - hi
                bandEnergy += SIMD3(lo * lo, mid * mid, hi * hi)
                count &+= 1
                if count >= columnFrames { finishColumn() }
            }
        }
        readPos = end
    }

    private func finishColumn() {
        peak[head] = columnPeak
        rms[head] = (columnSquares / Float(count)).squareRoot()
        let a = SIMD3(bandEnergy.x.squareRoot(), bandEnergy.y.squareRoot(), bandEnergy.z.squareRoot()) * weights
        let sum = a.x + a.y + a.z
        if sum > 1e-9 {
            let c = (a.x * Self.lowColor + a.y * Self.midColor + a.z * Self.highColor) / sum
            color[head] = c / max(c.x, max(c.y, c.z)) * 0.95 // full brightness, hue from the band mix
        } else {
            color[head] = SIMD3(repeating: 0.5)
        }
        head = (head + 1) % Self.columnCount
        count = 0
        columnPeak = 0
        columnSquares = 0
        bandEnergy = .zero
    }
}

/// RBJ biquad, transposed direct form II.
struct Biquad {
    private var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    private var z1: Float = 0, z2: Float = 0

    @inline(__always)
    mutating func process(_ x: Float) -> Float {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }

    static func lowpass(frequency: Double, sampleRate: Double, q: Double = 0.7071) -> Biquad {
        let w = 2 * Double.pi * frequency / sampleRate, alpha = sin(w) / (2 * q), c = cos(w)
        let a0 = 1 + alpha
        return Biquad(b0: Float((1 - c) / 2 / a0), b1: Float((1 - c) / a0), b2: Float((1 - c) / 2 / a0),
                      a1: Float(-2 * c / a0), a2: Float((1 - alpha) / a0))
    }

    static func highpass(frequency: Double, sampleRate: Double, q: Double = 0.7071) -> Biquad {
        let w = 2 * Double.pi * frequency / sampleRate, alpha = sin(w) / (2 * q), c = cos(w)
        let a0 = 1 + alpha
        return Biquad(b0: Float((1 + c) / 2 / a0), b1: Float(-(1 + c) / a0), b2: Float((1 + c) / 2 / a0),
                      a1: Float(-2 * c / a0), a2: Float((1 - alpha) / a0))
    }

    private init(b0: Float, b1: Float, b2: Float, a1: Float, a2: Float) {
        self.b0 = b0; self.b1 = b1; self.b2 = b2; self.a1 = a1; self.a2 = a2
    }

    init() {}
}
