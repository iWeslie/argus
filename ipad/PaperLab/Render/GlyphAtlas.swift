// =====================================================================
// ARGUS (iPad) — glyph atlas
//   JetBrains Mono (variable, wght 100–800) rasterised by Core Text on demand
//   into one R8 atlas: one entry per (weight, device-px size quantised to
//   1/4 px, horizontal sub-pixel phase 0/¼/½/¾). Glyph quads are then placed
//   at integer device pixels and sampled 1:1 — the same grey-scale AA,
//   sub-pixel positioned text Chrome's canvas produces, at native Retina
//   resolution. Characters JetBrains Mono lacks (𝔼, ∫ …) fall back to the
//   system font Core Text picks for them.
// =====================================================================
import Foundation
import CoreText
import CoreGraphics
import Metal

struct Glyph {
    var u0: Float = 0, v0: Float = 0, u1: Float = 0, v1: Float = 0
    var left: Float = 0      // bitmap left edge relative to the pen position (device px)
    var top: Float = 0       // bitmap top edge relative to the baseline (device px, y down: negative = above)
    var w: Float = 0, h: Float = 0
    var advance: Float = 0   // device px
    var empty = true
}

/// one (weight, size) instance: Core Text font + glyph caches for the 4 sub-pixel phases
final class FontInstance {
    let weight: Int
    let px: Double               // device px size
    let ct: CTFont
    let ascent: Double, descent: Double
    let advance: Double          // monospace advance (device px)
    var ascii: [Int32]           // 95 printable ASCII x 4 phases -> glyph index (+1), 0 = not yet
    var other: [UInt64: Int32] = [:]
    init(weight: Int, px: Double, ct: CTFont) {
        self.weight = weight; self.px = px; self.ct = ct
        ascent = Double(CTFontGetAscent(ct)); descent = Double(CTFontGetDescent(ct))
        var g: CGGlyph = 0
        var ch: UniChar = 0x30
        CTFontGetGlyphsForCharacters(ct, &ch, &g, 1)
        var adv = CGSize.zero
        CTFontGetAdvancesForGlyphs(ct, .horizontal, &g, &adv, 1)
        advance = Double(adv.width)
        ascii = [Int32](repeating: 0, count: 95 * 4)
    }
}

final class GlyphAtlas {
    static var shared: GlyphAtlas!

    private(set) var texture: MTLTexture
    private(set) var size: Int
    private var shelfX = 1, shelfY = 1, shelfH = 0
    private(set) var glyphs: [Glyph] = []
    private var instances: [Int: FontInstance] = [:]
    private var baseDescriptor: CTFontDescriptor
    private var weightDescs: [Int: CTFontDescriptor] = [:]
    let device: MTLDevice
    /// em-relative metrics of JetBrains Mono (hhea), for canvas textBaseline math
    let emAscent: Double, emDescent: Double
    /// advance / size of each non-ASCII scalar (fallback glyphs keep their own width, as in the browser)
    private var advRatio: [UInt32: Double] = [:]
    private var scratch: [UInt8] = []
    private(set) var generation = 0

    init(device: MTLDevice) {
        self.device = device
        size = 2048
        texture = GlyphAtlas.makeAtlas(device, 2048)
        let url = Bundle.main.url(forResource: "JetBrainsMono", withExtension: "ttf")!
        let data = try! Data(contentsOf: url) as CFData
        let descs = CTFontManagerCreateFontDescriptorsFromData(data) as! [CTFontDescriptor]
        baseDescriptor = descs[0]
        let probe = CTFontCreateWithFontDescriptor(baseDescriptor, 1000, nil)
        emAscent = Double(CTFontGetAscent(probe)) / 1000
        emDescent = Double(CTFontGetDescent(probe)) / 1000
    }

    private static func makeAtlas(_ device: MTLDevice, _ n: Int) -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: n, height: n, mipmapped: false)
        d.usage = .shaderRead
        #if targetEnvironment(macCatalyst)
        d.storageMode = .shared
        #else
        d.storageMode = .shared
        #endif
        let t = device.makeTexture(descriptor: d)!
        t.label = "glyph atlas"
        return t
    }

    private static let wghtTag = 0x77676874 // 'wght'
    private func descriptor(weight: Int) -> CTFontDescriptor {
        if let d = weightDescs[weight] { return d }
        let d = CTFontDescriptorCreateCopyWithVariation(baseDescriptor, GlyphAtlas.wghtTag as CFNumber, CGFloat(weight))
        weightDescs[weight] = d
        return d
    }

    /// font instance for a CSS weight and a device-px size (quantised to 1/4 px)
    @inline(__always) func instance(weight: Int, px: Double) -> FontInstance {
        let q = max(1, Int((px * 4).rounded()))
        let key = (weight << 16) | q
        if let f = instances[key] { return f }
        let ct = CTFontCreateWithFontDescriptor(descriptor(weight: weight), CGFloat(Double(q) / 4), nil)
        let f = FontInstance(weight: weight, px: Double(q) / 4, ct: ct)
        instances[key] = f
        return f
    }

    /// advance of a scalar as a fraction of the font size
    @inline(__always) func advanceRatio(_ s: UInt32) -> Double {
        if s >= 32 && s < 127 { return 0.6 }
        if let r = advRatio[s] { return r }
        let f = instance(weight: 400, px: 100)
        let r = scalarAdvance(f, s) / 100
        advRatio[s] = r
        return r
    }

    private func scalarAdvance(_ f: FontInstance, _ s: UInt32) -> Double {
        guard let us = Unicode.Scalar(s) else { return f.advance }
        let str = String(Character(us)) as CFString
        var chars = [UniChar](repeating: 0, count: 2)
        let n = CFStringGetLength(str)
        CFStringGetCharacters(str, CFRange(location: 0, length: n), &chars)
        var gl = [CGGlyph](repeating: 0, count: 2)
        var font = f.ct
        if !CTFontGetGlyphsForCharacters(font, &chars, &gl, n) || gl[0] == 0 {
            font = CTFontCreateForString(f.ct, str, CFRange(location: 0, length: n))
            CTFontGetGlyphsForCharacters(font, &chars, &gl, n)
        }
        var adv = CGSize.zero
        CTFontGetAdvancesForGlyphs(font, .horizontal, &gl, &adv, 1)
        return Double(adv.width)
    }

    /// glyph for scalar `s` in instance `f` at sub-pixel phase 0…3
    @inline(__always) func glyph(_ f: FontInstance, _ s: UInt32, _ phase: Int) -> Int32 {
        if s >= 32 && s < 127 {
            let k = Int(s - 32) * 4 + phase
            let g = f.ascii[k]
            if g != 0 { return g - 1 }
            let n = rasterize(f, s, phase)
            f.ascii[k] = n + 1
            return n
        }
        let key = (UInt64(s) << 2) | UInt64(phase)
        if let g = f.other[key] { return g }
        let n = rasterize(f, s, phase)
        f.other[key] = n
        return n
    }
    @inline(__always) func entry(_ i: Int32) -> Glyph { glyphs[Int(i)] }

    private func rasterize(_ f: FontInstance, _ s: UInt32, _ phase: Int) -> Int32 {
        var g = Glyph()
        guard let us = Unicode.Scalar(s) else { glyphs.append(g); return Int32(glyphs.count - 1) }
        let str = String(Character(us)) as CFString
        let n = CFStringGetLength(str)
        var chars = [UniChar](repeating: 0, count: 2)
        CFStringGetCharacters(str, CFRange(location: 0, length: n), &chars)
        var gl = [CGGlyph](repeating: 0, count: 2)
        var font = f.ct
        if !CTFontGetGlyphsForCharacters(font, &chars, &gl, n) || gl[0] == 0 {
            font = CTFontCreateForString(f.ct, str, CFRange(location: 0, length: n))
            CTFontGetGlyphsForCharacters(font, &chars, &gl, n)
        }
        var adv = CGSize.zero
        CTFontGetAdvancesForGlyphs(font, .horizontal, &gl, &adv, 1)
        g.advance = Float(adv.width)
        var bbox = CGRect.zero
        CTFontGetBoundingRectsForGlyphs(font, .horizontal, &gl, &bbox, 1)
        if bbox.width <= 0 || bbox.height <= 0 || s == 32 {
            glyphs.append(g)
            return Int32(glyphs.count - 1)
        }
        let pad = 2
        let ph = CGFloat(phase) / 4
        let x0 = Int((bbox.minX + ph).rounded(.down)) - pad
        let y0 = Int(bbox.minY.rounded(.down)) - pad
        let x1 = Int((bbox.maxX + ph).rounded(.up)) + pad
        let y1 = Int(bbox.maxY.rounded(.up)) + pad
        let w = x1 - x0, h = y1 - y0
        guard let (ax, ay) = place(w, h) else {
            // atlas full: grow once to 4096, otherwise start over (caches are rebuilt lazily)
            growOrReset()
            return rasterize(f, s, phase)
        }
        if scratch.count < w * h { scratch = [UInt8](repeating: 0, count: w * h) }
        scratch.withUnsafeMutableBytes { buf in
            memset(buf.baseAddress!, 0, w * h)
            let cs = CGColorSpaceCreateDeviceGray()
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            ctx.setAllowsAntialiasing(true); ctx.setShouldAntialias(true)
            ctx.setAllowsFontSmoothing(false); ctx.setShouldSmoothFonts(false)
            ctx.setAllowsFontSubpixelPositioning(true); ctx.setShouldSubpixelPositionFonts(true)
            ctx.setAllowsFontSubpixelQuantization(false); ctx.setShouldSubpixelQuantizeFonts(false)
            ctx.setFillColor(gray: 1, alpha: 1)
            var pos = CGPoint(x: -CGFloat(x0) + ph, y: -CGFloat(y0))
            CTFontDrawGlyphs(font, &gl, &pos, 1, ctx)
            texture.replace(region: MTLRegionMake2D(ax, ay, w, h), mipmapLevel: 0, withBytes: buf.baseAddress!, bytesPerRow: w)
        }
        let inv = 1 / Float(size)
        g.u0 = Float(ax) * inv; g.v0 = Float(ay) * inv; g.u1 = Float(ax + w) * inv; g.v1 = Float(ay + h) * inv
        g.left = Float(x0)
        g.top = -Float(y1)          // bitmap row 0 is the top (y1 above the baseline)
        g.w = Float(w); g.h = Float(h)
        g.empty = false
        glyphs.append(g)
        return Int32(glyphs.count - 1)
    }

    private func place(_ w: Int, _ h: Int) -> (Int, Int)? {
        if shelfX + w + 1 > size { shelfX = 1; shelfY += shelfH + 1; shelfH = 0 }
        if shelfY + h + 1 > size { return nil }
        let p = (shelfX, shelfY)
        shelfX += w + 1
        shelfH = max(shelfH, h)
        return p
    }

    private func growOrReset() {
        if size < 4096 { size = 4096 }
        texture = GlyphAtlas.makeAtlas(device, size)
        shelfX = 1; shelfY = 1; shelfH = 0
        glyphs.removeAll(keepingCapacity: true)
        for (_, f) in instances { f.ascii = [Int32](repeating: 0, count: 95 * 4); f.other.removeAll() }
        generation += 1
    }
}
