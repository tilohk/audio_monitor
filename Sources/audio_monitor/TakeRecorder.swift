import Accelerate
import Foundation
import Synchronization

/// Records "analysis takes" for project desk: a 32-bit float WAV of the tapped audio plus a
/// sidecar JSON (contract v1, schema in project-desk/schemas/take-sidecar.v1.json).
///
/// Threads:
/// - The Core Audio IO thread calls `process` while armed: it copies frames into a lock-free
///   single-producer/single-consumer FIFO. No file access, allocation or locks. If the FIFO is
///   full, frames are counted as dropped instead of overwriting audio that was not written yet.
/// - A serial writer queue drains the FIFO every 50 ms, writes the WAV and measures the live
///   metrics (loudness, peak, clip events) from exactly the samples it writes.
/// - The main thread starts and stops takes and receives `onFinished`.
///
/// Files appear in the inbox as `*.wav.partial` / `*.json.partial` and are renamed when complete:
/// first the WAV, then the JSON. A `take-*.json` therefore always describes a finished WAV.
final class TakeRecorder: @unchecked Sendable {
    struct Take {
        let name: String // "take-2026-12-01T143210Z"
        let wav: URL
        let json: URL
        let frames: Int
        let droppedFrames: Int
        let sampleRate: Int
        var duration: Double { Double(frames) / Double(sampleRate) }
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    enum StopReason { case user, maxDuration, sourceRestarted }

    static let maxSeconds = 30.0 * 60
    static let maxClipEvents = 256
    /// Clip runs closer together than this are one event.
    static let clipMergeSeconds = 0.5

    /// Main thread: called after every take that was started, including failed ones.
    var onFinished: ((Result<Take, Failure>, StopReason) -> Void)?

    // MARK: Shared with the audio thread

    private let capacity: Int // frames, power of two
    private let mask: Int
    private let fifo: UnsafeMutablePointer<Float>
    private let writePos = Atomic<Int>(0) // only the audio thread stores
    private let readPos = Atomic<Int>(0) // only the writer queue stores
    private let armed = Atomic<Bool>(false)
    private let dropped = Atomic<Int>(0)
    /// IO cycles seen (armed or not); used to know when no cycle can still be inside `process`.
    private let cycles = Atomic<Int>(0)

    // MARK: Writer queue state

    private let queue = DispatchQueue(label: "take-writer", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var file: FileHandle?
    private var name = ""
    private var partialWAV: URL?
    private var inbox: URL?
    private var sidecarBase: [String: Any] = [:]
    private var rate = 48_000
    private var maxFrames = 0
    private var framesWritten = 0
    private var finishing = false
    private let meter = LoudnessMeter()
    private var peak: Float = 0
    private var clipEvents: [(start: Int, peak: Float)] = []
    private var lastClipFrame = Int.min
    private var scratch = [Float]()

    private(set) var isRecording = false // main thread
    private(set) var startedAt: Date?

    static let wavHeaderBytes = 58 // RIFF 12 + fmt 8+18 + fact 8+4 + data 8

    init(capacityFrames: Int = 1 << 20) { // 8 MB, ~21 s at 48 kHz before anything drops
        precondition(capacityFrames & (capacityFrames - 1) == 0)
        capacity = capacityFrames
        mask = capacityFrames - 1
        fifo = .allocate(capacity: capacityFrames * 2)
        fifo.initialize(repeating: 0, count: capacityFrames * 2)
    }

    deinit { fifo.deallocate() }

    // MARK: Audio thread

    @inline(__always)
    func process(_ input: StereoInput) {
        defer { cycles.wrappingAdd(1, ordering: .releasing) }
        guard armed.load(ordering: .acquiring) else { return }
        let w = writePos.load(ordering: .relaxed)
        let free = capacity - (w - readPos.load(ordering: .acquiring))
        let n = min(free, input.frames)
        let l = input.left, r = input.right, stride = input.stride
        for i in 0..<n {
            let idx = ((w &+ i) & mask) &* 2
            fifo[idx] = l[i &* stride]
            fifo[idx &+ 1] = r[i &* stride]
        }
        writePos.store(w &+ n, ordering: .releasing)
        if n < input.frames { dropped.wrappingAdd(input.frames - n, ordering: .relaxed) }
    }

    // MARK: Main thread

    /// Creates the partial files and arms the recorder. `drainAutomatically: false` is for the
    /// self-test, which drains by calling `stopAndWait`.
    @discardableResult
    func start(inbox: URL, sampleRate: Double, source: String, appVersion: String,
               now: Date = Date(), maxSeconds: Double = TakeRecorder.maxSeconds,
               drainAutomatically: Bool = true) throws -> String {
        guard !isRecording else { throw Failure(description: "Already recording") }
        let name = try queue.sync { () throws -> String in
            try openFiles(inbox: inbox, sampleRate: sampleRate, source: source,
                          appVersion: appVersion, now: now, maxSeconds: maxSeconds)
        }
        isRecording = true
        startedAt = now
        armed.store(true, ordering: .releasing)
        if drainAutomatically {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
            t.setEventHandler { [weak self] in self?.drainAndCheck() }
            t.resume()
            timer = t
        }
        return name
    }

    /// Stops the take; `onFinished` follows on the main thread once the files are complete.
    func stop(_ reason: StopReason = .user) {
        guard isRecording else { return }
        armed.store(false, ordering: .releasing)
        queue.async { [weak self] in
            // The take may already have ended on its own (time limit, write error).
            guard let self, self.file != nil, !self.finishing else { return }
            self.waitForAudioThread()
            self.finishOnQueue(reason)
        }
    }

    /// Self-test: stop and finish synchronously (no audio thread is running).
    func stopAndWait() -> Result<Take, Failure> {
        armed.store(false, ordering: .releasing)
        let result = queue.sync { finish() }
        isRecording = false
        startedAt = nil
        return result
    }

    // MARK: Writer queue

    private func openFiles(inbox: URL, sampleRate: Double, source: String, appVersion: String,
                           now: Date, maxSeconds: Double) throws -> String {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        } catch {
            throw Failure(description: "Cannot create the inbox folder: \(error.localizedDescription)")
        }
        let stamp = Self.fileStamp(now)
        var base = "take-\(stamp)"
        var n = 2
        func taken(_ b: String) -> Bool {
            ["wav", "json", "wav.partial", "json.partial"].contains {
                fm.fileExists(atPath: inbox.appendingPathComponent("\(b).\($0)").path)
            }
        }
        while taken(base) {
            guard n < 1000 else { throw Failure(description: "Too many takes in one second") }
            base = "take-\(stamp)-\(n)"
            n += 1
        }
        let wav = inbox.appendingPathComponent("\(base).wav.partial")
        guard fm.createFile(atPath: wav.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: wav) else {
            throw Failure(description: "Cannot create \(wav.lastPathComponent) in the inbox")
        }
        rate = Int(sampleRate.rounded())
        do {
            try handle.write(contentsOf: Self.wavHeader(frames: 0, sampleRate: rate))
        } catch {
            try? handle.close()
            try? fm.removeItem(at: wav)
            throw Failure(description: "Cannot write to the inbox: \(error.localizedDescription)")
        }

        file = handle
        name = base
        partialWAV = wav
        self.inbox = inbox
        let byteLimit = (Int(UInt32.max) - Self.wavHeaderBytes) / 8
        maxFrames = min(Int(maxSeconds * Double(rate)), byteLimit)
        framesWritten = 0
        finishing = false
        peak = 0
        clipEvents = []
        lastClipFrame = Int.min
        meter.configure(sampleRate: Double(rate))
        meter.resetIntegrated()
        // Nothing is armed yet, so the audio thread does not touch the FIFO positions.
        readPos.store(0, ordering: .releasing)
        writePos.store(0, ordering: .releasing)
        dropped.store(0, ordering: .relaxed)
        sidecarBase = [
            "schema_version": 1,
            "take_id": UUID().uuidString.lowercased(),
            "source": source,
            "started_at": ISO8601DateFormatter().string(from: now),
            "sample_rate": rate,
            "channels": 2,
            "format": "wav-f32",
            "audio_file": "\(base).wav",
            "app_version": appVersion,
        ]
        return base
    }

    /// Waits until any IO cycle that may have seen `armed == true` has left `process`.
    /// Gives up after 0.5 s: then the device has stopped and no cycle is running.
    private func waitForAudioThread() {
        let start = cycles.load(ordering: .acquiring)
        let deadline = DispatchTime.now() + .milliseconds(500)
        while cycles.load(ordering: .acquiring) == start && DispatchTime.now() < deadline {
            usleep(1_000)
        }
    }

    private func drainAndCheck() {
        guard file != nil, !finishing else { return }
        if let error = drain() {
            armed.store(false, ordering: .releasing)
            finishOnQueue(.user, error: error)
        } else if framesWritten >= maxFrames {
            armed.store(false, ordering: .releasing)
            waitForAudioThread()
            finishOnQueue(.maxDuration)
        }
    }

    /// Writes everything in the FIFO (up to the frame limit) and measures it.
    private func drain() -> Failure? {
        guard let file else { return nil }
        let r = readPos.load(ordering: .relaxed)
        let w = writePos.load(ordering: .acquiring)
        let available = min(w - r, maxFrames - framesWritten)
        guard available > 0 else {
            readPos.store(w, ordering: .releasing) // past the limit: discard
            return nil
        }
        let s = r & mask
        let first = min(available, capacity - s)
        do {
            try write(fifo + s * 2, frames: first, to: file)
            if available > first { try write(fifo, frames: available - first, to: file) }
        } catch {
            return Failure(description: "Writing the take failed: \(error.localizedDescription)")
        }
        readPos.store(w, ordering: .releasing)
        return nil
    }

    private func write(_ p: UnsafeMutablePointer<Float>, frames: Int, to file: FileHandle) throws {
        try file.write(contentsOf: Data(bytesNoCopy: UnsafeMutableRawPointer(p), count: frames * 8, deallocator: .none))
        meter.process(StereoInput(left: p, right: p + 1, stride: 2, frames: frames))
        var segmentPeak: Float = 0
        vDSP_maxmgv(p, 1, &segmentPeak, vDSP_Length(frames * 2))
        peak = max(peak, segmentPeak)
        if segmentPeak >= 1 { findClips(p, frames: frames) }
        framesWritten += frames
    }

    private func findClips(_ p: UnsafeMutablePointer<Float>, frames: Int) {
        let merge = Int(Self.clipMergeSeconds * Double(rate))
        for i in 0..<frames {
            let v = max(abs(p[2 * i]), abs(p[2 * i + 1]))
            guard v >= 1 else { continue }
            let frame = framesWritten + i
            if frame - lastClipFrame <= merge, !clipEvents.isEmpty {
                clipEvents[clipEvents.count - 1].peak = max(clipEvents[clipEvents.count - 1].peak, v)
            } else if clipEvents.count < Self.maxClipEvents {
                clipEvents.append((frame, v))
            }
            lastClipFrame = frame
        }
    }

    private func finishOnQueue(_ reason: StopReason, error: Failure? = nil) {
        let result: Result<Take, Failure> = error.map { .failure(fail($0)) } ?? finish()
        DispatchQueue.main.async { [weak self] in
            self?.isRecording = false
            self?.startedAt = nil
            self?.onFinished?(result, reason)
        }
    }

    private func finish() -> Result<Take, Failure> {
        guard !finishing, let file, let partialWAV, let inbox else {
            return .failure(Failure(description: "No take is being recorded"))
        }
        finishing = true
        timer?.cancel()
        timer = nil
        if let error = drain() { return .failure(fail(error)) }
        if framesWritten == 0 { return .failure(fail(Failure(description: "Nothing was recorded"))) }

        let wav = inbox.appendingPathComponent("\(name).wav")
        let json = inbox.appendingPathComponent("\(name).json")
        let partialJSON = inbox.appendingPathComponent("\(name).json.partial")
        let droppedFrames = dropped.load(ordering: .relaxed)
        do {
            try file.seek(toOffset: 0)
            try file.write(contentsOf: Self.wavHeader(frames: framesWritten, sampleRate: rate))
            try file.synchronize()
            try file.close()
            self.file = nil
            try FileManager.default.moveItem(at: partialWAV, to: wav)
            try sidecar(droppedFrames: droppedFrames).write(to: partialJSON)
            try FileManager.default.moveItem(at: partialJSON, to: json)
        } catch {
            try? FileManager.default.removeItem(at: wav)
            try? FileManager.default.removeItem(at: partialJSON)
            return .failure(fail(Failure(description: "Finishing the take failed: \(error.localizedDescription)")))
        }
        self.partialWAV = nil
        return .success(Take(name: name, wav: wav, json: json, frames: framesWritten,
                             droppedFrames: droppedFrames, sampleRate: rate))
    }

    /// Removes the partial files of a failed take.
    private func fail(_ failure: Failure) -> Failure {
        timer?.cancel()
        timer = nil
        finishing = true
        try? file?.close()
        file = nil
        if let partialWAV { try? FileManager.default.removeItem(at: partialWAV) }
        partialWAV = nil
        return failure
    }

    private func sidecar(droppedFrames: Int) throws -> Data {
        // NSDecimalNumber keeps the JSON short ("-9.8", not "-9.8000000000000007").
        func dec(_ v: Double, _ places: Int = 2) -> NSDecimalNumber {
            NSDecimalNumber(string: String(format: "%.\(places)f", v), locale: Locale(identifier: "en_US_POSIX"))
        }
        let lufs = meter.integrated
        let events: [[String: Any]] = clipEvents.map { e in
            ["t_s": dec(Double(e.start) / Double(rate)), "peak_db": dec(max(0, 20 * log10(Double(e.peak))))]
        }
        var json = sidecarBase
        json["frames"] = framesWritten
        json["duration_s"] = dec(Double(framesWritten) / Double(rate), 6)
        json["dropped_frames"] = droppedFrames
        json["live_metrics"] = [
            "integrated_lufs": lufs > LoudnessMeter.silence ? dec(lufs) : NSNull(),
            "max_sample_peak_db": peak > 0 ? dec(20 * log10(Double(peak))) : NSNull(),
            "clip_events": events,
        ] as [String: Any]
        return try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
    }

    // MARK: File format helpers

    static func fileStamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HHmmss'Z'"
        return f.string(from: date)
    }

    /// RIFF/WAVE, WAVE_FORMAT_IEEE_FLOAT, 2 channels, 32 bit, with the `fact` chunk that
    /// non-PCM formats need.
    static func wavHeader(frames: Int, sampleRate: Int) -> Data {
        var d = Data(capacity: wavHeaderBytes)
        func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { d.append(contentsOf: $0) } }
        let dataBytes = frames * 8
        d.append(contentsOf: Array("RIFF".utf8)); u32(wavHeaderBytes - 8 + dataBytes)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(18)
        u16(3); u16(2); u32(sampleRate); u32(sampleRate * 8); u16(8); u16(32); u16(0)
        d.append(contentsOf: Array("fact".utf8)); u32(4); u32(frames)
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        return d
    }
}
