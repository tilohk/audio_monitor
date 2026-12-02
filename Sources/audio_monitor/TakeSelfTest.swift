import Foundation

/// Self-test for `TakeRecorder`: records synthetic signals the way the IO thread would deliver
/// them, then reads the files back and checks every sample and the sidecar.
enum TakeSelfTest {
    static func run() -> Int {
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
            if !ok { failures += 1 }
            print("\(ok ? "PASS" : "FAIL") take \(name)\(ok ? "" : ": \(detail())")")
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("audio_monitor-selftest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date(timeIntervalSince1970: 1_796_135_530) // 2026-12-01T14:32:10Z

        // 1. Round trip: 4 s of a -20 dBFS 1 kHz sine at 44.1 kHz with three clipped samples (1.2)
        //    at 3.5 s. Every sample must come back bit-exact.
        do {
            let rate = 44_100
            var samples = [Float]()
            for i in 0..<(rate * 4) {
                let t = Double(i) / Double(rate)
                var v = pow(10, -20.0 / 20) * sin(2 * .pi * 1000 * t)
                if i >= rate * 7 / 2 && i < rate * 7 / 2 + 3 { v = 1.2 * (i % 2 == 0 ? 1 : -1) }
                samples.append(Float(v)) // L
                samples.append(Float(-v)) // R (polarity flipped, so L/R mix-ups show)
            }
            let recorder = TakeRecorder()
            let name = try recorder.start(inbox: dir, sampleRate: Double(rate), source: "ableton",
                                          appVersion: "selftest", now: now, drainAutomatically: false)
            check("file name", name == "take-2026-12-01T143210Z", name)
            check("partial file while recording",
                  FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(name).wav.partial").path))
            feed(recorder, samples)
            switch recorder.stopAndWait() {
            case .failure(let error):
                check("round trip finished", false, "\(error)")
            case .success(let take):
                check("frames", take.frames == rate * 4, "\(take.frames)")
                check("no dropped frames", take.droppedFrames == 0, "\(take.droppedFrames)")
                let wav = (try? Data(contentsOf: take.wav)) ?? Data()
                let header = TakeRecorder.wavHeader(frames: rate * 4, sampleRate: rate)
                check("WAV header", wav.prefix(TakeRecorder.wavHeaderBytes) == header)
                let body = wav.dropFirst(TakeRecorder.wavHeaderBytes)
                let same = body.count == samples.count * 4 && samples.withUnsafeBytes { body.elementsEqual($0) }
                check("samples bit-exact", same, "\(body.count) bytes")
                let leftovers = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
                    .filter { $0.hasSuffix(".partial") }
                check("no partial files left", leftovers.isEmpty, "\(leftovers)")

                let json = (try? JSONSerialization.jsonObject(with: Data(contentsOf: take.json))) as? [String: Any] ?? [:]
                let metrics = json["live_metrics"] as? [String: Any] ?? [:]
                let events = metrics["clip_events"] as? [[String: Any]] ?? []
                check("sidecar fields",
                      json["schema_version"] as? Int == 1 && json["sample_rate"] as? Int == rate
                          && json["frames"] as? Int == rate * 4 && json["dropped_frames"] as? Int == 0
                          && json["audio_file"] as? String == "\(name).wav"
                          && json["started_at"] as? String == "2026-12-01T14:32:10Z"
                          && (json["duration_s"] as? Double).map { abs($0 - 4) < 1e-9 } == true,
                      "\(json)")
                let lufs = metrics["integrated_lufs"] as? Double ?? 0
                // Three clipped samples add about 0.05 LU.
                check("live integrated loudness", abs(lufs - -20) < 0.15, "\(lufs)")
                let peak = metrics["max_sample_peak_db"] as? Double ?? 0
                check("live peak", abs(peak - 1.58) < 0.01, "\(peak)")
                let t = events.first?["t_s"] as? Double ?? -1
                check("one clip event at 3.5 s", events.count == 1 && abs(t - 3.5) < 0.01, "\(events)")
            }

            // A second take in the same second gets its own name.
            let again = try recorder.start(inbox: dir, sampleRate: Double(rate), source: "system",
                                           appVersion: "selftest", now: now, drainAutomatically: false)
            check("second name in the same second", again == "take-2026-12-01T143210Z-2", again)
            feed(recorder, [Float](repeating: 0, count: 2 * 512))
            if case .success(let take) = recorder.stopAndWait() {
                let json = (try? JSONSerialization.jsonObject(with: Data(contentsOf: take.json))) as? [String: Any] ?? [:]
                let metrics = json["live_metrics"] as? [String: Any] ?? [:]
                check("silent take has null metrics",
                      metrics["integrated_lufs"] is NSNull && metrics["max_sample_peak_db"] is NSNull, "\(metrics)")
            } else {
                check("silent take finished", false)
            }
        } catch {
            check("start", false, "\(error)")
        }

        // 2. Overflow: a 4096-frame FIFO that is never drained while 10,000 frames arrive.
        //    The first 4096 frames are kept, the rest are counted, nothing is overwritten.
        do {
            let recorder = TakeRecorder(capacityFrames: 4096)
            try recorder.start(inbox: dir, sampleRate: 48_000, source: "ableton", appVersion: "selftest",
                               now: now.addingTimeInterval(60), drainAutomatically: false)
            let ramp = (0..<10_000).flatMap { [Float($0), Float($0)] }
            feed(recorder, ramp)
            if case .success(let take) = recorder.stopAndWait() {
                check("overflow keeps the oldest frames", take.frames == 4096, "\(take.frames)")
                check("overflow counts dropped frames", take.droppedFrames == 10_000 - 4096, "\(take.droppedFrames)")
                let wav = (try? Data(contentsOf: take.wav)) ?? Data()
                let last = wav.suffix(4).withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
                check("overflow data is in order", last == 4095, "\(last)")
            } else {
                check("overflow take finished", false)
            }
        } catch {
            check("overflow start", false, "\(error)")
        }

        // 3. An empty take leaves no files behind.
        do {
            let recorder = TakeRecorder()
            try recorder.start(inbox: dir, sampleRate: 48_000, source: "ableton", appVersion: "selftest",
                               now: now.addingTimeInterval(120), drainAutomatically: false)
            if case .failure(let error) = recorder.stopAndWait() {
                let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
                check("empty take is discarded",
                      error.description == "Nothing was recorded" && !files.contains { $0.contains("143410Z") },
                      "\(error) \(files)")
            } else {
                check("empty take is discarded", false)
            }
        } catch {
            check("empty start", false, "\(error)")
        }
        return failures
    }

    /// Delivers interleaved stereo in 256-frame IO-sized blocks.
    private static func feed(_ recorder: TakeRecorder, _ samples: [Float]) {
        samples.withUnsafeBufferPointer { p in
            var frame = 0
            let total = samples.count / 2
            while frame < total {
                let n = min(256, total - frame)
                recorder.process(StereoInput(left: p.baseAddress! + 2 * frame, right: p.baseAddress! + 2 * frame + 1,
                                             stride: 2, frames: n))
                frame += n
            }
        }
    }
}
