import Foundation
import Synchronization

/// ITU-R BS.1770-4 / EBU R128 loudness: momentary (400 ms), short-term (3 s) and gated integrated.
///
/// Runs entirely on the Core Audio IO thread so integrated loudness stays exact even while the
/// meter window is hidden or paused. Results are published through atomics; the UI only reads them.
/// Per sample: two biquads on both channels (SIMD2<Double>). Every 10 ms: ~350 adds.
/// Every 100 ms: one gating block added to a fixed histogram. No allocation, no locks.
final class LoudnessMeter: @unchecked Sendable {
    static let silence = -200.0

    private let momentaryBits = Atomic<UInt64>(silence.bitPattern)
    private let shortTermBits = Atomic<UInt64>(silence.bitPattern)
    private let integratedBits = Atomic<UInt64>(silence.bitPattern)
    private let resetRequested = Atomic<Bool>(false)

    var momentary: Double { Double(bitPattern: momentaryBits.load(ordering: .relaxed)) }
    var shortTerm: Double { Double(bitPattern: shortTermBits.load(ordering: .relaxed)) }
    var integrated: Double { Double(bitPattern: integratedBits.load(ordering: .relaxed)) }

    /// Safe to call from any thread; applied on the next IO cycle.
    func resetIntegrated() { resetRequested.store(true, ordering: .relaxed) }

    // MARK: Audio-thread state

    // K-weighting: stage 1 = high shelf ("pre-filter"), stage 2 = RLB high-pass. Transposed DF-II.
    private var b0a = 1.0, b1a = 0.0, b2a = 0.0, a1a = 0.0, a2a = 0.0
    private var b0b = 1.0, b1b = 0.0, b2b = 0.0, a1b = 0.0, a2b = 0.0
    private var z1a = SIMD2<Double>.zero, z2a = SIMD2<Double>.zero
    private var z1b = SIMD2<Double>.zero, z2b = SIMD2<Double>.zero

    // 10 ms sub-blocks: momentary = last 40, short-term = last 300, gating block every 10.
    private static let historySize = 300
    private var subFrames = 480
    private var subCount = 0
    private var subSum = SIMD2<Double>.zero
    private let history = UnsafeMutablePointer<Double>.allocate(capacity: historySize)
    private var historyIndex = 0
    private var historyFilled = 0
    private var subsSinceGatingBlock = 0

    // Gating histogram: 0.1 LU bins from -70 to +10 LUFS. Exact energy sums per bin.
    private static let binCount = 800
    private let binBlocks = UnsafeMutablePointer<Int>.allocate(capacity: binCount)
    private let binEnergy = UnsafeMutablePointer<Double>.allocate(capacity: binCount)
    private var gatedBlocks = 0
    private var gatedEnergy = 0.0

    init() {
        history.initialize(repeating: 0, count: Self.historySize)
        binBlocks.initialize(repeating: 0, count: Self.binCount)
        binEnergy.initialize(repeating: 0, count: Self.binCount)
        configure(sampleRate: 48_000)
    }

    deinit {
        history.deallocate()
        binBlocks.deallocate()
        binEnergy.deallocate()
    }

    /// Call only while no IO proc is running (AudioCapture does this before starting the device).
    func configure(sampleRate rate: Double) {
        // Coefficients for any sample rate (same derivation as libebur128); identical to the
        // BS.1770 tables at 48 kHz.
        var f0 = 1681.974450955533, q = 0.7071752369554196
        let gain = 3.999843853973347
        var k = tan(Double.pi * f0 / rate)
        let vh = pow(10, gain / 20), vb = pow(vh, 0.4996667741545416)
        var a0 = 1 + k / q + k * k
        b0a = (vh + vb * k / q + k * k) / a0
        b1a = 2 * (k * k - vh) / a0
        b2a = (vh - vb * k / q + k * k) / a0
        a1a = 2 * (k * k - 1) / a0
        a2a = (1 - k / q + k * k) / a0

        f0 = 38.13547087602444; q = 0.5003270373238773
        k = tan(Double.pi * f0 / rate)
        a0 = 1 + k / q + k * k
        b0b = 1; b1b = -2; b2b = 1
        a1b = 2 * (k * k - 1) / a0
        a2b = (1 - k / q + k * k) / a0

        z1a = .zero; z2a = .zero; z1b = .zero; z2b = .zero
        subFrames = max(1, Int((rate / 100).rounded()))
        subCount = 0
        subSum = .zero
        history.update(repeating: 0, count: Self.historySize)
        historyIndex = 0
        historyFilled = 0
        subsSinceGatingBlock = 0
    }

    @inline(__always)
    private static func lufs(_ energy: Double) -> Double {
        energy > 1e-20 ? -0.691 + 10 * log10(energy) : silence
    }

    @inline(__always)
    func process(_ input: StereoInput) {
        if resetRequested.exchange(false, ordering: .relaxed) { clearGating() }

        let l = input.left, r = input.right, stride = input.stride
        for i in 0..<input.frames {
            let x = SIMD2<Double>(Double(l[i &* stride]), Double(r[i &* stride]))
            let y1 = b0a * x + z1a
            z1a = b1a * x - a1a * y1 + z2a
            z2a = b2a * x - a2a * y1
            let y2 = b0b * y1 + z1b
            z1b = b1b * y1 - a1b * y2 + z2b
            z2b = b2b * y1 - a2b * y2
            subSum += y2 * y2
            subCount &+= 1
            if subCount == subFrames { finishSubBlock() }
        }
    }

    private func finishSubBlock() {
        // Channel weights for L/R are 1.0: sum of per-channel mean squares.
        let energy = (subSum.x + subSum.y) / Double(subFrames)
        subSum = .zero
        subCount = 0

        history[historyIndex] = energy
        historyIndex = (historyIndex + 1) % Self.historySize
        historyFilled = min(historyFilled + 1, Self.historySize)

        let m = mean(last: 40)
        momentaryBits.store(Self.lufs(m).bitPattern, ordering: .relaxed)
        shortTermBits.store(Self.lufs(mean(last: Self.historySize)).bitPattern, ordering: .relaxed)

        subsSinceGatingBlock += 1
        if subsSinceGatingBlock >= 10 && historyFilled >= 40 { // 400 ms blocks, 75 % overlap
            subsSinceGatingBlock = 0
            addGatingBlock(m)
        }
    }

    @inline(__always)
    private func mean(last n: Int) -> Double {
        let count = min(n, historyFilled)
        guard count > 0 else { return 0 }
        var sum = 0.0
        var idx = historyIndex
        for _ in 0..<count {
            idx = idx == 0 ? Self.historySize - 1 : idx - 1
            sum += history[idx]
        }
        return sum / Double(count)
    }

    private func addGatingBlock(_ energy: Double) {
        let loudness = Self.lufs(energy)
        guard loudness > -70 else { return } // absolute gate
        let bin = min(Self.binCount - 1, Int((loudness + 70) * 10))
        binBlocks[bin] += 1
        binEnergy[bin] += energy
        gatedBlocks += 1
        gatedEnergy += energy

        // Relative gate: 10 LU below the absolute-gated mean.
        let relative = Self.lufs(gatedEnergy / Double(gatedBlocks)) - 10
        let first = max(0, Int(((relative + 70) * 10).rounded(.up)))
        var blocks = 0
        var sum = 0.0
        if first < Self.binCount {
            for b in first..<Self.binCount {
                blocks += binBlocks[b]
                sum += binEnergy[b]
            }
        }
        let integrated = blocks > 0 ? Self.lufs(sum / Double(blocks)) : Self.silence
        integratedBits.store(integrated.bitPattern, ordering: .relaxed)
    }

    private func clearGating() {
        binBlocks.update(repeating: 0, count: Self.binCount)
        binEnergy.update(repeating: 0, count: Self.binCount)
        gatedBlocks = 0
        gatedEnergy = 0
        integratedBits.store(Self.silence.bitPattern, ordering: .relaxed)
    }
}
