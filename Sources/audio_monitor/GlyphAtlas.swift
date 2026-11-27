import AppKit
import CoreText
import Metal

/// A tiny ASCII glyph atlas rendered once with CoreText into an 8-bit texture.
/// Text is then drawn as ordinary instanced quads in the same draw call as everything else.
final class GlyphAtlas {
    static let characters = "0123456789.-+ LUFSMIRCPdBkHzinfms:%"

    let texture: MTLTexture
    /// Per ASCII code: texture rect (u0, vTop, u1, vBottom); zero width if missing.
    private(set) var uv = [SIMD4<Float>](repeating: .zero, count: 128)
    /// Per ASCII code: advance in atlas pixels.
    private(set) var advance = [Float](repeating: 0, count: 128)
    let cellWidth: Float
    let cellHeight: Float
    let padding: Float

    init?(device: MTLDevice, fontSize: CGFloat = 40) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold) as CTFont
        let chars = Array(Self.characters.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: chars.count)
        guard CTFontGetGlyphsForCharacters(font, chars, &glyphs, chars.count) else { return nil }
        var advances = [CGSize](repeating: .zero, count: chars.count)
        CTFontGetAdvancesForGlyphs(font, .horizontal, glyphs, &advances, chars.count)

        let pad: CGFloat = 3
        let ascent = CTFontGetAscent(font), descent = CTFontGetDescent(font)
        let cellW = ceil(advances.map(\.width).max() ?? fontSize) + 2 * pad
        let cellH = ceil(ascent + descent) + 2 * pad
        let width = Int(cellW) * chars.count, height = Int(cellH)

        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.setAllowsFontSmoothing(false)
        for i in 0..<chars.count {
            var glyph = glyphs[i]
            var pos = CGPoint(x: CGFloat(i) * cellW + pad, y: pad + descent)
            CTFontDrawGlyphs(font, &glyph, &pos, 1, ctx)
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: width, height: height, mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc), let data = ctx.data else { return nil }
        tex.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: data, bytesPerRow: width)
        texture = tex

        cellWidth = Float(cellW)
        cellHeight = Float(cellH)
        padding = Float(pad)
        for (i, c) in chars.enumerated() where c < 128 {
            uv[Int(c)] = SIMD4(Float(CGFloat(i) * cellW) / Float(width), 0,
                               Float(CGFloat(i + 1) * cellW) / Float(width), 1)
            advance[Int(c)] = Float(advances[i].width)
        }
    }

    /// Width in pixels of ASCII text drawn at `height` pixels (cell height).
    func width(_ text: UnsafeBufferPointer<UInt8>, height: Float) -> Float {
        let scale = height / cellHeight
        var w: Float = 0
        for c in text where c < 128 { w += advance[Int(c)] * scale }
        return w
    }
}
