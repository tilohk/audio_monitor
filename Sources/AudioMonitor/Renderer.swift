import Accelerate
import MetalKit
import QuartzCore

/// One instanced rectangle. Everything on screen (bars, grid, text) is drawn as these, in one draw call.
struct Quad {
    var rect: SIMD4<Float>   // x, y, w, h in pixels, origin bottom-left
    var c0: SIMD4<Float>     // color (gradient start)
    var c1: SIMD4<Float>     // gradient end color, or glyph uv rect (u0, vTop, u1, vBottom)
    var params: SIMD4<Float> // x: gradient axis (0 = vertical, 1 = horizontal), y: 1 = glyph, 2 = spectrogram
}

private struct QuadWriter {
    let ptr: UnsafeMutablePointer<Quad>
    let capacity: Int
    var count = 0

    @inline(__always)
    mutating func add(_ x: Float, _ y: Float, _ w: Float, _ h: Float,
                      _ c0: SIMD4<Float>, _ c1: SIMD4<Float>? = nil, horizontalGradient: Bool = false) {
        guard count < capacity, w > 0, h > 0 else { return }
        ptr[count] = Quad(rect: SIMD4(x, y, w, h), c0: c0, c1: c1 ?? c0,
                          params: SIMD4(horizontalGradient ? 1 : 0, 0, 0, 0))
        count += 1
    }

    /// Spectrogram: c1.x = u of the oldest column, c1.y = u span; timeAlongY for vertical bars.
    mutating func spectrogram(_ r: SIMD4<Float>, uStart: Float, uSpan: Float, timeAlongY: Bool) {
        guard count < capacity, r.z > 0, r.w > 0 else { return }
        ptr[count] = Quad(rect: r, c0: SIMD4(1, 1, 1, 1), c1: SIMD4(uStart, uSpan, 0, 0),
                          params: SIMD4(0, 2, timeAlongY ? 1 : 0, 0))
        count += 1
    }

    @inline(__always)
    mutating func glyph(_ x: Float, _ y: Float, _ w: Float, _ h: Float, _ color: SIMD4<Float>, _ uv: SIMD4<Float>) {
        guard count < capacity else { return }
        ptr[count] = Quad(rect: SIMD4(x, y, w, h), c0: color, c1: uv, params: SIMD4(0, 1, 0, 0))
        count += 1
    }
}

private let shaderSource = """
#include <metal_stdlib>
using namespace metal;
struct Quad { float4 rect; float4 c0; float4 c1; float4 params; };
struct VOut { float4 pos [[position]]; float4 color; float2 uv; float mode; };
vertex VOut vmain(uint vid [[vertex_id]], uint iid [[instance_id]],
                  const device Quad* quads [[buffer(0)]], constant float2& viewport [[buffer(1)]]) {
    Quad q = quads[iid];
    float2 corner = float2(vid & 1, vid >> 1);
    float2 p = q.rect.xy + corner * q.rect.zw;
    VOut o;
    o.pos = float4(p / viewport * 2.0 - 1.0, 0.0, 1.0);
    o.mode = q.params.y;
    if (q.params.y > 1.5) { // spectrogram: u = time (wrapping ring of columns), v = frequency row
        float t = q.params.z > 0.5 ? corner.y : corner.x;
        float f = q.params.z > 0.5 ? corner.x : corner.y;
        o.color = q.c0;
        o.uv = float2(q.c1.x + t * q.c1.y, f);
    } else if (q.params.y > 0.5) {
        o.color = q.c0;
        o.uv = float2(mix(q.c1.x, q.c1.z, corner.x), mix(q.c1.w, q.c1.y, corner.y));
    } else {
        o.color = mix(q.c0, q.c1, q.params.x > 0.5 ? corner.x : corner.y);
        o.uv = float2(0.0);
    }
    return o;
}
float3 heat(float x) {
    const float3 c0 = float3(0.03, 0.02, 0.10), c1 = float3(0.28, 0.06, 0.48), c2 = float3(0.76, 0.17, 0.38);
    const float3 c3 = float3(0.98, 0.55, 0.14), c4 = float3(1.00, 0.97, 0.72);
    float t = clamp(x, 0.0, 1.0) * 4.0;
    if (t < 1.0) return mix(c0, c1, t);
    if (t < 2.0) return mix(c1, c2, t - 1.0);
    if (t < 3.0) return mix(c2, c3, t - 2.0);
    return mix(c3, c4, t - 3.0);
}
fragment float4 fmain(VOut in [[stage_in]], texture2d<float> atlas [[texture(0)]],
                      texture2d<float> spectrogram [[texture(1)]]) {
    if (in.mode > 1.5) {
        constexpr sampler sg(filter::linear, s_address::repeat, t_address::clamp_to_edge);
        float v = spectrogram.sample(sg, in.uv).r;
        return float4(heat(v), min(1.0, v * 3.0));
    }
    if (in.mode > 0.5) {
        constexpr sampler s(filter::linear);
        return float4(in.color.rgb, in.color.a * atlas.sample(s, in.uv).r);
    }
    return in.color;
}
"""

private enum Palette {
    static let background = MTLClearColor(red: 0.055, green: 0.058, blue: 0.066, alpha: 0.92)
    static let track = SIMD4<Float>(1, 1, 1, 0.06)
    static let grid = SIMD4<Float>(1, 1, 1, 0.07)
    static let gridStrong = SIMD4<Float>(1, 1, 1, 0.14)
    static let label = SIMD4<Float>(1, 1, 1, 0.42)
    static let text = SIMD4<Float>(1, 1, 1, 0.92)
    static let green = SIMD4<Float>(0.22, 0.85, 0.48, 1)
    static let yellow = SIMD4<Float>(0.98, 0.80, 0.22, 1)
    static let red = SIMD4<Float>(0.96, 0.30, 0.26, 1)
    static let specLow = SIMD4<Float>(0.13, 0.38, 0.85, 0.85)
    static let specHigh = SIMD4<Float>(0.50, 0.88, 1.00, 1.00)
    static let loudness = SIMD4<Float>(0.30, 0.82, 0.86, 1)
    static let goniometer = SIMD3<Float>(0.45, 0.95, 0.70)
    static let panel = SIMD4<Float>(1, 1, 1, 0.03)
    static let scopeMid = SIMD4<Float>(0.40, 0.88, 0.95, 1)
    static let scopeLeft = SIMD4<Float>(0.40, 0.85, 1.00, 0.85)
    static let scopeRight = SIMD4<Float>(1.00, 0.45, 0.65, 0.75)
}

final class Renderer: NSObject, MTKViewDelegate {
    let analyzer: Analyzer
    let loudness: LoudnessMeter
    var showMeters = true
    var showSpectrum = true
    var showLoudness = true
    /// dB numbers next to the level meters.
    var showMeterScale = true
    var showGoniometer = true
    var showSpectrogram = false
    var showOscilloscope = false
    var showWaveform = false
    /// Small readout of this app's own CPU usage (percent of one core, like Activity Monitor).
    var showCPU = false
    /// Color waveform history columns by their low / mid / high energy split.
    var waveformColored = true
    let waveform = WaveformHistory()
    /// Oscilloscope time window in milliseconds.
    var scopeWindowMs: Float = 20
    /// Overlay L and R instead of drawing the mid signal.
    var scopeStereo = false
    /// Visible history of the spectrogram in seconds.
    var spectrogramSeconds: Float = 10
    var showCorrelation = true
    /// Scales the goniometer so quiet material still fills the display.
    var goniometerAutoGain = true
    /// LUFS target for coloring and the target tick; nil = off.
    var loudnessTarget: Double? = -14
    /// Window / full-screen dashboard instead of a thin bar: analysis views as wide rows,
    /// meters, loudness and stereo in a column on the right.
    var dashboardLayout = false
    /// Called when everything has decayed to silence for a moment → caller can pause the view.
    var onIdle: (() -> Void)?

    // Display ranges
    let meterMinDb: Float = -60
    let spectrumMinDb: Float = -90
    let spectrumMaxDb: Float = 0
    let loudnessMinLufs: Float = -48

    /// Below this (EBU R128 absolute gate) a signal counts as silence.
    static let silenceLufs = -70.0
    /// Sample peak that wakes the view: the bottom of the meter scale (-60 dBFS).
    static let wakePeak: Float = 0.001

    // Static so the per-frame code never allocates.
    private static let gridFrequencies: [(Float, Bool)] = [(50, false), (100, true), (200, false), (500, false),
                                                           (1000, true), (2000, false), (5000, false), (10000, true)]
    private static let frequencyLabels: [(Float, StaticString)] = [(100, "100"), (1000, "1k"), (10000, "10k")]
    private static let scopeGridLevels: [Float] = [-0.5, 0, 0.5]
    private static let meterGridDb: [Float] = [-6, -12, -18, -24, -36, -48]
    /// Meter scale labels in priority order; a label is skipped if it would collide with one already placed.
    private static let meterLabels: [(Float, StaticString)] = [(0, "0"), (-6, "6"), (-12, "12"), (-24, "24"),
                                                               (-48, "48"), (-18, "18"), (-36, "36"), (-3, "3"), (-9, "9")]
    private var placedLabels = [Float](repeating: 0, count: 16)

    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let atlas: GlyphAtlas
    private let maxQuads = 16384
    /// Latest samples drawn as goniometer dots (~32 ms at 48 kHz), oldest faintest.
    private let goniometerPoints = 1536
    private var goniometerGain: Float = 1
    private var scopeGain: Float = 1
    private(set) var cpuPercent: Float = 0
    private var cpuLastWall: Double = 0
    private var cpuLastTime: Double = 0
    // Spectrogram: ring of columns in a texture; one tiny column upload per new column.
    private let spectrogramWidth = 1024
    private let spectrogramHeight = 512
    private let spectrogramTexture: MTLTexture
    private var spectrogramHead = 0 // next column to write = oldest column
    private var spectrogramPending: Float = 0
    private var buffers: [MTLBuffer]
    private var bufferIndex = 0
    private let inFlight = DispatchSemaphore(value: 3)
    private var lastTime: CFTimeInterval = 0
    private var silentSince: CFTimeInterval?
    private var scratch = [UInt8](repeating: 0, count: 16)
    /// Width of one loudness text row ("M" + gap + "-00.0") per pixel of row height.
    private let loudnessRowUnitWidth: Float

    init?(view: MTKView, analyzer: Analyzer, loudness: LoudnessMeter) {
        let sgDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 1024, height: 512, mipmapped: false)
        sgDesc.usage = .shaderRead
        sgDesc.storageMode = .shared
        guard let device = view.device, let queue = device.makeCommandQueue(),
              let atlas = GlyphAtlas(device: device),
              let sgTexture = device.makeTexture(descriptor: sgDesc) else { return nil }
        let zeros = [UInt8](repeating: 0, count: 1024 * 512)
        sgTexture.replace(region: MTLRegionMake2D(0, 0, 1024, 512), mipmapLevel: 0, withBytes: zeros, bytesPerRow: 1024)
        spectrogramTexture = sgTexture
        self.analyzer = analyzer
        self.loudness = loudness
        self.queue = queue
        self.atlas = atlas
        do {
            let lib = try device.makeLibrary(source: shaderSource, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = lib.makeFunction(name: "vmain")
            desc.fragmentFunction = lib.makeFunction(name: "fmain")
            let ca = desc.colorAttachments[0]!
            ca.pixelFormat = view.colorPixelFormat
            ca.isBlendingEnabled = true
            ca.sourceRGBBlendFactor = .sourceAlpha
            ca.destinationRGBBlendFactor = .oneMinusSourceAlpha
            ca.sourceAlphaBlendFactor = .one
            ca.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            pipeline = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            NSLog("Metal setup failed: \(error)")
            return nil
        }
        buffers = (0..<3).compactMap { _ in
            device.makeBuffer(length: MemoryLayout<Quad>.stride * 16384, options: .storageModeShared)
        }
        let sample: StaticString = "-00.0"
        let valueWidth = sample.withUTF8Buffer { atlas.width($0, height: atlas.cellHeight) }
        loudnessRowUnitWidth = (atlas.advance[Int(UInt8(ascii: "M"))] + valueWidth) / atlas.cellHeight + 0.35
        super.init()
        view.clearColor = Palette.background
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    /// Time of the last rendered frame (for the stall watchdog).
    private(set) var lastFrameAt: CFTimeInterval = 0
    func resetClock() { lastTime = 0; silentSince = nil }

    func draw(in view: MTKView) {
        let W = Float(view.drawableSize.width), H = Float(view.drawableSize.height)
        guard W > 2, H > 2 else { return }
        let s = Float(view.window?.backingScaleFactor ?? 2)
        // Grab the drawable as late as possible (lower latency, shorter hold time).
        renderFrame(W: W, H: H, s: s) {
            guard let rpd = view.currentRenderPassDescriptor, let drawable = view.currentDrawable else { return nil }
            return (rpd, drawable)
        }
    }

    /// Debug: renders one frame offscreen at `width`×`height` pixels and returns it as an image.
    func snapshot(width: Int, height: Int, scale: Float) -> CGImage? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        guard let texture = queue.device.makeTexture(descriptor: desc) else { return nil }
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        let bg = Palette.background
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: bg.red * bg.alpha, green: bg.green * bg.alpha,
                                                           blue: bg.blue * bg.alpha, alpha: 1)
        let cb = renderFrame(W: Float(width), H: Float(height), s: scale) { (rpd, nil) }
        cb?.waitUntilCompleted()
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    @discardableResult
    private func renderFrame(W: Float, H: Float, s: Float,
                             target: () -> (MTLRenderPassDescriptor, MTLDrawable?)?) -> MTLCommandBuffer? {
        let now = CACurrentMediaTime()
        lastFrameAt = now
        let dt = Float(lastTime == 0 ? 1.0 / 60 : min(0.1, now - lastTime))
        lastTime = now
        let horizontal = W >= H
        let showS = showSpectrum, showM = showMeters, showL = showLoudness
        let pad = 4 * s

        // MARK: Layout. The "flex" area goes to the spectrum, else the meters, else the loudness bar,
        // else the stereo section (goniometer + correlation).
        var spec: SIMD4<Float>?
        var meter: (SIMD4<Float>, Bool)?   // rect, level along x
        var loudText: SIMD4<Float>?
        var loudBar: (SIMD4<Float>, Bool)?
        var gonio: SIMD4<Float>?
        var corr: SIMD4<Float>?
        var rows = 0
        var rowH: Float = 0
        // Spectrum, spectrogram and oscilloscope share the flex area.
        let hasSpectral = showS || showSpectrogram || showOscilloscope || showWaveform
        var sgram: SIMD4<Float>?
        var scope: SIMD4<Float>?
        var wave: SIMD4<Float>?
        let loudBarIsFlex = showL && !hasSpectral && !showM
        let showStereo = showGoniometer || showCorrelation
        let stereoIsFlex = showStereo && !hasSpectral && !showM && !showL
        let corrH = 5 * s
        var cpu: SIMD4<Float>?
        var stereoArea = SIMD4(pad, pad, W - 2 * pad, H - 2 * pad)

        if dashboardLayout {
            layoutDashboard(W: W, H: H, s: s, pad: pad, corrH: corrH, hasSpectral: hasSpectral, showStereo: showStereo,
                            spec: &spec, sgram: &sgram, scope: &scope, wave: &wave, meter: &meter, loudText: &loudText,
                            loudBar: &loudBar, gonio: &gonio, corr: &corr, cpu: &cpu, rows: &rows, rowH: &rowH)
        } else if horizontal {
            let inner = H - 2 * pad
            var right = W - pad
            var left = pad
            if showCPU { // fixed at the left end
                let rowsH = min(inner, 28 * s)
                let cw = cpuTextWidth(height: inner >= 26 * s ? rowsH / 2 : min(inner, 14 * s), twoRows: inner >= 26 * s)
                cpu = SIMD4(left, pad + (inner - rowsH) / 2, cw, rowsH)
                left += cw + pad
                stereoArea = SIMD4(left, pad, W - pad - left, inner)
            }
            if showM && hasSpectral {
                let mw = 26 * s + (showMeterScale ? meterScaleColumnWidth(s) : 0)
                meter = (SIMD4(right - mw, pad, mw, inner), false)
                right -= mw + pad
            }
            if showL {
                rows = inner >= 30 * s ? 3 : inner >= 19 * s ? 2 : 1
                rowH = min(inner / Float(rows), 16 * s)
                let textW = loudnessRowUnitWidth * rowH
                if !loudBarIsFlex {
                    loudBar = (SIMD4(right - 8 * s, pad, 8 * s, inner), false)
                    right -= 8 * s + 4 * s
                }
                loudText = SIMD4(right - textW, pad + (inner - rowH * Float(rows)) / 2, textW, rowH * Float(rows))
                right -= textW + pad
                if loudBarIsFlex { loudBar = (SIMD4(left, pad, right - left, inner), true) }
            }
            if showStereo && !stereoIsFlex {
                if showGoniometer {
                    let corrSpace = showCorrelation ? corrH + 3 * s : 0
                    let side = inner - corrSpace
                    gonio = SIMD4(right - side, pad + corrSpace, side, side)
                    if showCorrelation { corr = SIMD4(right - side, pad, side, corrH) }
                    right -= side + pad
                } else {
                    let cw = 64 * s
                    corr = SIMD4(right - cw, pad + (inner - corrH) / 2, cw, corrH)
                    right -= cw + pad
                }
            }
            let flex = SIMD4(left, pad, right - left, inner)
            if hasSpectral { (spec, sgram, scope, wave) = splitFlex(flex, horizontal: true, pad: pad) }
            else if showM { meter = (flex, true) }
        } else {
            let inner = W - 2 * pad
            var bottom = pad
            var top = H - pad
            if showCPU { // fixed at the top, one row
                let ch = min(14 * s, inner / (cpuTextWidth(height: 1, twoRows: false)))
                cpu = SIMD4(pad, top - ch, inner, ch)
                top -= ch + pad
                stereoArea = SIMD4(pad, pad, inner, top - pad)
            }
            if showM { // L and R as two horizontal bars at the bottom, dB scale underneath
                let mh = 26 * s + (showMeterScale ? 11 * s : 0)
                meter = (SIMD4(pad, bottom, inner, mh), true)
                bottom += mh + pad
            }
            if showL {
                rows = 3
                rowH = min(16 * s, inner / loudnessRowUnitWidth)
                if !loudBarIsFlex {
                    loudBar = (SIMD4(pad, bottom, inner, 6 * s), true)
                    bottom += 6 * s + 3 * s
                }
                loudText = SIMD4(pad, bottom, inner, rowH * 3)
                bottom += rowH * 3 + pad
                if loudBarIsFlex { loudBar = (SIMD4(pad, bottom, inner, top - bottom), false) }
            }
            if showStereo && !stereoIsFlex {
                if showCorrelation {
                    corr = SIMD4(pad, bottom, inner, corrH)
                    bottom += corrH + 3 * s
                }
                if showGoniometer {
                    gonio = SIMD4(pad, bottom, inner, inner)
                    bottom += inner + pad
                }
            }
            let flex = SIMD4(pad, bottom, inner, top - bottom)
            if hasSpectral { (spec, sgram, scope, wave) = splitFlex(flex, horizontal: false, pad: pad) }
        }
        if stereoIsFlex && !dashboardLayout { // only the stereo section is visible: largest square, correlation below it
            let area = stereoArea
            let corrSpace = showCorrelation ? corrH + 3 * s : 0
            let side = showGoniometer ? min(area.z, area.w - corrSpace) : min(area.z, 160 * s)
            let x = area.x + (area.z - side) / 2
            let y = area.y + (area.w - side - corrSpace) / 2
            if showGoniometer { gonio = SIMD4(x, y + corrSpace, side, side) }
            if showCorrelation { corr = SIMD4(x, showGoniometer ? y : area.y + (area.w - corrH) / 2, side, corrH) }
        }

        // Orientation of the analysis views: time / frequency along x in horizontal bars and the dashboard.
        let viewsAlongX = horizontal || dashboardLayout
        let bandCount = spec.map { max(8, Int((viewsAlongX ? $0.z : $0.w) / (3 * s))) } ?? 0
        let scopeFrames = scope == nil ? 0 : max(16, Int(Double(scopeWindowMs) / 1000 * analyzer.sampleRate))
        analyzer.update(dt: dt, now: now, bandCount: bandCount,
                        spectrogramRows: sgram == nil ? 0 : spectrogramHeight, scopeFrames: scopeFrames)
        if sgram != nil { advanceSpectrogram(dt: dt) }

        inFlight.wait()
        let buffer = buffers[bufferIndex]
        bufferIndex = (bufferIndex + 1) % buffers.count
        var w = QuadWriter(ptr: buffer.contents().bindMemory(to: Quad.self, capacity: maxQuads), capacity: maxQuads)

        if let sgram { drawSpectrogram(&w, sgram, horizontal: viewsAlongX, s: s) }
        if let wave {
            waveform.update(ring: analyzer.ring, sampleRate: analyzer.sampleRate)
            drawWaveformHistory(&w, wave, horizontal: viewsAlongX, s: s)
        }
        if let scope { drawOscilloscope(&w, scope, horizontal: viewsAlongX, s: s, dt: dt) }
        if let spec { drawSpectrum(&w, spec, horizontal: viewsAlongX, s: s) }
        if let (r, alongX) = meter { drawMeters(&w, r, levelAlongX: alongX, s: s) }
        if let (r, alongX) = loudBar { drawLoudnessBar(&w, r, alongX: alongX, s: s) }
        if let loudText { drawLoudnessText(&w, loudText, rows: rows, rowHeight: rowH) }
        if let cpu {
            updateCPU(now: now)
            drawCPU(&w, cpu, twoRows: !dashboardLayout && horizontal && H - 2 * pad >= 26 * s)
        }
        if let gonio, gonio.z >= 16 * s { drawGoniometer(&w, gonio, s: s, dt: dt) }
        if let corr { drawCorrelation(&w, corr, s: s) }

        guard let (rpd, drawable) = target(),
              let cb = queue.makeCommandBuffer(), let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else {
            inFlight.signal()
            return nil
        }
        let sema = inFlight
        cb.addCompletedHandler { _ in sema.signal() }
        if w.count > 0 {
            enc.setRenderPipelineState(pipeline)
            enc.setVertexBuffer(buffer, offset: 0, index: 0)
            var viewport = SIMD2<Float>(W, H)
            enc.setVertexBytes(&viewport, length: MemoryLayout<SIMD2<Float>>.size, index: 1)
            enc.setFragmentTexture(atlas.texture, index: 0)
            enc.setFragmentTexture(spectrogramTexture, index: 1)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: w.count)
        }
        enc.endEncoding()
        if let drawable { cb.present(drawable) }
        cb.commit()

        // "Silent" = nothing visible is left and nothing audible is playing. DAWs often send a tiny
        // DC offset or noise floor (~-80 dBFS) while stopped; that must not keep us rendering.
        let silent = max(analyzer.peak.x, analyzer.peak.y) < meterMinDb
            && max(analyzer.hold.x, analyzer.hold.y) < meterMinDb
            && analyzer.bandsMax < spectrumMinDb
            && loudness.momentary < Self.silenceLufs
            && (!showL || loudness.shortTerm < Self.silenceLufs)
        if silent {
            if let since = silentSince {
                if now - since > 1.0 { silentSince = nil; onIdle?() }
            } else {
                silentSince = now
            }
        } else {
            silentSince = nil
        }
        return cb
    }

    // MARK: Dashboard layout

    /// Left: the analysis views stacked as full-width rows (spectrogram, waveform, scope, spectrum).
    /// Right column, top → bottom: CPU, goniometer + correlation, loudness readouts and bar, level meters.
    /// Without analysis views the column takes the whole window.
    private func layoutDashboard(W: Float, H: Float, s: Float, pad basePad: Float, corrH: Float, hasSpectral: Bool, showStereo: Bool,
                                 spec: inout SIMD4<Float>?, sgram: inout SIMD4<Float>?, scope: inout SIMD4<Float>?,
                                 wave: inout SIMD4<Float>?, meter: inout (SIMD4<Float>, Bool)?, loudText: inout SIMD4<Float>?,
                                 loudBar: inout (SIMD4<Float>, Bool)?, gonio: inout SIMD4<Float>?, corr: inout SIMD4<Float>?,
                                 cpu: inout SIMD4<Float>?, rows: inout Int, rowH: inout Float) {
        let pad = 2 * basePad // more air in a big window
        var right = W - pad
        if showMeters || showLoudness || showStereo || showCPU {
            let colW = hasSpectral ? min(max(W * 0.24, 200 * s), 380 * s) : min(W - 2 * pad, 420 * s)
            let x0 = hasSpectral ? right - colW : (W - colW) / 2 // centered when it is the only content
            var top = H - pad
            let bottom = pad
            if showCPU {
                let ch = min(16 * s, colW / cpuTextWidth(height: 1, twoRows: false))
                cpu = SIMD4(x0, top - ch, colW, ch)
                top -= ch + pad
            }
            if showGoniometer {
                let side = min(colW, (top - bottom) * (showMeters ? 0.5 : 0.75))
                gonio = SIMD4(x0 + (colW - side) / 2, top - side, side, side)
                top -= side + (showCorrelation ? 4 * s : pad)
            }
            if showCorrelation {
                let cw = showGoniometer ? gonio!.z : colW
                corr = SIMD4(x0 + (colW - cw) / 2, top - corrH, cw, corrH)
                top -= corrH + pad
            }
            if showLoudness {
                rows = 3
                rowH = min(22 * s, colW / loudnessRowUnitWidth)
                loudText = SIMD4(x0, top - rowH * 3, colW, rowH * 3)
                top -= rowH * 3 + 4 * s
                loudBar = (SIMD4(x0, top - 8 * s, colW, 8 * s), true)
                top -= 8 * s + pad
            }
            if showMeters && top - bottom > 40 * s { // two vertical bars, not wider than they need to be
                let mw = min(colW, 90 * s + (showMeterScale ? meterScaleColumnWidth(s) : 0))
                meter = (SIMD4(x0 + (colW - mw) / 2, bottom, mw, top - bottom), false)
            }
            right = x0 - pad
        }
        if hasSpectral {
            (spec, sgram, scope, wave) = splitFlex(SIMD4(pad, pad, right - pad, H - 2 * pad), horizontal: false, pad: pad)
        }
    }

    // MARK: Text

    private func drawText(_ w: inout QuadWriter, _ text: UnsafeBufferPointer<UInt8>,
                          x: Float, y: Float, height: Float, color: SIMD4<Float>) {
        let scale = height / atlas.cellHeight
        var pen = x
        for c in text where c < 128 {
            let uv = atlas.uv[Int(c)]
            if c != 32 && uv.z > uv.x {
                w.glyph(pen - atlas.padding * scale, y, atlas.cellWidth * scale, height, color, uv)
            }
            pen += atlas.advance[Int(c)] * scale
        }
    }

    private func drawText(_ w: inout QuadWriter, _ text: StaticString,
                          x: Float, y: Float, height: Float, color: SIMD4<Float>) {
        text.withUTF8Buffer { drawText(&w, $0, x: x, y: y, height: height, color: color) }
    }

    /// Formats LUFS as e.g. "-14.2" into `scratch` without allocating; "--.-" when below -70.
    private func formatLoudness(_ value: Double) -> Int {
        var n = 0
        func put(_ c: UInt8) { scratch[n] = c; n += 1 }
        guard value > -70 else {
            for c in "--.-".utf8 { put(c) }
            return n
        }
        let tenths = Int((abs(value) * 10).rounded())
        if value < 0 && tenths != 0 { put(UInt8(ascii: "-")) } else if value > 0 { put(UInt8(ascii: "+")) }
        let whole = tenths / 10
        if whole >= 10 { put(UInt8(ascii: "0") + UInt8(whole / 10 % 10)) }
        put(UInt8(ascii: "0") + UInt8(whole % 10))
        put(UInt8(ascii: "."))
        put(UInt8(ascii: "0") + UInt8(tenths % 10))
        return n
    }

    private func targetColor(_ value: Double) -> SIMD4<Float> {
        guard let target = loudnessTarget, value > -70 else { return Palette.text }
        let diff = value - target
        if abs(diff) <= 1 { return Palette.green }
        if diff > 3 { return Palette.red }
        if diff > 1 { return Palette.yellow }
        return Palette.text
    }

    // MARK: Loudness

    private func drawLoudnessText(_ w: inout QuadWriter, _ r: SIMD4<Float>, rows: Int, rowHeight h: Float) {
        // Priority when space is short: S, then I, then M. Displayed top to bottom: M, S, I.
        let m = loudness.momentary, st = loudness.shortTerm, i = loudness.integrated
        var y = r.y + r.w - h
        func row(_ label: StaticString, _ value: Double, color: SIMD4<Float>) {
            drawText(&w, label, x: r.x, y: y, height: h, color: Palette.label)
            let n = formatLoudness(value)
            scratch.withUnsafeBufferPointer { buf in
                let text = UnsafeBufferPointer(rebasing: buf[0..<n])
                let tw = atlas.width(text, height: h)
                drawText(&w, text, x: r.x + r.z - tw, y: y, height: h, color: color)
            }
            y -= h
        }
        if rows >= 3 { row("M", m, color: Palette.text) }
        if rows >= 1 { row("S", st, color: targetColor(st)) }
        if rows >= 2 { row("I", i, color: targetColor(i)) }
    }

    private func drawLoudnessBar(_ w: inout QuadWriter, _ r: SIMD4<Float>, alongX: Bool, s: Float) {
        let length = alongX ? r.z : r.w
        let range = -loudnessMinLufs
        func pos(_ lufs: Double) -> Float { min(1, max(0, (Float(lufs) - loudnessMinLufs) / range)) * length }
        func rect(_ a: Float, _ la: Float, _ c: SIMD4<Float>) {
            if alongX { w.add(r.x + a, r.y, la, r.w, c) } else { w.add(r.x, r.y + a, r.z, la, c) }
        }
        rect(0, length, Palette.track)
        rect(0, pos(loudness.momentary), Palette.loudness)
        if let target = loudnessTarget {
            let t = pos(target)
            rect(t - 0.75 * s, 1.5 * s, SIMD4(1, 1, 1, 0.75))
        }
    }

    // MARK: Spectrum

    private func drawSpectrum(_ w: inout QuadWriter, _ r: SIMD4<Float>, horizontal: Bool, s: Float) {
        let length = horizontal ? r.z : r.w
        let depth = horizontal ? r.w : r.z
        let hair = max(1, s * 0.5)

        // Frequency grid
        for (f, strong) in Self.gridFrequencies {
            let p = log10f(f / 20) / 3 * length
            if horizontal { w.add(r.x + p, r.y, hair, depth, strong ? Palette.gridStrong : Palette.grid) }
            else { w.add(r.x, r.y + p, depth, hair, strong ? Palette.gridStrong : Palette.grid) }
        }
        // Level grid every 12 dB
        var dbLine: Float = -12
        while dbLine > spectrumMinDb {
            let p = (dbLine - spectrumMinDb) / (spectrumMaxDb - spectrumMinDb) * depth
            if horizontal { w.add(r.x, r.y + p, length, hair, Palette.grid) }
            else { w.add(r.x + p, r.y, hair, length, Palette.grid) }
            dbLine -= 12
        }

        let n = analyzer.bandCount
        if n > 0 {
            let step = length / Float(n)
            let gap: Float = step >= 3 ? max(1, s * 0.5) : 0
            let range = spectrumMaxDb - spectrumMinDb
            let bands = analyzer.bands
            for i in 0..<n {
                let v = min(1, max(0, (bands[i] - spectrumMinDb) / range))
                guard v > 0.002 else { continue }
                let top = Palette.specLow + (Palette.specHigh - Palette.specLow) * v
                let pos = Float(i) * step
                if horizontal {
                    w.add(r.x + pos, r.y, step - gap, v * depth, Palette.specLow, top)
                } else {
                    w.add(r.x, r.y + pos, v * depth, step - gap, Palette.specLow, top, horizontalGradient: true)
                }
            }
        }

        // Frequency labels, only when there is room for them.
        let labelH = 11 * s
        guard depth >= 26 * s else { return }
        for (f, text) in Self.frequencyLabels {
            let p = log10f(f / 20) / 3 * length
            if horizontal { drawText(&w, text, x: r.x + p + 2 * s, y: r.y + s, height: labelH, color: Palette.label) }
            else { drawText(&w, text, x: r.x + 2 * s, y: r.y + p + s, height: labelH, color: Palette.label) }
        }
    }

    // MARK: Spectrogram

    /// Splits the flex area evenly between the visible views. Horizontal bars, left → right:
    /// spectrogram, waveform history, oscilloscope, spectrum (next to the meters).
    /// Vertical bars, top → bottom, same order.
    private func splitFlex(_ f: SIMD4<Float>, horizontal: Bool, pad: Float)
        -> (spectrum: SIMD4<Float>?, spectrogram: SIMD4<Float>?, scope: SIMD4<Float>?, waveform: SIMD4<Float>?) {
        let n = Float((showSpectrogram ? 1 : 0) + (showWaveform ? 1 : 0) + (showOscilloscope ? 1 : 0) + (showSpectrum ? 1 : 0))
        guard n > 0 else { return (nil, nil, nil, nil) }
        let extent = ((horizontal ? f.z : f.w) - pad * (n - 1)) / n
        var cursor: Float = 0
        func next(_ on: Bool) -> SIMD4<Float>? {
            guard on else { return nil }
            defer { cursor += extent + pad }
            return horizontal ? SIMD4(f.x + cursor, f.y, extent, f.w)
                              : SIMD4(f.x, f.y + f.w - cursor - extent, f.z, extent)
        }
        let sg = next(showSpectrogram), wf = next(showWaveform), sc = next(showOscilloscope), sp = next(showSpectrum)
        return (sp, sg, sc, wf)
    }

    /// Scrolls at a fixed rate independent of the frame rate: writes as many columns as are due.
    private func advanceSpectrogram(dt: Float) {
        spectrogramPending += dt * Float(spectrogramWidth) / max(1, spectrogramSeconds)
        let due = min(Int(spectrogramPending), spectrogramWidth)
        spectrogramPending -= Float(due)
        guard due > 0 else { return }
        let column = analyzer.spectrogramColumn
        for _ in 0..<due {
            spectrogramTexture.replace(region: MTLRegionMake2D(spectrogramHead, 0, 1, spectrogramHeight),
                                       mipmapLevel: 0, withBytes: column, bytesPerRow: 1)
            spectrogramHead = (spectrogramHead + 1) % spectrogramWidth
        }
    }

    /// Horizontal bars: time runs left → right (newest at the right), low frequencies at the bottom.
    /// Vertical bars: time runs bottom → top (newest at the top), low frequencies on the left.
    private func drawSpectrogram(_ w: inout QuadWriter, _ r: SIMD4<Float>, horizontal: Bool, s: Float) {
        let width = Float(spectrogramWidth)
        w.spectrogram(r, uStart: (Float(spectrogramHead) + 0.5) / width, uSpan: (width - 1) / width,
                      timeAlongY: !horizontal)
        let freqExtent = horizontal ? r.w : r.z
        guard freqExtent >= 26 * s else { return }
        let labelH = 11 * s
        for (f, text) in Self.frequencyLabels {
            let p = log10f(f / 20) / 3 * freqExtent
            if horizontal { drawText(&w, text, x: r.x + 2 * s, y: r.y + p - labelH * 0.5, height: labelH, color: Palette.label) }
            else { drawText(&w, text, x: r.x + p + 2 * s, y: r.y + s, height: labelH, color: Palette.label) }
        }
        drawSettingLabel(&w, r, value: Int(spectrogramSeconds.rounded()), unit: " s", s: s)
    }

    // MARK: CPU

    /// Own CPU time (user + system, all threads incl. the audio IO thread) per wall second, once a second.
    private static func processCPUTime() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }

    /// Starts a fresh measurement window now, e.g. when rendering pauses, so the next reading
    /// reflects only what happens from here on.
    func restartCPUMeasurement() {
        cpuLastWall = CACurrentMediaTime()
        cpuLastTime = Self.processCPUTime()
    }

    private func updateCPU(now: Double) {
        let cpuTime = Self.processCPUTime()
        if cpuLastWall == 0 {
            cpuLastWall = now; cpuLastTime = cpuTime
        } else if now - cpuLastWall >= 1 {
            cpuPercent = Float((cpuTime - cpuLastTime) / (now - cpuLastWall) * 100)
            cpuLastWall = now; cpuLastTime = cpuTime
        }
    }

    /// Width for "CPU" + "100.0%" (one row) or the wider of the two (two rows) at `height`.
    private func cpuTextWidth(height: Float, twoRows: Bool) -> Float {
        let label: StaticString = "CPU", value: StaticString = "99.9%"
        let lw = label.withUTF8Buffer { atlas.width($0, height: height) }
        let vw = value.withUTF8Buffer { atlas.width($0, height: height) }
        return twoRows ? max(lw, vw) : lw + vw + height * 0.35
    }

    private func drawCPU(_ w: inout QuadWriter, _ r: SIMD4<Float>, twoRows: Bool) {
        var n = 0
        let tenths = Int((cpuPercent * 10).rounded())
        let whole = tenths / 10
        if whole >= 100 { scratch[n] = UInt8(ascii: "0") + UInt8(whole / 100 % 10); n += 1 }
        if whole >= 10 { scratch[n] = UInt8(ascii: "0") + UInt8(whole / 10 % 10); n += 1 }
        scratch[n] = UInt8(ascii: "0") + UInt8(whole % 10); n += 1
        if whole < 100 { scratch[n] = UInt8(ascii: "."); n += 1; scratch[n] = UInt8(ascii: "0") + UInt8(tenths % 10); n += 1 }
        scratch[n] = UInt8(ascii: "%"); n += 1
        let h = twoRows ? r.w / 2 : r.w
        let label: StaticString = "CPU"
        drawText(&w, label, x: r.x, y: r.y + r.w - h, height: h, color: Palette.label)
        scratch.withUnsafeBufferPointer { b in
            let text = UnsafeBufferPointer(rebasing: b[0..<n])
            let tw = atlas.width(text, height: h)
            if twoRows { drawText(&w, text, x: r.x, y: r.y, height: h, color: Palette.text) }
            else { drawText(&w, text, x: r.x + r.z - tw, y: r.y, height: h, color: Palette.text) }
        }
    }

    // MARK: Setting labels


    /// Small corner label showing a view's time setting, e.g. "20 ms" or "10 s" (top-right).
    private func drawSettingLabel(_ w: inout QuadWriter, _ r: SIMD4<Float>, value: Int, unit: StaticString, s: Float) {
        let labelH = 11 * s
        guard min(r.z, r.w) >= 26 * s else { return }
        var n = 0
        if value >= 100 { scratch[n] = UInt8(ascii: "0") + UInt8(value / 100 % 10); n += 1 }
        if value >= 10 { scratch[n] = UInt8(ascii: "0") + UInt8(value / 10 % 10); n += 1 }
        scratch[n] = UInt8(ascii: "0") + UInt8(value % 10); n += 1
        unit.withUTF8Buffer { for c in $0 { scratch[n] = c; n += 1 } }
        scratch.withUnsafeBufferPointer { b in
            let text = UnsafeBufferPointer(rebasing: b[0..<n])
            let tw = atlas.width(text, height: labelH)
            drawText(&w, text, x: r.x + r.z - tw - 3 * s, y: r.y + r.w - labelH - s, height: labelH, color: Palette.label)
        }
    }

    // MARK: Waveform history

    /// Mirrored around the center line: outer bar = peak (translucent), inner bar = RMS (solid).
    /// Horizontal bars: time left → right (newest right). Vertical bars: bottom → top (newest top).
    private func drawWaveformHistory(_ w: inout QuadWriter, _ r: SIMD4<Float>, horizontal: Bool, s: Float) {
        let timeExtent = horizontal ? r.z : r.w
        let ampExtent = horizontal ? r.w : r.z
        let half = ampExtent / 2
        let hair = max(1, 0.5 * s)
        w.add(r.x, r.y, r.z, r.w, Palette.panel)
        if horizontal { w.add(r.x, r.y + half - hair / 2, r.z, hair, Palette.grid) }
        else { w.add(r.x + half - hair / 2, r.y, hair, r.w, Palette.grid) }

        let n = WaveformHistory.columnCount
        let columns = max(2, Int(timeExtent / s))
        let colSize = timeExtent / Float(columns)
        let head = waveform.head
        let mono = SIMD3<Float>(Palette.scopeMid.x, Palette.scopeMid.y, Palette.scopeMid.z)
        for c in 0..<columns {
            // Data columns covered by this display column (at least one, so narrow bars stretch).
            let k0 = c * n / columns
            let k1 = max(k0, (c + 1) * n / columns - 1)
            var p: Float = 0, q: Float = 0, best = (head + k0) % n
            for k in k0...k1 {
                let i = (head + k) % n
                if waveform.peak[i] > p { p = waveform.peak[i]; best = i }
                q = max(q, waveform.rms[i])
            }
            guard p > 1e-4 else { continue }
            let rgb = waveformColored ? waveform.color[best] : mono
            let outer = min(p, 1) * half, inner = min(q, 1) * half
            let t = Float(c) * colSize
            let thin = max(outer * 2, hair)
            if horizontal {
                w.add(r.x + t, r.y + half - thin / 2, colSize, thin, SIMD4(rgb.x, rgb.y, rgb.z, 0.45))
                w.add(r.x + t, r.y + half - inner, colSize, inner * 2, SIMD4(rgb.x, rgb.y, rgb.z, 1))
            } else {
                w.add(r.x + half - thin / 2, r.y + t, thin, colSize, SIMD4(rgb.x, rgb.y, rgb.z, 0.45))
                w.add(r.x + half - inner, r.y + t, inner * 2, colSize, SIMD4(rgb.x, rgb.y, rgb.z, 1))
            }
        }
        drawSettingLabel(&w, r, value: Int(waveform.seconds.rounded()), unit: " s", s: s)
    }

    // MARK: Oscilloscope

    /// Waveform drawn as one min/max bar per point column (continuous at any zoom).
    /// Horizontal bars: time left → right. Vertical bars: time bottom → top, amplitude across.
    private func drawOscilloscope(_ w: inout QuadWriter, _ r: SIMD4<Float>, horizontal: Bool, s: Float, dt: Float) {
        let timeExtent = horizontal ? r.z : r.w
        let ampExtent = horizontal ? r.w : r.z
        let half = ampExtent / 2
        let hair = max(1, 0.5 * s)
        w.add(r.x, r.y, r.z, r.w, Palette.panel)
        for level in Self.scopeGridLevels {
            let p = half + level * half - hair / 2
            if horizontal { w.add(r.x, r.y + p, r.z, hair, level == 0 ? Palette.gridStrong : Palette.grid) }
            else { w.add(r.x + p, r.y, hair, r.w, level == 0 ? Palette.gridStrong : Palette.grid) }
        }

        let frames = analyzer.scopeFrames
        guard frames > 1 else { return }
        let buf = analyzer.scopeBuffer + analyzer.scopeStart * 2

        // Auto gain on the displayed window: shrink fast, grow slowly, +24 dB max, hold in silence.
        var peak: Float = 0
        vDSP_maxmgv(buf, 1, &peak, vDSP_Length(frames * 2))
        if goniometerAutoGain {
            if peak > 1e-4 {
                let target = min(16, max(1, 0.9 / peak))
                let rate: Float = target < scopeGain ? 12 : 1.5
                scopeGain += (target - scopeGain) * min(1, dt * rate)
            }
        } else {
            scopeGain = 1
        }

        let columns = max(2, Int(timeExtent / s))
        let colSize = timeExtent / Float(columns)
        let framesPerColumn = Float(frames - 1) / Float(columns)
        let g = scopeGain * half
        let thickness = max(1.5 * s, 1)
        let channels = scopeStereo ? 2 : 1

        for ch in 0..<channels {
            let color = scopeStereo ? (ch == 0 ? Palette.scopeLeft : Palette.scopeRight) : Palette.scopeMid
            @inline(__always) func sample(_ i: Int) -> Float {
                scopeStereo ? buf[2 * i + ch] : (buf[2 * i] + buf[2 * i + 1]) * 0.5
            }
            @inline(__always) func at(_ x: Float) -> Float {
                let i = min(Int(x), frames - 2)
                let f = x - Float(i)
                let a = sample(i)
                return a + (sample(i + 1) - a) * f
            }
            var prev = at(0)
            for c in 0..<columns {
                let b = Float(c + 1) * framesPerColumn
                let next = at(b)
                var lo = min(prev, next), hi = max(prev, next)
                let first = Int(Float(c) * framesPerColumn) + 1
                let last = min(Int(b), frames - 1)
                if first <= last {
                    for i in first...last { let v = sample(i); lo = min(lo, v); hi = max(hi, v) }
                }
                prev = next
                let a0 = min(max(half + lo * g, 0), ampExtent)
                let a1 = min(max(half + hi * g, 0), ampExtent)
                let span = max(a1 - a0, thickness)
                let a = (a0 + a1 - span) / 2
                let t = Float(c) * colSize
                if horizontal { w.add(r.x + t, r.y + a, colSize, span, color) }
                else { w.add(r.x + a, r.y + t, span, colSize, color) }
            }
        }

        drawSettingLabel(&w, r, value: Int(scopeWindowMs.rounded()), unit: " ms", s: s)
    }

    // MARK: Stereo

    /// Vectorscope: side (R-L) on x, mid (L+R) on y. Mono = vertical line, out of phase = horizontal.
    private func drawGoniometer(_ w: inout QuadWriter, _ r: SIMD4<Float>, s: Float, dt: Float) {
        let side = r.z, half = side / 2
        let cx = r.x + half, cy = r.y + half
        let hair = max(1, 0.5 * s)
        w.add(r.x, r.y, side, side, Palette.panel)
        w.add(cx - hair / 2, r.y, hair, side, Palette.grid) // M axis
        w.add(r.x, cy - hair / 2, side, hair, Palette.grid) // S axis
        let dot = max(1, s)
        for i in 1...10 { // dotted L / R axes (45°)
            let t = Float(i) / 10 * half
            w.add(cx - t - dot / 2, cy + t - dot / 2, dot, dot, Palette.gridStrong)
            w.add(cx + t - dot / 2, cy + t - dot / 2, dot, dot, Palette.gridStrong)
        }

        let n = goniometerPoints
        let g = goniometerGain * half
        let size = max(1.5 * s, side / 160)
        var peak: Float = 0
        var i = 0
        analyzer.ring.withLatest(frames: n) { p, count in
            for k in 0..<count {
                let l = p[2 &* k], rr = p[2 &* k &+ 1]
                let x = (rr - l) * 0.5, y = (l + rr) * 0.5
                peak = max(peak, max(abs(x), abs(y)))
                let px = min(max(x * g, -half), half), py = min(max(y * g, -half), half)
                let c = Palette.goniometer
                w.add(cx + px - size / 2, cy + py - size / 2, size, size,
                      SIMD4(c.x, c.y, c.z, 0.12 + 0.55 * Float(i) / Float(n)))
                i &+= 1
            }
        }

        // Auto gain: shrink fast when the signal gets louder, grow slowly. +24 dB max, hold in silence.
        if goniometerAutoGain {
            if peak > 1e-4 {
                let target = min(16, max(1, 0.85 / peak))
                let rate: Float = target < goniometerGain ? 12 : 1.5
                goniometerGain += (target - goniometerGain) * min(1, dt * rate)
            }
        } else {
            goniometerGain = 1
        }

        if side >= 40 * s {
            let h = 10 * s
            drawText(&w, "L", x: r.x + 3 * s, y: r.y + side - h - s, height: h, color: Palette.label)
            let rw: StaticString = "R"
            let tw = rw.withUTF8Buffer { atlas.width($0, height: h) }
            drawText(&w, rw, x: r.x + side - tw - 3 * s, y: r.y + side - h - s, height: h, color: Palette.label)
        }
    }

    /// Correlation bar from -1 (left) to +1 (right), filled from the center.
    private func drawCorrelation(_ w: inout QuadWriter, _ r: SIMD4<Float>, s: Float) {
        let c = analyzer.correlation
        let mid = r.x + r.z / 2
        let pos = r.x + (c + 1) / 2 * r.z
        let color = c < 0 ? Palette.red : c < 0.3 ? Palette.yellow : Palette.green
        w.add(r.x, r.y, r.z, r.w, Palette.track)
        var faded = color; faded.w = 0.45
        w.add(min(mid, pos), r.y, abs(pos - mid), r.w, faded)
        let marker = 2 * s
        w.add(min(max(pos - marker / 2, r.x), r.x + r.z - marker), r.y - s, marker, r.w + 2 * s, color)
        w.add(mid - max(1, 0.5 * s) / 2, r.y - s, max(1, 0.5 * s), r.w + 2 * s, SIMD4(1, 1, 1, 0.5))
    }

    // MARK: Meters

    private func meterScaleColumnWidth(_ s: Float) -> Float {
        let widest: StaticString = "48"
        return widest.withUTF8Buffer { atlas.width($0, height: 11 * s) } + 3 * s
    }

    private func drawMeters(_ w: inout QuadWriter, _ full: SIMD4<Float>, levelAlongX: Bool, s: Float) {
        // Carve out room for the dB scale: a column left of vertical bars, a row below horizontal ones.
        var r = full
        var scaleArea: SIMD4<Float>?
        let labelH = 11 * s
        if showMeterScale {
            if levelAlongX {
                if r.w >= labelH + 10 * s {
                    scaleArea = SIMD4(r.x, r.y, r.z, labelH)
                    r.y += labelH; r.w -= labelH
                }
            } else {
                let colW = meterScaleColumnWidth(s)
                if r.z >= colW + 10 * s {
                    scaleArea = SIMD4(r.x, r.y, colW, r.w)
                    r.x += colW; r.z -= colW
                }
            }
        }

        // Work in meter-local coordinates: a = along the level axis, b = across.
        let length = levelAlongX ? r.z : r.w
        let across = levelAlongX ? r.w : r.z
        let clipSize = 3 * s
        let gap = max(2, 2 * s)
        let barLen = length - clipSize - gap
        let barW = (across - gap) / 2

        func rect(_ a: Float, _ b: Float, _ la: Float, _ lb: Float, _ c: SIMD4<Float>) {
            if levelAlongX { w.add(r.x + a, r.y + b, la, lb, c) }
            else { w.add(r.x + b, r.y + a, lb, la, c) }
        }
        func level(_ db: Float) -> Float { min(1, max(0, (db - meterMinDb) / -meterMinDb)) * barLen }

        let zoneYellow = level(-12), zoneRed = level(-3)
        func zoned(_ b: Float, _ end: Float, alpha: Float) {
            var c = Palette.green; c.w = alpha
            rect(0, b, min(end, zoneYellow), barW, c)
            if end > zoneYellow { c = Palette.yellow; c.w = alpha; rect(zoneYellow, b, min(end, zoneRed) - zoneYellow, barW, c) }
            if end > zoneRed { c = Palette.red; c.w = alpha; rect(zoneRed, b, end - zoneRed, barW, c) }
        }
        func zoneColor(_ a: Float) -> SIMD4<Float> { a >= zoneRed ? Palette.red : a >= zoneYellow ? Palette.yellow : Palette.green }

        for ch in 0..<2 {
            let b = Float(ch) * (barW + gap)
            rect(0, b, barLen, barW, Palette.track)
            zoned(b, level(analyzer.peak[ch]), alpha: 0.35)          // sample peak (light)
            zoned(b, level(analyzer.rms[ch]), alpha: 1.0)            // RMS (solid)
            let h = level(analyzer.hold[ch])
            if h > 0 { rect(h - 1.5 * s, b, 1.5 * s, barW, zoneColor(h)) } // peak hold
            rect(barLen + gap, b, clipSize, barW, analyzer.clipped ? Palette.red : Palette.track)
        }
        for db in Self.meterGridDb {
            rect(level(db), 0, max(1, s * 0.5), across, Palette.grid)
        }

        guard let area = scaleArea else { return }
        // Digits fill ~52 % of the glyph cell height and sit roughly centered in it.
        let digitH = labelH * 0.52
        var placed = 0
        for (db, text) in Self.meterLabels {
            let pos = level(db)
            text.withUTF8Buffer { buf in
                let tw = atlas.width(buf, height: labelH)
                let minSpacing = levelAlongX ? tw + 4 * s : digitH + 3 * s
                for i in 0..<placed where abs(placedLabels[i] - pos) < minSpacing { return }
                guard placed < placedLabels.count else { return }
                placedLabels[placed] = pos
                placed += 1
                if levelAlongX {
                    let x = min(max(r.x + pos - tw / 2, r.x), r.x + r.z - tw)
                    drawText(&w, buf, x: x, y: area.y, height: labelH, color: Palette.label)
                } else {
                    let y = min(max(r.y + pos - labelH * 0.5, r.y - labelH * 0.2), r.y + r.w - labelH * 0.78)
                    drawText(&w, buf, x: area.x + area.z - 2 * s - tw, y: y, height: labelH, color: Palette.label)
                }
            }
        }
    }
}
