import Accelerate
import CoreAudio
import Synchronization

/// Stereo view onto one IO cycle of tap audio (no copying).
struct StereoInput {
    let left: UnsafePointer<Float>
    let right: UnsafePointer<Float>
    let stride: Int
    let frames: Int

    init(left: UnsafePointer<Float>, right: UnsafePointer<Float>, stride: Int, frames: Int) {
        self.left = left; self.right = right; self.stride = stride; self.frames = frames
    }

    /// Tap streams are appended after any sub-device input streams of the aggregate device,
    /// so we always take the *last* buffer(s).
    @inline(__always)
    init?(_ abl: UnsafeMutableAudioBufferListPointer) {
        let n = abl.count
        guard n > 0, let lastData = abl[n - 1].mData else { return nil }
        let last = abl[n - 1]
        if last.mNumberChannels >= 2 { // interleaved
            stride = Int(last.mNumberChannels)
            frames = Int(last.mDataByteSize) / (4 * stride)
            left = UnsafePointer(lastData.assumingMemoryBound(to: Float.self))
            right = left + 1
        } else if n >= 2, abl[n - 2].mNumberChannels == 1, let leftData = abl[n - 2].mData { // non-interleaved
            stride = 1
            frames = Int(min(abl[n - 2].mDataByteSize, last.mDataByteSize)) / 4
            left = UnsafePointer(leftData.assumingMemoryBound(to: Float.self))
            right = UnsafePointer(lastData.assumingMemoryBound(to: Float.self))
        } else { // mono
            stride = 1
            frames = Int(last.mDataByteSize) / 4
            left = UnsafePointer(lastData.assumingMemoryBound(to: Float.self))
            right = left
        }
        guard frames > 0 else { return nil }
    }
}

/// Single-producer ring buffer of interleaved stereo Float frames.
/// The Core Audio IO thread writes, the render thread reads the most recent window.
/// No locks, no allocation on the audio thread. Overwrites old data (we only ever need "the latest N").
final class RingBuffer: @unchecked Sendable {
    let capacity: Int // frames, power of two
    private let mask: Int
    private let data: UnsafeMutablePointer<Float>
    private let writePos = Atomic<Int>(0)
    // Max |sample| per channel since the reader last took it (Float bit patterns).
    private let peakL = Atomic<UInt32>(0)
    private let peakR = Atomic<UInt32>(0)

    init(capacityFrames: Int = 1 << 17) {
        precondition(capacityFrames & (capacityFrames - 1) == 0)
        capacity = capacityFrames
        mask = capacityFrames - 1
        data = .allocate(capacity: capacityFrames * 2)
        data.initialize(repeating: 0, count: capacityFrames * 2)
    }

    deinit { data.deallocate() }

    // MARK: Audio thread

    @inline(__always)
    func write(_ input: StereoInput) {
        let l = input.left, r = input.right, stride = input.stride, frames = input.frames
        let pos = writePos.load(ordering: .relaxed)
        for i in 0..<frames {
            let idx = ((pos &+ i) & mask) &* 2
            data[idx] = l[i &* stride]
            data[idx &+ 1] = r[i &* stride]
        }
        writePos.store(pos &+ frames, ordering: .releasing)

        var pl: Float = 0, pr: Float = 0
        vDSP_maxmgv(l, vDSP_Stride(stride), &pl, vDSP_Length(frames))
        vDSP_maxmgv(r, vDSP_Stride(stride), &pr, vDSP_Length(frames))
        if pl > Float(bitPattern: peakL.load(ordering: .relaxed)) { peakL.store(pl.bitPattern, ordering: .relaxed) }
        if pr > Float(bitPattern: peakR.load(ordering: .relaxed)) { peakR.store(pr.bitPattern, ordering: .relaxed) }
    }

    // MARK: Reader

    /// True sample peak since the previous call (no samples are missed, even between frames).
    func takePeaks() -> SIMD2<Float> {
        SIMD2(Float(bitPattern: peakL.exchange(0, ordering: .relaxed)),
              Float(bitPattern: peakR.exchange(0, ordering: .relaxed)))
    }

    /// Peek without resetting (used by the idle wake-up timer).
    func currentPeak() -> Float {
        max(Float(bitPattern: peakL.load(ordering: .relaxed)), Float(bitPattern: peakR.load(ordering: .relaxed)))
    }

    var framesWritten: Int { writePos.load(ordering: .acquiring) }

    /// Calls `body` with up to two contiguous interleaved segments for absolute frames `start..<end`.
    /// The range is clamped to what is still in the buffer.
    @inline(__always)
    func withFrames(from start: Int, to end: Int, _ body: (UnsafePointer<Float>, Int) -> Void) {
        let from = max(start, end - capacity / 2)
        let frames = end - from
        guard frames > 0 else { return }
        let s = from & mask
        let first = min(frames, capacity - s)
        body(UnsafePointer(data + s * 2), first)
        if frames > first { body(UnsafePointer(data), frames - first) }
    }

    /// Calls `body` with up to two contiguous interleaved segments covering the latest `frames` frames.
    @inline(__always)
    func withLatest(frames requested: Int, _ body: (UnsafePointer<Float>, Int) -> Void) {
        let end = writePos.load(ordering: .acquiring)
        let frames = min(requested, end, capacity / 2)
        guard frames > 0 else { return }
        let start = (end - frames) & mask
        let first = min(frames, capacity - start)
        body(UnsafePointer(data + start * 2), first)
        if frames > first { body(UnsafePointer(data), frames - first) }
    }
}
