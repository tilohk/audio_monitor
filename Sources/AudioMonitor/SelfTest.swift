import Foundation

/// `AudioMonitor --selftest`: checks the loudness engine against EBU Tech 3341 reference cases
/// using synthetic 1 kHz sines. Exits non-zero on failure.
enum SelfTest {
    static func run() -> Int32 {
        var failures = 0
        func expect(_ name: String, _ value: Double, _ target: Double, tolerance: Double = 0.1) {
            let ok = abs(value - target) <= tolerance
            if !ok { failures += 1 }
            print(String(format: "%@ %@: %.2f (expected %.1f ±%.1f)", ok ? "PASS" : "FAIL", name, value, target, tolerance))
        }

        for rate in [44_100.0, 48_000.0, 96_000.0] {
            let tag = "\(Int(rate / 1000))k"

            // Tech 3341 case 1/2: stereo 1 kHz sine at -23 / -33 dBFS → -23 / -33 LUFS.
            for level in [-23.0, -33.0] {
                let m = LoudnessMeter()
                m.configure(sampleRate: rate)
                feed(m, rate: rate, segments: [(level, 20)])
                expect("\(tag) M \(Int(level))", m.momentary, level)
                expect("\(tag) S \(Int(level))", m.shortTerm, level)
                expect("\(tag) I \(Int(level))", m.integrated, level)
            }

            // Tech 3341 case 3/4: -36 / -23 / -36 dBFS (10 s / 60 s / 10 s) → I = -23 (relative gate).
            let gate = LoudnessMeter()
            gate.configure(sampleRate: rate)
            feed(gate, rate: rate, segments: [(-36, 10), (-23, 60), (-36, 10)])
            expect("\(tag) I gated", gate.integrated, -23)

            // Tech 3341 case 5: -72 / -36 / -72 dBFS → absolute gate removes -72 parts... I = -36.
            let abs = LoudnessMeter()
            abs.configure(sampleRate: rate)
            feed(abs, rate: rate, segments: [(-72, 10), (-36, 20), (-72, 10)])
            expect("\(tag) I abs gate", abs.integrated, -36)
        }

        print(failures == 0 ? "All loudness tests passed." : "\(failures) loudness test(s) FAILED.")
        return failures == 0 ? 0 : 1
    }

    /// Feeds stereo sine segments of (dBFS, seconds) in 256-frame IO-sized chunks.
    private static func feed(_ meter: LoudnessMeter, rate: Double, segments: [(Double, Double)]) {
        let chunk = 256
        var buffer = [Float](repeating: 0, count: chunk * 2)
        var phase = 0.0
        let step = 2 * Double.pi * 1000 / rate
        for (db, seconds) in segments {
            let amp = pow(10, db / 20)
            var remaining = Int(seconds * rate)
            while remaining > 0 {
                let n = min(chunk, remaining)
                for i in 0..<n {
                    let v = Float(amp * sin(phase))
                    buffer[2 * i] = v
                    buffer[2 * i + 1] = v
                    phase += step
                }
                buffer.withUnsafeBufferPointer { p in
                    meter.process(StereoInput(left: p.baseAddress!, right: p.baseAddress! + 1, stride: 2, frames: n))
                }
                remaining -= n
            }
        }
    }
}
