import CoreGraphics
import CoreText
import Foundation
import Metal
import UIKit

/// Dynamic CoreText -> Metal R8Unorm glyph atlas keyed by `(text, bold, italic, wide)`.
/// Starts at 1024x1024 (1 MB VRAM) and grows to 2048x2048 only on overflow, reusing scratch
/// CGContexts and an O(1) 512-entry ASCII lookup table.
final class GlyphAtlas: GlyphAtlasLookup {
    struct Key: Hashable {
        let text: String
        let bold: Bool
        let italic: Bool
        let wide: Bool
    }

    struct Entry {
        let uvPx: SIMD4<UInt16>
    }

    private(set) var texture: MTLTexture
    private(set) var resetCount: UInt64 = 0
    let cellPixelWidth: Int
    let cellPixelHeight: Int
    let pointSize: CGFloat
    let contentScale: CGFloat
    var invAtlasSize: Float { 1.0 / Float(atlasSize) }

    /// Compute pixel cell dimensions without allocating a Metal texture (for initial attach sizing).
    static func cellMetrics(pointSize: CGFloat, contentScale: CGFloat) -> (width: Int, height: Int) {
        let pxSize = pointSize * max(1.0, contentScale)
        let regularFont = UIFont.monospacedSystemFont(ofSize: pxSize, weight: .regular) as CTFont
        let ascent = CTFontGetAscent(regularFont)
        let descent = CTFontGetDescent(regularFont)
        let leading = CTFontGetLeading(regularFont)
        var advance = CGSize.zero
        var glyph = CGGlyph(0)
        var ch: UniChar = 0x4D // 'M'
        CTFontGetGlyphsForCharacters(regularFont, &ch, &glyph, 1)
        CTFontGetAdvancesForGlyphs(regularFont, .horizontal, &glyph, &advance, 1)
        return (
            width: max(1, Int(ceil(advance.width))),
            height: max(1, Int(ceil(ascent + descent + leading)))
        )
    }

    private let device: MTLDevice
    private var atlasSize: Int = 1024
    private let maxAtlasSize: Int = 2048
    private let regularFont: CTFont
    private let boldFont: CTFont
    private let italicFont: CTFont
    private let boldItalicFont: CTFont
    private let nerdFont: CTFont?
    private let descent: CGFloat

    private let regularAttrs: [NSAttributedString.Key: Any]
    private let boldAttrs: [NSAttributedString.Key: Any]
    private let italicAttrs: [NSAttributedString.Key: Any]
    private let boldItalicAttrs: [NSAttributedString.Key: Any]
    private let nerdAttrs: [NSAttributedString.Key: Any]?

    private let graySpace = CGColorSpaceCreateDeviceGray()
    private let narrowBytes: UnsafeMutablePointer<UInt8>
    private let narrowCtx: CGContext?
    private let wideBytes: UnsafeMutablePointer<UInt8>
    private let wideCtx: CGContext?

    private var entries: [Key: Entry] = [:]
    /// Flat 512-entry LUT for single-byte ASCII (`(byte << 2) | (bold << 1) | italic`).
    /// `z == 0` indicates an unpopulated slot.
    private var asciiTable = [SIMD4<UInt16>](repeating: .zero, count: 512)
    private var cursorX: Int = 1
    private var cursorY: Int = 1
    private var rowHeight: Int = 0

    private static let nerdFontRegistered: Bool = {
        if UIFont(name: "SymbolsNFM", size: 12) != nil || UIFont(name: "Symbols Nerd Font Mono", size: 12) != nil {
            return true
        }
        if let url = Bundle.main.url(forResource: "SymbolsNerdFontMono-Regular", withExtension: "ttf") {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            return true
        }
        return false
    }()

    private static func makeFontWithNerdFallback(base: UIFont, pxSize: CGFloat, nerdDescriptor: CTFontDescriptor?) -> CTFont {
        guard let nerdDescriptor else { return base as CTFont }
        let cascadeList: [CTFontDescriptor] = [nerdDescriptor]
        let attrs: [CFString: Any] = [
            kCTFontCascadeListAttribute: cascadeList as CFArray
        ]
        let desc = CTFontDescriptorCreateCopyWithAttributes(base.fontDescriptor as CTFontDescriptor, attrs as CFDictionary)
        return CTFontCreateWithFontDescriptor(desc, pxSize, nil)
    }

    private static func makeTexture(device: MTLDevice, size: Int) -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: size,
            height: size,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else {
            fatalError("Failed to allocate Metal glyph atlas texture (\(size)x\(size))")
        }
        return tex
    }

    private static func makeScratchContext(bytes: UnsafeMutablePointer<UInt8>, width: Int, height: Int, space: CGColorSpace) -> CGContext? {
        guard let ctx = CGContext(
            data: bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: space,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(false)
        return ctx
    }

    init(device: MTLDevice, pointSize: CGFloat, contentScale: CGFloat) {
        _ = Self.nerdFontRegistered
        self.device = device
        self.pointSize = pointSize
        self.contentScale = max(1.0, contentScale)
        let pxSize = pointSize * self.contentScale
        let base = UIFont.monospacedSystemFont(ofSize: pxSize, weight: .regular)
        let bold = UIFont.monospacedSystemFont(ofSize: pxSize, weight: .bold)
        let italicDesc = base.fontDescriptor.withSymbolicTraits(.traitItalic) ?? base.fontDescriptor
        let boldItalicDesc = base.fontDescriptor.withSymbolicTraits([.traitBold, .traitItalic]) ?? bold.fontDescriptor

        let nerdUI = UIFont(name: "SymbolsNFM", size: pxSize) ?? UIFont(name: "Symbols Nerd Font Mono", size: pxSize)
        let nerdCT = nerdUI.map { $0 as CTFont }
        let nerdDesc = nerdCT.map { CTFontCopyFontDescriptor($0) }
        self.nerdFont = nerdCT

        self.regularFont = Self.makeFontWithNerdFallback(base: base, pxSize: pxSize, nerdDescriptor: nerdDesc)
        self.boldFont = Self.makeFontWithNerdFallback(base: bold, pxSize: pxSize, nerdDescriptor: nerdDesc)
        self.italicFont = Self.makeFontWithNerdFallback(base: UIFont(descriptor: italicDesc, size: pxSize), pxSize: pxSize, nerdDescriptor: nerdDesc)
        self.boldItalicFont = Self.makeFontWithNerdFallback(base: UIFont(descriptor: boldItalicDesc, size: pxSize), pxSize: pxSize, nerdDescriptor: nerdDesc)

        let whiteCG = UIColor.white.cgColor
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let fgKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
        self.regularAttrs = [fontKey: regularFont, fgKey: whiteCG]
        self.boldAttrs = [fontKey: boldFont, fgKey: whiteCG]
        self.italicAttrs = [fontKey: italicFont, fgKey: whiteCG]
        self.boldItalicAttrs = [fontKey: boldItalicFont, fgKey: whiteCG]
        self.nerdAttrs = nerdCT.map { [fontKey: $0, fgKey: whiteCG] }

        let ascent = CTFontGetAscent(regularFont)
        let descent = CTFontGetDescent(regularFont)
        let leading = CTFontGetLeading(regularFont)
        self.descent = descent
        var advance = CGSize.zero
        var glyph = CGGlyph(0)
        var ch: UniChar = 0x4D // 'M'
        CTFontGetGlyphsForCharacters(regularFont, &ch, &glyph, 1)
        CTFontGetAdvancesForGlyphs(regularFont, .horizontal, &glyph, &advance, 1)

        let cellW = max(1, Int(ceil(advance.width)))
        let cellH = max(1, Int(ceil(ascent + descent + leading)))
        self.cellPixelWidth = cellW
        self.cellPixelHeight = cellH

        let narrowPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: cellW * cellH)
        let widePtr = UnsafeMutablePointer<UInt8>.allocate(capacity: cellW * 2 * cellH)
        self.narrowBytes = narrowPtr
        self.wideBytes = widePtr
        self.narrowCtx = Self.makeScratchContext(bytes: narrowPtr, width: cellW, height: cellH, space: graySpace)
        self.wideCtx = Self.makeScratchContext(bytes: widePtr, width: cellW * 2, height: cellH, space: graySpace)

        self.texture = Self.makeTexture(device: device, size: atlasSize)
        clearTexture()
    }

    deinit {
        narrowBytes.deallocate()
        wideBytes.deallocate()
    }

    func entry(for key: Key) -> Entry {
        if let existing = entries[key] {
            return existing
        }
        return rasterize(key: key)
    }

    @inline(__always)
    func asciiUvPx(byte: UInt8, bold: Bool, italic: Bool) -> SIMD4<UInt16> {
        let slot = (Int(byte) << 2) | (bold ? 2 : 0) | (italic ? 1 : 0)
        let cached = asciiTable[slot]
        if cached.z > 0 {
            return cached
        }
        let text = String(UnicodeScalar(byte))
        let uvPx = entry(for: Key(text: text, bold: bold, italic: italic, wide: false)).uvPx
        asciiTable[slot] = uvPx
        return uvPx
    }

    func graphemeUvPx(utf8: UnsafeRawBufferPointer, bold: Bool, italic: Bool, wide: Bool) -> SIMD4<UInt16> {
        let text = String(decoding: utf8, as: UTF8.self)
        guard !text.isEmpty else { return .zero }
        return entry(for: Key(text: text, bold: bold, italic: italic, wide: wide)).uvPx
    }

    /// Clear texture in 64-row strips so we never spike a 4 MB temporary CPU buffer.
    private func clearTexture() {
        let stripRows = min(64, atlasSize)
        let zeros = [UInt8](repeating: 0, count: atlasSize * stripRows)
        zeros.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            var y = 0
            while y < atlasSize {
                let h = min(stripRows, atlasSize - y)
                texture.replace(
                    region: MTLRegionMake2D(0, y, atlasSize, h),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: atlasSize
                )
                y += h
            }
        }
    }

    private func resetOrGrowAtlas() {
        entries.removeAll(keepingCapacity: true)
        for i in 0..<asciiTable.count {
            asciiTable[i] = .zero
        }
        if atlasSize < maxAtlasSize {
            atlasSize = min(maxAtlasSize, atlasSize * 2)
            texture = Self.makeTexture(device: device, size: atlasSize)
        }
        clearTexture()
        cursorX = 1
        cursorY = 1
        rowHeight = 0
        resetCount &+= 1
    }

    private func rasterize(key: Key) -> Entry {
        let w = key.wide ? cellPixelWidth * 2 : cellPixelWidth
        let h = cellPixelHeight
        if cursorX + w + 1 > atlasSize {
            cursorX = 1
            cursorY += rowHeight + 1
            rowHeight = 0
        }
        if cursorY + h + 1 > atlasSize {
            resetOrGrowAtlas()
        }

        let pixelsPtr = key.wide ? wideBytes : narrowBytes
        let ctx = key.wide ? wideCtx : narrowCtx
        memset(pixelsPtr, 0, w * h)

        if let ctx {
            let primaryAttrs: [NSAttributedString.Key: Any]
            switch (key.bold, key.italic) {
            case (true, true): primaryAttrs = boldItalicAttrs
            case (true, false): primaryAttrs = boldAttrs
            case (false, true): primaryAttrs = italicAttrs
            case (false, false): primaryAttrs = regularAttrs
            }

            var chosenAttrs = primaryAttrs
            var usedNerdDirect = false
            if let nerdFont, let nerdAttrs,
               let scalar = key.text.unicodeScalars.first,
               key.text.unicodeScalars.count == 1,
               Self.isNerdSymbolScalar(scalar) {
                var utf16 = Array(key.text.utf16)
                var glyphs = [CGGlyph](repeating: 0, count: utf16.count)
                if CTFontGetGlyphsForCharacters(nerdFont, &utf16, &glyphs, utf16.count), glyphs[0] != 0 {
                    chosenAttrs = nerdAttrs
                    usedNerdDirect = true
                }
            }

            let attrStr = NSAttributedString(string: key.text, attributes: chosenAttrs)
            let line = CTLineCreateWithAttributedString(attrStr)
            if usedNerdDirect {
                let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                if bounds.width > 0 && bounds.height > 0 {
                    let targetW = CGFloat(w)
                    let targetH = CGFloat(h)
                    let scalarVal = key.text.unicodeScalars.first?.value ?? 0
                    let isPowerlineFilled =
                        scalarVal == 0xE0B0 || scalarVal == 0xE0B2 ||
                        scalarVal == 0xE0B4 || scalarVal == 0xE0B6 ||
                        (0xE0B8...0xE0BF).contains(scalarVal) ||
                        scalarVal == 0xE0C0 || scalarVal == 0xE0C2 ||
                        scalarVal == 0xE0C4 || scalarVal == 0xE0C6 ||
                        scalarVal == 0xE0C8 || scalarVal == 0xE0CA ||
                        scalarVal == 0xE0CC || scalarVal == 0xE0CE ||
                        scalarVal == 0xE0D2 || scalarVal == 0xE0D4
                    let isPowerline = (0xE0B0...0xE0D7).contains(scalarVal)

                    ctx.saveGState()
                    if isPowerlineFilled {
                        let sx = targetW / bounds.width
                        let sy = targetH / bounds.height
                        let originX = -bounds.origin.x * sx
                        let originY = -bounds.origin.y * sy
                        ctx.translateBy(x: originX, y: originY)
                        ctx.scaleBy(x: sx, y: sy)
                    } else {
                        let pad: CGFloat = isPowerline ? 0.0 : 1.0
                        let scale = min(1.0, min((targetW - pad * 2) / bounds.width, (targetH - pad * 2) / bounds.height))
                        let drawW = bounds.width * scale
                        let drawH = bounds.height * scale
                        let originX = (targetW - drawW) * 0.5 - bounds.origin.x * scale
                        let originY = (targetH - drawH) * 0.5 - bounds.origin.y * scale
                        ctx.translateBy(x: originX, y: originY)
                        ctx.scaleBy(x: scale, y: scale)
                    }
                    ctx.textPosition = .zero
                    CTLineDraw(line, ctx)
                    ctx.restoreGState()
                } else {
                    ctx.textPosition = CGPoint(x: 0, y: ceil(descent))
                    CTLineDraw(line, ctx)
                }
            } else {
                ctx.textPosition = CGPoint(x: 0, y: ceil(descent))
                CTLineDraw(line, ctx)
            }
        }

        texture.replace(
            region: MTLRegionMake2D(cursorX, cursorY, w, h),
            mipmapLevel: 0,
            withBytes: pixelsPtr,
            bytesPerRow: w
        )

        let uvPx = SIMD4<UInt16>(
            UInt16(cursorX),
            UInt16(cursorY),
            UInt16(cursorX + w),
            UInt16(cursorY + h)
        )
        let entry = Entry(uvPx: uvPx)
        entries[key] = entry
        cursorX += w + 1
        rowHeight = max(rowHeight, h)
        return entry
    }

    /// Private Use Area & Nerd Font symbol ranges (Powerline, FontAwesome, Material, Octicons, Codicons, etc.).
    private static func isNerdSymbolScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0xE000...0xF8FF).contains(v)
            || (0xF0000...0xFFFFD).contains(v)
            || (0x23FB...0x23FE).contains(v)
            || v == 0x2B58
            || (0x2500...0x259F).contains(v) == false && (0x2600...0x27BF).contains(v)
    }
}
