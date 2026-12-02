import AppKit
import ImageIO
import MetalKit

enum DockEdge: String, CaseIterable {
    case top = "Top", bottom = "Bottom", left = "Left", right = "Right"
}

enum DisplayMode: String, CaseIterable {
    case bar = "Bar", window = "Window", fullScreen = "Full Screen"
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private let ring = RingBuffer()
    private let loudness = LoudnessMeter()
    private let recorder = TakeRecorder()
    private lazy var capture = AudioCapture(ring: ring, loudness: loudness, recorder: recorder)
    private lazy var analyzer = Analyzer(ring: ring)
    private var panel: MeterPanel!
    private var window: MeterWindow!
    private var meterView: MeterView!
    private var renderer: Renderer!
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var wakeTimer: Timer?
    private var isIdle = false
    private let defaults = UserDefaults.standard
    private var hotKey: HotKey?
    private var recordBadge: NSTextField!
    private var recordTimer: Timer?
    /// One line about the last take for the menu ("Saved take-… (3:12)" or why it failed).
    private var lastTakeMessage: String?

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
        get { let v = defaults.integer(forKey: "fps"); return v == 0 ? 30 : v }
        set { defaults.set(newValue, forKey: "fps") }
    }
    /// Bar thickness choices in points (first one is the default).
    private static let thicknessSteps: [CGFloat] = [48, 96, 128, 164, 200]
    private var thickness: CGFloat {
        get { let v = defaults.double(forKey: "thickness"); return v == 0 ? Self.thicknessSteps[0] : v }
        set { defaults.set(Double(newValue), forKey: "thickness") }
    }
    private var dockEdge: DockEdge? {
        get { DockEdge(rawValue: defaults.string(forKey: "dockEdge") ?? "") }
        set { defaults.set(newValue?.rawValue, forKey: "dockEdge") }
    }
    private var displayMode: DisplayMode {
        get { DisplayMode(rawValue: defaults.string(forKey: "displayMode") ?? "") ?? .bar }
        set { defaults.set(newValue.rawValue, forKey: "displayMode") }
    }
    /// The window currently showing the meters.
    private var host: NSWindow { displayMode == .bar ? panel : window }
    /// Where takes go; project desk watches this folder (AM_INBOX overrides it for development).
    private var inboxFolder: URL {
        get {
            if let dev = ProcessInfo.processInfo.environment["AM_INBOX"] { return URL(fileURLWithPath: dev) }
            if let path = defaults.string(forKey: "inboxPath") { return URL(fileURLWithPath: path) }
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Music/audio_monitor/Inbox", isDirectory: true)
        }
        set { defaults.set(newValue.path, forKey: "inboxPath") }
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
        meterView.isPaused = true // frames come from our own display link (see makeDisplayLink)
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
        renderer.showOscilloscope = flag("showOscilloscope", default: false)
        renderer.showWaveform = flag("showWaveform", default: false)
        renderer.showCPU = flag("showCPU", default: false)
        renderer.waveformColored = flag("waveformColored")
        if defaults.object(forKey: "waveformSeconds") != nil { renderer.waveform.seconds = defaults.double(forKey: "waveformSeconds") }
        renderer.scopeStereo = flag("scopeStereo", default: false)
        analyzer.scopeTrigger = flag("scopeTrigger")
        if defaults.object(forKey: "scopeWindowMs") != nil { renderer.scopeWindowMs = Float(defaults.double(forKey: "scopeWindowMs")) }
        renderer.spectrogramSeconds = Float(defaults.object(forKey: "spectrogramSeconds") == nil ? 10 : defaults.double(forKey: "spectrogramSeconds"))
        renderer.showCorrelation = flag("showCorrelation")
        renderer.goniometerAutoGain = flag("goniometerAutoGain")
        renderer.loudnessTarget = loudnessTarget == 0 ? nil : loudnessTarget
        meterView.onDoubleClick = { [weak self] in self?.loudness.resetIntegrated() }
        meterView.onEscape = { [weak self] in
            guard let self, self.displayMode == .fullScreen else { return }
            self.setDisplayMode(.window)
        }
        renderer.onIdle = { [weak self] in self?.enterIdle() }
        applyFPS()
        panel.ignoresMouseEvents = clickThrough
        if !panel.setFrameUsingName("MeterPanel") { dock(.bottom) }
        panel.setFrameAutosaveName("MeterPanel")

        window = MeterWindow()
        window.delegate = self
        if !window.setFrameUsingName("MeterWindow") { placeWindow(on: Self.secondaryScreen(avoiding: panel.screen)) }
        window.setFrameAutosaveName("MeterWindow")

        menu.delegate = self
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "audio_monitor")
        statusItem.menu = menu

        for w in [panel as NSWindow, window as NSWindow] {
            NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                                                   object: w, queue: .main) { [weak self] _ in
                self?.visibilityChanged()
            }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didDeminiaturizeNotification,
                                               object: window, queue: .main) { [weak self] _ in
            self?.visibilityChanged()
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            guard let self, self.displayMode == .bar, let edge = self.dockEdge else { return }
            self.dock(edge)
        }

        setUpRecording()
        capture.source = source
        capture.onChange = { [weak self] in
            guard let self else { return }
            // A restart leaves a gap the take would not show, so the take ends here.
            if self.recorder.isRecording { self.recorder.stop(.sourceRestarted) }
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
                // Side vs mid energy and the largest L-R difference over the last 300 ms.
                var mid: Float = 0, side: Float = 0, maxDiff: Float = 0
                self.ring.withLatest(frames: 14_400) { p, n in
                    for i in 0..<n {
                        let l = p[2 * i], r = p[2 * i + 1]
                        mid += (l + r) * (l + r); side += (l - r) * (l - r); maxDiff = max(maxDiff, abs(l - r))
                    }
                }
                let sideToMid = side > 0 && mid > 0 ? 10 * log10f(side / mid) : -999
                let extra = String(format: "fmt=%@ layout=%d side/mid=%.1fdB maxLRdiff=%.5f cpuShown=%.1f%% ",
                                   self.capture.formatDescription, self.capture.lastLayout.load(ordering: .relaxed),
                                   sideToMid, maxDiff, self.renderer.cpuPercent)
                handle?.write(extra.data(using: .utf8)!)
                let line = String(format: "status=%@ frames=%ld peak=%.4f rmsL=%.1f M=%.1f S=%.1f I=%.1f corr=%.2f paused=%d\n",
                                  self.capture.status, self.ring.framesWritten, self.ring.currentPeak(),
                                  self.analyzer.rms.x, self.loudness.momentary, self.loudness.shortTerm,
                                  self.loudness.integrated, self.analyzer.correlation, self.renderingPaused ? 1 : 0)
                handle?.write(line.data(using: .utf8)!)
            }
        }

        makeDisplayLink()
        showHost()
        startWatchdog()
    }

    // MARK: Display mode (bar / window / full screen)

    /// Puts the meter view into the window for the current mode and shows it.
    private func showHost() {
        let mode = displayMode
        let target: NSWindow = mode == .bar ? panel : window
        if meterView.window !== target {
            target.contentView = meterView
        }
        renderer.dashboardLayout = mode != .bar
        meterView.showsSettingsButton = mode != .bar
        meterView.layer?.cornerRadius = mode == .bar ? 6 : 0
        switch mode {
        case .bar:
            if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) } // orderOut after the animation
            else { window.orderOut(nil) }
            panel.orderFrontRegardless()
        case .window, .fullScreen:
            panel.orderOut(nil)
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(meterView)
            if (mode == .fullScreen) != window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
        }
        exitIdle()
    }

    private func setDisplayMode(_ mode: DisplayMode) {
        guard mode != displayMode else { return }
        displayMode = mode
        showHost()
    }

    /// Centers the window on `screen` at up to 80 % of its size.
    private func placeWindow(on screen: NSScreen?) {
        guard let screen = screen ?? NSScreen.main else { return }
        let vf = screen.visibleFrame
        let size = NSSize(width: min(1400, vf.width * 0.8), height: min(800, vf.height * 0.8))
        window.setFrame(NSRect(x: vf.midX - size.width / 2, y: vf.midY - size.height / 2,
                               width: size.width, height: size.height), display: true)
    }

    /// A screen other than `avoiding` (typically the second monitor), else the main screen.
    private static func secondaryScreen(avoiding: NSScreen?) -> NSScreen? {
        NSScreen.screens.first { $0 != (avoiding ?? NSScreen.main) } ?? NSScreen.main
    }

    /// Full screen on another monitor: leave full screen, move, then enter it again there.
    private var pendingScreen: NSScreen?
    /// Hide requested while in full screen: hide once the exit animation is done (stays in full-screen mode).
    private var pendingHide = false

    private func moveWindow(to screen: NSScreen) {
        if window.styleMask.contains(.fullScreen) {
            pendingScreen = screen
            window.toggleFullScreen(nil)
        } else {
            placeWindow(on: screen)
            if displayMode == .fullScreen { window.toggleFullScreen(nil) }
        }
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        if displayMode == .window { displayMode = .fullScreen } // green button
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        if let screen = pendingScreen {
            pendingScreen = nil
            placeWindow(on: screen)
            window.toggleFullScreen(nil)
        } else if pendingHide {
            pendingHide = false
            window.orderOut(nil)
            updatePaused()
        } else if displayMode == .bar {
            window.orderOut(nil)
        } else if displayMode == .fullScreen {
            displayMode = .window // green button / Esc
        }
    }

    /// The close button only hides the window: really closing it tears down MTKView's display link,
    /// which then never restarts when the window is shown again.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        visibilityChanged()
        return false
    }

    // MARK: Development helpers

    private var testSignalTimer: DispatchSourceTimer?

    /// Log sine sweep 40 Hz → 12 kHz (6 s) plus a bass note and noise; R is slightly delayed
    /// with its own noise, so the stereo displays show something realistic. 48 kHz, 240-frame blocks.
    private func startTestSignal() {
        let ring = ring, loudness = loudness, recorder = recorder
        loudness.configure(sampleRate: 48_000)
        analyzer.sampleRate = 48_000
        let frames = 240
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        var n = 0
        var phase = 0.0, bassPhase = 0.0
        var history = [Float](repeating: 0, count: 64)
        var seed: UInt32 = 0x1234_5678
        func noise() -> Float { // cheap LCG in ±0.04, so the generator barely shows up in CPU measurements
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return (Float(seed >> 8) / 16_777_216 - 0.5) * 0.08
        }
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
                buffer[2 * i] = mid + noise()
                buffer[2 * i + 1] = delayed + noise()
                n += 1
            }
            let input = StereoInput(left: buffer, right: buffer + 1, stride: 2, frames: frames)
            ring.write(input)
            loudness.process(input)
            recorder.process(input)
        }
        timer.resume()
        testSignalTimer = timer
    }

    private func writeSnapshots(to dir: String) {
        let renderer: Renderer = self.renderer
        let saved = Self.sections.map { renderer[keyPath: $0.path] }
        let all = Set(Self.sections.map(\.key))
        let savedDashboard = renderer.dashboardLayout
        let shots: [(String, Int, Int, Set<String>, Bool)] = [
            ("h-all", 2800, 144, all, false),
            ("h-default", 2400, 112, all.subtracting(["showSpectrogram", "showOscilloscope"]), false),
            ("h-scope", 1600, 112, ["showOscilloscope", "showMeters"], false),
            ("h-waveform", 1600, 112, ["showWaveform", "showMeters"], false),
            ("v-all", 260, 2000, all, false),
            // No CPU readout: offscreen snapshot rendering runs flat out and would show a meaningless value.
            ("window-all", 2400, 1400, all.subtracting(["showCPU"]), true),
            ("window-stereo", 1200, 900, ["showMeters", "showLoudness", "showGoniometer", "showCorrelation"], true),
        ]
        for (name, w, h, on, dashboard) in shots {
            renderer.dashboardLayout = dashboard
            for section in Self.sections { renderer[keyPath: section.path] = on.contains(section.key) }
            // A few frames so smoothing, auto gain and the spectrogram history settle.
            for _ in 0..<90 { _ = renderer.snapshot(width: w, height: h, scale: 2); usleep(16_000) }
            guard let image = renderer.snapshot(width: w, height: h, scale: 2),
                  let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "\(dir)/\(name).png") as CFURL,
                                                             "public.png" as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(dest, image, nil)
            CGImageDestinationFinalize(dest)
        }
        for (section, value) in zip(Self.sections, saved) { renderer[keyPath: section.path] = value }
        renderer.dashboardLayout = savedDashboard
        FileManager.default.createFile(atPath: "\(dir)/done", contents: nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        capture.stop()
        testSignalTimer?.cancel()
        if recorder.isRecording { // keep what was recorded: no audio thread is running any more
            if case .failure(let error) = recorder.stopAndWait() { NSLog("Take on quit: \(error)") }
        }
    }

    // MARK: Idle / visibility (no rendering at all when there is nothing to show)

    private func enterIdle() {
        guard !isIdle else { return }
        isIdle = true
        updatePaused()
        // The CPU readout would otherwise freeze at its last playing value: measure the paused
        // state for 1.5 s, then draw a single frame to show it.
        if renderer.showCPU {
            renderer.restartCPUMeasurement()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.isIdle, self.host.isVisible else { return }
                self.meterView.draw()
            }
        }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            // Same thresholds as entering idle, so it cannot flip back and forth.
            if self.ring.currentPeak() > Renderer.wakePeak || self.loudness.momentary > Renderer.silenceLufs {
                self.exitIdle()
            }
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

    /// The meter window was shown again (restored from the Dock, uncovered, …): wake up and draw
    /// fresh frames even if we were idle, so it never shows a stale picture. If it is still silent,
    /// the renderer goes idle again after a second.
    private var wasVisible = true

    private var hostVisible: Bool {
        let host = self.host
        return host.isVisible && !host.isMiniaturized && host.occlusionState.contains(.visible)
    }

    private func visibilityChanged() {
        let visible = hostVisible
        defer { wasVisible = visible }
        if visible && !wasVisible { exitIdle() } else { updatePaused() }
    }

    // MARK: Watchdog

    /// Safety net for window transitions (mode switches, full screen, minimize, hide/show): twice a
    /// second, catch visibility changes that came without a notification, and restart rendering if
    /// the view should be drawing but no frame arrived for a second. Costs next to nothing.
    private var watchdog: Timer?
    private var resumedAt: CFTimeInterval = 0

    private func startWatchdog() {
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.checkRendering() }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    private func checkRendering() {
        if hostVisible != wasVisible { visibilityChanged() }
        guard wasVisible, !isIdle, !renderingPaused else { return }
        let now = CACurrentMediaTime()
        guard now - renderer.lastFrameAt > 1, now - resumedAt > 1 else { return }
        // Should be drawing but nothing arrived for a second: build a new display link.
        makeDisplayLink()
        renderer.resetClock()
        resumedAt = now
    }

    // MARK: Frame clock

    /// Our own display link drives the frames (MTKView's built-in timer is off). It follows the view
    /// across windows and screens, and unlike MTKView's timer it can always be rebuilt; MTKView's never
    /// restarts after its window was closed.
    private var displayLink: CADisplayLink?
    private var renderingPaused: Bool {
        get { displayLink?.isPaused ?? true }
        set { displayLink?.isPaused = newValue }
    }

    private func makeDisplayLink() {
        let paused = displayLink?.isPaused ?? false
        displayLink?.invalidate()
        let link = meterView.displayLink(target: self, selector: #selector(renderTick(_:)))
        link.isPaused = paused
        link.add(to: .main, forMode: .common)
        displayLink = link
        applyFPS()
    }

    @objc private func renderTick(_ link: CADisplayLink) {
        meterView.draw()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if host.isMiniaturized { host.deminiaturize(nil) } else if !host.isVisible { showHost() }
        return true
    }

    private func updatePaused() {
        let host = self.host
        let visible = host.isVisible && !host.isMiniaturized && host.occlusionState.contains(.visible)
        let paused = isIdle || !visible
        if renderingPaused != paused {
            if !paused { renderer.resetClock(); resumedAt = CACurrentMediaTime() }
            renderingPaused = paused
        }
    }

    private func applyFPS() {
        let rate = Float(fps)
        displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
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
        addRecordingItems(to: menu)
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
        menu.addItem(item("Waveform History", #selector(toggleSection(_:)), "showWaveform", checked: renderer.showWaveform))
        menu.addItem(item("Oscilloscope", #selector(toggleSection(_:)), "showOscilloscope", checked: renderer.showOscilloscope))
        menu.addItem(item("Loudness (LUFS)", #selector(toggleSection(_:)), "showLoudness", checked: renderer.showLoudness))
        menu.addItem(item("Goniometer", #selector(toggleSection(_:)), "showGoniometer", checked: renderer.showGoniometer))
        menu.addItem(item("Correlation", #selector(toggleSection(_:)), "showCorrelation", checked: renderer.showCorrelation))
        menu.addItem(item("CPU Usage", #selector(toggleSection(_:)), "showCPU", checked: renderer.showCPU))
        menu.addItem(.separator())
        menu.addItem(item("Meter dB Scale", #selector(toggleMeterScale(_:)), nil, checked: renderer.showMeterScale))
        menu.addItem(item("Auto Gain (Goniometer, Oscilloscope)", #selector(toggleAutoGain(_:)), nil,
                          checked: renderer.goniometerAutoGain))
        let scopeMenu = NSMenu()
        for ms in [5, 10, 20, 50, 100] {
            scopeMenu.addItem(item("\(ms) ms", #selector(setScopeWindow(_:)), ms, checked: Int(renderer.scopeWindowMs) == ms))
        }
        scopeMenu.addItem(.separator())
        scopeMenu.addItem(item("Trigger (rising zero crossing)", #selector(toggleScopeTrigger(_:)), nil, checked: analyzer.scopeTrigger))
        scopeMenu.addItem(item("Mid (L+R)", #selector(setScopeStereo(_:)), false, checked: !renderer.scopeStereo))
        scopeMenu.addItem(item("L / R Overlay", #selector(setScopeStereo(_:)), true, checked: renderer.scopeStereo))
        menu.addItem(submenu("Oscilloscope", scopeMenu))
        let waveMenu = NSMenu()
        for sec in [5, 10, 20, 30] {
            waveMenu.addItem(item("\(sec) s", #selector(setWaveformSeconds(_:)), sec,
                                  checked: Int(renderer.waveform.seconds) == sec))
        }
        waveMenu.addItem(.separator())
        waveMenu.addItem(item("Frequency Coloring", #selector(toggleWaveformColor(_:)), nil, checked: renderer.waveformColored))
        menu.addItem(submenu("Waveform History", waveMenu))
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

        let displayMenu = NSMenu()
        for m in DisplayMode.allCases {
            displayMenu.addItem(item(m.rawValue, #selector(setDisplay(_:)), m.rawValue, checked: m == displayMode))
        }
        if NSScreen.screens.count > 1 {
            displayMenu.addItem(.separator())
            displayMenu.addItem(header("Window Screen"))
            for (i, screen) in NSScreen.screens.enumerated() {
                let it = item(screen.localizedName, #selector(setWindowScreen(_:)), i,
                              checked: displayMode != .bar && window.screen == screen)
                it.isEnabled = displayMode != .bar
                displayMenu.addItem(it)
            }
        }
        menu.addItem(submenu("Display", displayMenu))

        let isBar = displayMode == .bar
        let dockMenu = NSMenu()
        for e in DockEdge.allCases {
            dockMenu.addItem(item(e.rawValue + " Edge", #selector(setDock(_:)), e.rawValue, checked: e == dockEdge))
        }
        dockMenu.addItem(.separator())
        dockMenu.addItem(item("Free Floating", #selector(undock(_:)), nil, checked: dockEdge == nil))
        let dockItem = submenu("Dock", dockMenu)
        dockItem.isEnabled = isBar
        menu.addItem(dockItem)

        let thicknessMenu = NSMenu()
        for t in Self.thicknessSteps {
            thicknessMenu.addItem(item("\(Int(t)) pt", #selector(setThickness(_:)), Int(t), checked: thickness == t))
        }
        let thicknessItem = submenu("Thickness", thicknessMenu)
        thicknessItem.isEnabled = isBar
        menu.addItem(thicknessItem)

        let fpsMenu = NSMenu()
        for f in [30, 60, 120] {
            fpsMenu.addItem(item("\(f) fps", #selector(setFPS(_:)), f, checked: f == fps))
        }
        menu.addItem(submenu("Frame Rate", fpsMenu))

        let clickItem = item("Click-Through", #selector(toggleClickThrough(_:)), nil, checked: clickThrough)
        clickItem.isEnabled = isBar
        menu.addItem(clickItem)
        menu.addItem(item(host.isVisible ? "Hide Meter" : "Show Meter", #selector(toggleVisible(_:)), nil))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit audio_monitor", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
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

    /// Every view that can be shown or hidden, with its UserDefaults key.
    private static let sections: [(key: String, path: ReferenceWritableKeyPath<Renderer, Bool>)] = [
        ("showMeters", \.showMeters), ("showSpectrum", \.showSpectrum), ("showSpectrogram", \.showSpectrogram),
        ("showWaveform", \.showWaveform), ("showOscilloscope", \.showOscilloscope), ("showLoudness", \.showLoudness),
        ("showGoniometer", \.showGoniometer), ("showCorrelation", \.showCorrelation), ("showCPU", \.showCPU),
    ]

    @objc private func toggleSection(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String,
              let path = Self.sections.first(where: { $0.key == key })?.path else { return }
        let renderer: Renderer = self.renderer
        renderer[keyPath: path].toggle()
        if !Self.sections.contains(where: { renderer[keyPath: $0.path] }) { // keep at least one view
            renderer[keyPath: path] = true
            return
        }
        defaults.set(renderer[keyPath: path], forKey: key)
        exitIdle()
    }

    @objc private func toggleMeterScale(_ sender: NSMenuItem) {
        renderer.showMeterScale.toggle()
        defaults.set(renderer.showMeterScale, forKey: "showMeterScale")
        exitIdle()
    }

    @objc private func setWaveformSeconds(_ sender: NSMenuItem) {
        guard let sec = sender.representedObject as? Int else { return }
        renderer.waveform.seconds = Double(sec)
        defaults.set(Double(sec), forKey: "waveformSeconds")
    }

    @objc private func toggleWaveformColor(_ sender: NSMenuItem) {
        renderer.waveformColored.toggle()
        defaults.set(renderer.waveformColored, forKey: "waveformColored")
    }

    @objc private func setScopeWindow(_ sender: NSMenuItem) {
        guard let ms = sender.representedObject as? Int else { return }
        renderer.scopeWindowMs = Float(ms)
        defaults.set(Double(ms), forKey: "scopeWindowMs")
    }

    @objc private func toggleScopeTrigger(_ sender: NSMenuItem) {
        analyzer.scopeTrigger.toggle()
        defaults.set(analyzer.scopeTrigger, forKey: "scopeTrigger")
    }

    @objc private func setScopeStereo(_ sender: NSMenuItem) {
        guard let stereo = sender.representedObject as? Bool else { return }
        renderer.scopeStereo = stereo
        defaults.set(stereo, forKey: "scopeStereo")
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

    @objc private func setDisplay(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let m = DisplayMode(rawValue: raw) else { return }
        setDisplayMode(m)
    }

    @objc private func setWindowScreen(_ sender: NSMenuItem) {
        guard let i = sender.representedObject as? Int, i < NSScreen.screens.count else { return }
        moveWindow(to: NSScreen.screens[i])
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
        if host.isVisible {
            if window.styleMask.contains(.fullScreen) && displayMode != .bar {
                // Leave full screen first; hiding mid-animation leaves an empty full-screen space.
                pendingHide = true
                window.toggleFullScreen(nil)
            } else {
                host.orderOut(nil)
            }
        } else {
            showHost()
        }
        updatePaused()
    }
}

// MARK: - Analysis takes (recording for project desk)

extension AppDelegate {
    static let recordShortcut = "⌃⌥⌘R"

    private func setUpRecording() {
        recordBadge = NSTextField(labelWithString: "")
        recordBadge.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        recordBadge.textColor = .white
        recordBadge.alignment = .center
        recordBadge.wantsLayer = true
        recordBadge.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.9).cgColor
        recordBadge.layer?.cornerRadius = 4
        recordBadge.isHidden = true
        recordBadge.autoresizingMask = [.maxXMargin, .minYMargin]
        meterView.addSubview(recordBadge)

        recorder.onFinished = { [weak self] result, reason in self?.takeFinished(result, reason) }
        hotKey = HotKey.controlOptionCommand("R") { [weak self] in
            self?.toggleRecording()
        }
        if hotKey == nil { NSLog("audio_monitor: \(Self.recordShortcut) is taken by another app") }

        // AM_AUTORECORD=seconds → record one take after 1 s, print the result and quit (development).
        if let value = ProcessInfo.processInfo.environment["AM_AUTORECORD"], let seconds = Double(value) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self else { return }
                self.toggleRecording()
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { self.toggleRecording() }
            }
        }
    }

    private var canRecord: Bool { capture.isCapturing || testSignalTimer != nil }

    private var capturedSampleRate: Double { testSignalTimer != nil ? 48_000 : capture.sampleRate }

    @objc private func toggleRecording() {
        if recorder.isRecording {
            recorder.stop(.user)
            return
        }
        guard canRecord else {
            lastTakeMessage = "Not recording: no audio source (\(capture.status))"
            showBadge(lastTakeMessage!, flash: true)
            return
        }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        do {
            try recorder.start(inbox: inboxFolder, sampleRate: capturedSampleRate,
                               source: source == .ableton ? "ableton" : "system", appVersion: version)
        } catch {
            lastTakeMessage = "Take failed: \(error)"
            showBadge("Take failed", flash: true)
            return
        }
        updateRecordingIndicator()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.updateRecordingIndicator() }
        RunLoop.main.add(timer, forMode: .common)
        recordTimer = timer
    }

    private func takeFinished(_ result: Result<TakeRecorder.Take, TakeRecorder.Failure>,
                              _ reason: TakeRecorder.StopReason) {
        recordTimer?.invalidate()
        recordTimer = nil
        switch result {
        case .success(let take):
            var message = "Saved \(take.name).wav (\(Self.clock(take.duration)))"
            if take.droppedFrames > 0 { message += ", \(take.droppedFrames) frames dropped" }
            switch reason {
            case .maxDuration: message += ", stopped at the 30-minute limit"
            case .sourceRestarted: message += ", stopped because the audio source restarted"
            case .user: break
            }
            lastTakeMessage = message
            showBadge("Saved", flash: true)
        case .failure(let error):
            lastTakeMessage = "Take failed: \(error)"
            showBadge("Take failed", flash: true)
        }
        updateRecordingIndicator()
        if ProcessInfo.processInfo.environment["AM_AUTORECORD"] != nil {
            print(lastTakeMessage ?? "")
            NSApp.terminate(nil)
        }
    }

    private func updateRecordingIndicator() {
        let recording = recorder.isRecording
        statusItem.button?.image = NSImage(systemSymbolName: recording ? "record.circle.fill" : "waveform",
                                           accessibilityDescription: recording ? "audio_monitor (recording)" : "audio_monitor")
        statusItem.button?.contentTintColor = recording ? .systemRed : nil
        if recording, let started = recorder.startedAt {
            showBadge("● " + Self.clock(Date().timeIntervalSince(started)), flash: false)
        }
    }

    /// The badge sits in the top-left corner of the meter, so it is visible in the bar.
    private func showBadge(_ text: String, flash: Bool) {
        recordBadge.stringValue = text
        recordBadge.sizeToFit()
        let size = NSSize(width: recordBadge.frame.width + 8, height: 14)
        recordBadge.frame = NSRect(x: 4, y: meterView.bounds.height - size.height - 4, width: size.width, height: size.height)
        recordBadge.isHidden = false
        guard flash else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, !self.recorder.isRecording else { return }
            self.recordBadge.isHidden = true
        }
    }

    static func clock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    private func addRecordingItems(to menu: NSMenu) {
        let title: String
        if recorder.isRecording, let started = recorder.startedAt {
            title = "Stop Recording (\(Self.clock(Date().timeIntervalSince(started))))"
        } else {
            title = "Record Analysis Take"
        }
        let record = item("\(title)   \(Self.recordShortcut)", #selector(toggleRecording), nil)
        record.isEnabled = recorder.isRecording || canRecord
        menu.addItem(record)
        if let lastTakeMessage {
            let last = NSMenuItem(title: lastTakeMessage, action: nil, keyEquivalent: "")
            last.isEnabled = false
            menu.addItem(last)
        }
        let inboxMenu = NSMenu()
        let path = NSMenuItem(title: (inboxFolder.path as NSString).abbreviatingWithTildeInPath, action: nil, keyEquivalent: "")
        path.isEnabled = false
        inboxMenu.addItem(path)
        inboxMenu.addItem(item("Show in Finder", #selector(showInbox(_:)), nil))
        let choose = item("Choose Folder…", #selector(chooseInbox(_:)), nil)
        choose.isEnabled = !recorder.isRecording
        inboxMenu.addItem(choose)
        menu.addItem(submenu("Takes Inbox", inboxMenu))
    }

    @objc private func showInbox(_ sender: NSMenuItem) {
        try? FileManager.default.createDirectory(at: inboxFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([inboxFolder])
    }

    @objc private func chooseInbox(_ sender: NSMenuItem) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = inboxFolder
        panel.prompt = "Use as Inbox"
        NSApp.activate()
        if panel.runModal() == .OK, let url = panel.url { inboxFolder = url }
    }
}
