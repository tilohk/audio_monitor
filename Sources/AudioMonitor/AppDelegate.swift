import AppKit
import ImageIO
import MetalKit

enum DockEdge: String, CaseIterable {
    case top = "Top", bottom = "Bottom", left = "Left", right = "Right"
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let ring = RingBuffer()
    private let loudness = LoudnessMeter()
    private lazy var capture = AudioCapture(ring: ring, loudness: loudness)
    private lazy var analyzer = Analyzer(ring: ring)
    private var panel: MeterPanel!
    private var meterView: MeterView!
    private var renderer: Renderer!
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var wakeTimer: Timer?
    private var isIdle = false
    private let defaults = UserDefaults.standard

    // MARK: Settings

    private var source: CaptureSource {
        get { CaptureSource(rawValue: defaults.string(forKey: "source") ?? "") ?? .ableton }
        set { defaults.set(newValue.rawValue, forKey: "source") }
    }
    private func flag(_ key: String, default value: Bool = true) -> Bool {
        defaults.object(forKey: key) == nil ? value : defaults.bool(forKey: key)
    }
    /// LUFS target; 0 means off.
    private var loudnessTarget: Double {
        get { defaults.object(forKey: "loudnessTarget") == nil ? -14 : defaults.double(forKey: "loudnessTarget") }
        set { defaults.set(newValue, forKey: "loudnessTarget") }
    }
    private var fps: Int {
        get { let v = defaults.integer(forKey: "fps"); return v == 0 ? 60 : v }
        set { defaults.set(newValue, forKey: "fps") }
    }
    private var thickness: CGFloat {
        get { let v = defaults.double(forKey: "thickness"); return v == 0 ? 56 : v }
        set { defaults.set(Double(newValue), forKey: "thickness") }
    }
    private var dockEdge: DockEdge? {
        get { DockEdge(rawValue: defaults.string(forKey: "dockEdge") ?? "") }
        set { defaults.set(newValue?.rawValue, forKey: "dockEdge") }
    }
    private var clickThrough: Bool {
        get { defaults.bool(forKey: "clickThrough") }
        set { defaults.set(newValue, forKey: "clickThrough") }
    }

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let device = MTLCreateSystemDefaultDevice() else { fatalError("Metal not available") }

        panel = MeterPanel(contentRect: NSRect(x: 200, y: 200, width: 900, height: 56))
        meterView = MeterView(frame: NSRect(origin: .zero, size: panel.frame.size), device: device)
        meterView.colorPixelFormat = .bgra8Unorm
        meterView.framebufferOnly = true
        meterView.enableSetNeedsDisplay = false
        meterView.autoResizeDrawable = true
        meterView.wantsLayer = true
        meterView.layer?.isOpaque = false
        meterView.layer?.cornerRadius = 6
        meterView.layer?.masksToBounds = true
        meterView.menu = menu
        renderer = Renderer(view: meterView, analyzer: analyzer, loudness: loudness)
        meterView.delegate = renderer
        renderer.showMeters = flag("showMeters")
        renderer.showSpectrum = flag("showSpectrum")
        renderer.showLoudness = flag("showLoudness")
        renderer.showMeterScale = flag("showMeterScale")
        renderer.showGoniometer = flag("showGoniometer")
        renderer.showSpectrogram = flag("showSpectrogram", default: false)
        renderer.spectrogramSeconds = Float(defaults.object(forKey: "spectrogramSeconds") == nil ? 10 : defaults.double(forKey: "spectrogramSeconds"))
        renderer.showCorrelation = flag("showCorrelation")
        renderer.goniometerAutoGain = flag("goniometerAutoGain")
        renderer.loudnessTarget = loudnessTarget == 0 ? nil : loudnessTarget
        meterView.onDoubleClick = { [weak self] in self?.loudness.resetIntegrated() }
        renderer.onIdle = { [weak self] in self?.enterIdle() }
        applyFPS()
        panel.contentView = meterView
        panel.ignoresMouseEvents = clickThrough

        if !panel.setFrameUsingName("MeterPanel") { dock(.bottom) }
        panel.setFrameAutosaveName("MeterPanel")

        menu.delegate = self
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "AudioMonitor")
        statusItem.menu = menu

        NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                                               object: panel, queue: .main) { [weak self] _ in
            self?.updatePaused()
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            guard let self, let edge = self.dockEdge else { return }
            self.dock(edge)
        }

        capture.source = source
        capture.onChange = { [weak self] in
            guard let self else { return }
            self.analyzer.sampleRate = self.capture.sampleRate
            self.exitIdle()
        }
        // AM_TESTSIGNAL=1 → synthetic stereo signal instead of a process tap (for development).
        if ProcessInfo.processInfo.environment["AM_TESTSIGNAL"] != nil {
            startTestSignal()
        } else {
            capture.start()
        }
        // AM_SNAPSHOT=/dir → after 4 s, render a few layouts offscreen to PNG files in /dir.
        if let dir = ProcessInfo.processInfo.environment["AM_SNAPSHOT"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in self?.writeSnapshots(to: dir) }
        }

        // AM_DEBUG=/path/to/file.log → one status line per second.
        if let path = ProcessInfo.processInfo.environment["AM_DEBUG"] {
            FileManager.default.createFile(atPath: path, contents: nil)
            let handle = FileHandle(forWritingAtPath: path)
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                guard let self else { return }
                let line = String(format: "status=%@ frames=%ld peak=%.4f rmsL=%.1f M=%.1f S=%.1f I=%.1f corr=%.2f paused=%d\n",
                                  self.capture.status, self.ring.framesWritten, self.ring.currentPeak(),
                                  self.analyzer.rms.x, self.loudness.momentary, self.loudness.shortTerm,
                                  self.loudness.integrated, self.analyzer.correlation, self.meterView.isPaused ? 1 : 0)
                handle?.write(line.data(using: .utf8)!)
            }
        }

        panel.orderFrontRegardless()
    }

    // MARK: Development helpers

    private var testSignalTimer: DispatchSourceTimer?

    /// Log sine sweep 40 Hz → 12 kHz (6 s) plus a bass note and noise; R is slightly delayed
    /// with its own noise, so the stereo displays show something realistic. 48 kHz, 240-frame blocks.
    private func startTestSignal() {
        let ring = ring, loudness = loudness
        loudness.configure(sampleRate: 48_000)
        analyzer.sampleRate = 48_000
        let frames = 240
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        var n = 0
        var phase = 0.0, bassPhase = 0.0
        var history = [Float](repeating: 0, count: 64)
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "testsignal", qos: .userInteractive))
        timer.schedule(deadline: .now(), repeating: .microseconds(5_000))
        timer.setEventHandler {
            for i in 0..<frames {
                let t = Double(n % (6 * 48_000)) / 48_000
                let freq = 40 * pow(300, t / 6)
                phase += 2 * .pi * freq / 48_000
                bassPhase += 2 * .pi * 55 / 48_000
                let mid = Float(0.25 * sin(phase) + 0.2 * sin(bassPhase))
                history[n & 63] = mid
                let delayed = history[(n - 12) & 63]
                buffer[2 * i] = mid + Float.random(in: -0.04...0.04)
                buffer[2 * i + 1] = delayed + Float.random(in: -0.04...0.04)
                n += 1
            }
            let input = StereoInput(left: buffer, right: buffer + 1, stride: 2, frames: frames)
            ring.write(input)
            loudness.process(input)
        }
        timer.resume()
        testSignalTimer = timer
    }

    private func writeSnapshots(to dir: String) {
        let saved = (renderer.showMeters, renderer.showSpectrum, renderer.showSpectrogram, renderer.showLoudness,
                     renderer.showGoniometer, renderer.showCorrelation)
        func set(_ m: Bool, _ sp: Bool, _ sg: Bool, _ l: Bool, _ g: Bool, _ c: Bool) {
            renderer.showMeters = m; renderer.showSpectrum = sp; renderer.showSpectrogram = sg
            renderer.showLoudness = l; renderer.showGoniometer = g; renderer.showCorrelation = c
        }
        let shots: [(String, Int, Int, (Bool, Bool, Bool, Bool, Bool, Bool))] = [
            ("h-all", 2400, 144, (true, true, true, true, true, true)),
            ("h-default", 2400, 112, (true, true, false, true, true, true)),
            ("h-spectrogram", 1600, 112, (false, false, true, false, false, false)),
            ("v-all", 260, 1800, (true, true, true, true, true, true)),
        ]
        for (name, w, h, f) in shots {
            set(f.0, f.1, f.2, f.3, f.4, f.5)
            // A few frames so smoothing, auto gain and the spectrogram history settle.
            for _ in 0..<90 { _ = renderer.snapshot(width: w, height: h, scale: 2); usleep(16_000) }
            guard let image = renderer.snapshot(width: w, height: h, scale: 2),
                  let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "\(dir)/\(name).png") as CFURL,
                                                             "public.png" as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(dest, image, nil)
            CGImageDestinationFinalize(dest)
        }
        set(saved.0, saved.1, saved.2, saved.3, saved.4, saved.5)
        FileManager.default.createFile(atPath: "\(dir)/done", contents: nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        capture.stop()
    }

    // MARK: Idle / visibility (no rendering at all when there is nothing to show)

    private func enterIdle() {
        guard !isIdle else { return }
        isIdle = true
        updatePaused()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.ring.currentPeak() > 1e-5 { self.exitIdle() }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        wakeTimer = timer
    }

    private func exitIdle() {
        wakeTimer?.invalidate()
        wakeTimer = nil
        isIdle = false
        updatePaused()
    }

    private func updatePaused() {
        let visible = panel.isVisible && panel.occlusionState.contains(.visible)
        let paused = isIdle || !visible
        if meterView.isPaused != paused {
            if !paused { renderer.resetClock() }
            meterView.isPaused = paused
        }
    }

    private func applyFPS() {
        meterView.preferredFramesPerSecond = fps
    }

    // MARK: Docking

    private func dock(_ edge: DockEdge) {
        guard let screen = panel.screen ?? NSScreen.main else { return }
        let vf = screen.visibleFrame
        let t = thickness
        let frame: NSRect
        switch edge {
        case .top: frame = NSRect(x: vf.minX, y: vf.maxY - t, width: vf.width, height: t)
        case .bottom: frame = NSRect(x: vf.minX, y: vf.minY, width: vf.width, height: t)
        case .left: frame = NSRect(x: vf.minX, y: vf.minY, width: t, height: vf.height)
        case .right: frame = NSRect(x: vf.maxX - t, y: vf.minY, width: t, height: vf.height)
        }
        dockEdge = edge
        panel.setFrame(frame, display: true)
    }

    // MARK: Menu (status bar icon and right-click on the meter)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let status = NSMenuItem(title: capture.status, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        menu.addItem(header("Source"))
        for s in CaptureSource.allCases {
            menu.addItem(item(s.rawValue, #selector(setSource(_:)), s.rawValue, checked: s == source))
        }
        menu.addItem(.separator())

        menu.addItem(header("Show"))
        menu.addItem(item("Level Meters", #selector(toggleSection(_:)), "showMeters", checked: renderer.showMeters))
        menu.addItem(item("Spectrum", #selector(toggleSection(_:)), "showSpectrum", checked: renderer.showSpectrum))
        menu.addItem(item("Spectrogram", #selector(toggleSection(_:)), "showSpectrogram", checked: renderer.showSpectrogram))
        menu.addItem(item("Loudness (LUFS)", #selector(toggleSection(_:)), "showLoudness", checked: renderer.showLoudness))
        menu.addItem(item("Goniometer", #selector(toggleSection(_:)), "showGoniometer", checked: renderer.showGoniometer))
        menu.addItem(item("Correlation", #selector(toggleSection(_:)), "showCorrelation", checked: renderer.showCorrelation))
        menu.addItem(.separator())
        menu.addItem(item("Meter dB Scale", #selector(toggleMeterScale(_:)), nil, checked: renderer.showMeterScale))
        menu.addItem(item("Goniometer Auto Gain", #selector(toggleAutoGain(_:)), nil, checked: renderer.goniometerAutoGain))
        let speedMenu = NSMenu()
        for sec in [5, 10, 20, 30] {
            speedMenu.addItem(item("\(sec) s", #selector(setSpectrogramSeconds(_:)), sec,
                                   checked: Int(renderer.spectrogramSeconds) == sec))
        }
        menu.addItem(submenu("Spectrogram History", speedMenu))
        menu.addItem(.separator())

        let targetMenu = NSMenu()
        let targets: [(String, Double)] = [("Off", 0), ("-23 LUFS (EBU R128 broadcast)", -23),
                                           ("-16 LUFS (Apple Music)", -16), ("-14 LUFS (Spotify, YouTube)", -14),
                                           ("-11 LUFS (loud)", -11), ("-9 LUFS (club)", -9)]
        for (title, value) in targets {
            targetMenu.addItem(item(title, #selector(setTarget(_:)), value, checked: value == loudnessTarget))
        }
        menu.addItem(submenu("Loudness Target", targetMenu))
        menu.addItem(item("Reset Integrated Loudness (double-click meter)", #selector(resetLoudness(_:)), nil))
        menu.addItem(.separator())

        let dockMenu = NSMenu()
        for e in DockEdge.allCases {
            dockMenu.addItem(item(e.rawValue + " Edge", #selector(setDock(_:)), e.rawValue, checked: e == dockEdge))
        }
        dockMenu.addItem(.separator())
        dockMenu.addItem(item("Free Floating", #selector(undock(_:)), nil, checked: dockEdge == nil))
        menu.addItem(submenu("Dock", dockMenu))

        let thicknessMenu = NSMenu()
        for t in [24, 32, 48, 56, 72, 96, 128] {
            thicknessMenu.addItem(item("\(t) pt", #selector(setThickness(_:)), t, checked: Int(thickness) == t))
        }
        menu.addItem(submenu("Thickness", thicknessMenu))

        let fpsMenu = NSMenu()
        for f in [30, 60, 120] {
            fpsMenu.addItem(item("\(f) fps", #selector(setFPS(_:)), f, checked: f == fps))
        }
        menu.addItem(submenu("Frame Rate", fpsMenu))

        menu.addItem(item("Click-Through", #selector(toggleClickThrough(_:)), nil, checked: clickThrough))
        menu.addItem(item(panel.isVisible ? "Hide Meter" : "Show Meter", #selector(toggleVisible(_:)), nil))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit AudioMonitor", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func header(_ title: String) -> NSMenuItem {
        if #available(macOS 14.0, *) { return NSMenuItem.sectionHeader(title: title) }
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: ""); i.isEnabled = false; return i
    }

    private func item(_ title: String, _ action: Selector, _ value: Any?, checked: Bool = false) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        i.representedObject = value
        i.state = checked ? .on : .off
        return i
    }

    private func submenu(_ title: String, _ sub: NSMenu) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.submenu = sub
        return i
    }

    @objc private func setSource(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let s = CaptureSource(rawValue: raw) else { return }
        source = s
        capture.source = s
        capture.start()
    }

    @objc private func toggleSection(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        var meters = renderer.showMeters, spectrum = renderer.showSpectrum, loud = renderer.showLoudness
        var gonio = renderer.showGoniometer, corr = renderer.showCorrelation, gram = renderer.showSpectrogram
        switch key {
        case "showMeters": meters.toggle()
        case "showSpectrum": spectrum.toggle()
        case "showGoniometer": gonio.toggle()
        case "showCorrelation": corr.toggle()
        case "showSpectrogram": gram.toggle()
        default: loud.toggle()
        }
        guard meters || spectrum || loud || gonio || corr || gram else { return } // keep at least one section
        renderer.showMeters = meters
        renderer.showSpectrum = spectrum
        renderer.showLoudness = loud
        renderer.showGoniometer = gonio
        renderer.showCorrelation = corr
        renderer.showSpectrogram = gram
        defaults.set(gram, forKey: "showSpectrogram")
        defaults.set(meters, forKey: "showMeters")
        defaults.set(spectrum, forKey: "showSpectrum")
        defaults.set(loud, forKey: "showLoudness")
        defaults.set(gonio, forKey: "showGoniometer")
        defaults.set(corr, forKey: "showCorrelation")
        exitIdle()
    }

    @objc private func toggleMeterScale(_ sender: NSMenuItem) {
        renderer.showMeterScale.toggle()
        defaults.set(renderer.showMeterScale, forKey: "showMeterScale")
        exitIdle()
    }

    @objc private func setSpectrogramSeconds(_ sender: NSMenuItem) {
        guard let sec = sender.representedObject as? Int else { return }
        renderer.spectrogramSeconds = Float(sec)
        defaults.set(Double(sec), forKey: "spectrogramSeconds")
    }

    @objc private func toggleAutoGain(_ sender: NSMenuItem) {
        renderer.goniometerAutoGain.toggle()
        defaults.set(renderer.goniometerAutoGain, forKey: "goniometerAutoGain")
        exitIdle()
    }

    @objc private func setTarget(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? Double else { return }
        loudnessTarget = value
        renderer.loudnessTarget = value == 0 ? nil : value
        exitIdle()
    }

    @objc private func resetLoudness(_ sender: NSMenuItem) {
        loudness.resetIntegrated()
        exitIdle()
    }

    @objc private func setDock(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let e = DockEdge(rawValue: raw) else { return }
        dock(e)
        exitIdle()
    }

    @objc private func undock(_ sender: NSMenuItem) {
        dockEdge = nil
        let f = panel.frame
        let size = f.width >= f.height ? NSSize(width: 900, height: thickness) : NSSize(width: thickness, height: 600)
        panel.setFrame(NSRect(origin: NSPoint(x: f.midX - size.width / 2, y: f.midY - size.height / 2), size: size), display: true)
        exitIdle()
    }

    @objc private func setThickness(_ sender: NSMenuItem) {
        guard let t = sender.representedObject as? Int else { return }
        thickness = CGFloat(t)
        if let edge = dockEdge {
            dock(edge)
        } else {
            var f = panel.frame
            if f.width >= f.height { f.size.height = CGFloat(t) } else { f.size.width = CGFloat(t) }
            panel.setFrame(f, display: true)
        }
        exitIdle()
    }

    @objc private func setFPS(_ sender: NSMenuItem) {
        guard let f = sender.representedObject as? Int else { return }
        fps = f
        applyFPS()
    }

    @objc private func toggleClickThrough(_ sender: NSMenuItem) {
        clickThrough.toggle()
        panel.ignoresMouseEvents = clickThrough
    }

    @objc private func toggleVisible(_ sender: NSMenuItem) {
        if panel.isVisible { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
        updatePaused()
    }
}
