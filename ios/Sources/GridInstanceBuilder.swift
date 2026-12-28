import Foundation

/// GPU background/underline/cursor quad instance (24 bytes, 8-byte aligned; matches TerminalShaders.metal).
struct BgInstance {
    var cellPos: SIMD2<Float>
    var span: SIMD2<Float>
    var colorRgba: UInt32
    var _pad: UInt32 = 0
}

/// GPU glyph quad instance (32 bytes, 8-byte aligned; matches TerminalShaders.metal).
/// `uvPx` stores exact atlas texel coordinates `(x0, y0, x1, y1)` multiplied by `invAtlasSize` in vertex shader.
struct GlyphInstance {
    var cellPos: SIMD2<Float>
    var span: SIMD2<Float>
    var uvPx: SIMD4<UInt16>
    var fgRgba: UInt32
    var _pad: UInt32 = 0
}

enum GridAttrFlag {
    static let bold: UInt16 = 1 << 0
    static let italic: UInt16 = 1 << 1
    static let faint: UInt16 = 1 << 2
    static let inverse: UInt16 = 1 << 4
    static let invisible: UInt16 = 1 << 5
    static let underlineSingle: UInt16 = 1 << 8
    static let underlineDouble: UInt16 = 1 << 9
    static let underlineCurly: UInt16 = 1 << 10
    static let wideLead: UInt16 = 1 << 11
    static let wideTail: UInt16 = 1 << 12
    static let hyperlink: UInt16 = 1 << 13
}

/// Abstract glyph atlas lookup implemented by `GlyphAtlas` (iOS CoreText) and headless benchmark stubs.
protocol GlyphAtlasLookup: AnyObject {
    func asciiUvPx(byte: UInt8, bold: Bool, italic: Bool) -> SIMD4<UInt16>
    func graphemeUvPx(utf8: UnsafeRawBufferPointer, bold: Bool, italic: Bool, wide: Bool) -> SIMD4<UInt16>
}

struct GridThemePalette {
    let defaultBgRgba: UInt32
    let defaultFgRgba: UInt32
    let cursorRgba: UInt32

    static let dark = GridThemePalette(
        defaultBgRgba: 0x1411_12FF,
        defaultFgRgba: 0xF8F2_EEFF,
        cursorRgba: 0xF0B3_5BD9 // alpha 0.85
    )

    static let light = GridThemePalette(
        defaultBgRgba: 0xFCF9_F6FF,
        defaultFgRgba: 0x1B15_16FF,
        cursorRgba: 0xB52B_29C7 // alpha 0.78
    )

    static func forAppearance(isDark: Bool) -> GridThemePalette {
        isDark ? .dark : .light
    }
}

/// Pure-Swift packed `GridBuffer` -> Metal `BgInstance` / `GlyphInstance` builder.
/// Uses zero-copy `UnsafeRawBufferPointer` reads, O(1) ASCII glyph LUT lookup, packed `UInt32` colors,
/// and horizontal run-length merging for adjacent background and underline spans.
enum GridInstanceBuilder {
    @inline(__always)
    static func luma255(_ rgba: UInt32) -> UInt32 {
        let r = (rgba >> 24) & 0xFF
        let g = (rgba >> 16) & 0xFF
        let b = (rgba >> 8) & 0xFF
        // 0.2126*r + 0.7152*g + 0.0722*b scaled by 256 -> (54*r + 183*g + 19*b) >> 8
        return (54 * r + 183 * g + 19 * b) >> 8
    }

    @inline(__always)
    static func scaleAlpha(_ rgba: UInt32, factor256: UInt32) -> UInt32 {
        let a = ((rgba & 0xFF) * factor256) >> 8
        return (rgba & 0xFFFF_FF00) | (a & 0xFF)
    }

    @inline(__always)
    static func darkenRgb(_ rgba: UInt32, factor256: UInt32) -> UInt32 {
        let r = (((rgba >> 24) & 0xFF) * factor256) >> 8
        let g = (((rgba >> 16) & 0xFF) * factor256) >> 8
        let b = (((rgba >> 8) & 0xFF) * factor256) >> 8
        return (r << 24) | (g << 16) | (b << 8) | (rgba & 0xFF)
    }

    /// Build instanced background and glyph quads into caller-owned reusable arrays.
    /// Returns the resolved clear background color (`0xRRGGBBAA`).
    @discardableResult
    static func build(
        cols: Int,
        rows: Int,
        defaultFgRgba: UInt32,
        defaultBgRgba: UInt32,
        cursorVisible: Bool,
        cursorCol: UInt16,
        cursorRow: UInt16,
        cellsPacked: Data,
        textUtf8: Data,
        isDarkMode: Bool,
        atlas: GlyphAtlasLookup,
        bgInstances: inout [BgInstance],
        glyphInstances: inout [GlyphInstance]
    ) -> UInt32 {
        let palette = GridThemePalette.forAppearance(isDark: isDarkMode)
        let remapUnsetBlack = (defaultBgRgba == 0x0000_00FF)
        let defBg = remapUnsetBlack ? palette.defaultBgRgba : defaultBgRgba
        let remapDefaultFg = (!isDarkMode && luma255(defaultFgRgba) > 140)
            || (isDarkMode && defaultFgRgba == 0xFFFF_FFFF)
        let defFg = remapDefaultFg ? palette.defaultFgRgba : defaultFgRgba

        bgInstances.removeAll(keepingCapacity: true)
        glyphInstances.removeAll(keepingCapacity: true)

        let expectedBytes = cols * rows * 16
        guard cols > 0, rows > 0, cellsPacked.count >= expectedBytes else {
            return defBg
        }

        let underlineMask = GridAttrFlag.underlineSingle | GridAttrFlag.underlineDouble | GridAttrFlag.underlineCurly
        let textCount = textUtf8.count

        cellsPacked.withUnsafeBytes { raw in
            textUtf8.withUnsafeBytes { textRaw in
                let textBase = textRaw.baseAddress

                for r in 0..<rows {
                    let rowFloat = Float(r)
                    let rowOffset = r * cols

                    // Active horizontal background run for coalescing consecutive same-color cells.
                    var hasBgRun = false
                    var bgRunStart = 0
                    var bgRunEnd = 0
                    var bgRunColor: UInt32 = 0

                    // Active horizontal underline/link run.
                    var hasUlRun = false
                    var ulRunStart = 0
                    var ulRunEnd = 0
                    var ulRunColor: UInt32 = 0
                    var ulRunDouble = false

                    @inline(__always)
                    func flushBgRun() {
                        if hasBgRun {
                            bgInstances.append(
                                BgInstance(
                                    cellPos: SIMD2<Float>(Float(bgRunStart), rowFloat),
                                    span: SIMD2<Float>(Float(bgRunEnd - bgRunStart), 1.0),
                                    colorRgba: bgRunColor
                                )
                            )
                            hasBgRun = false
                        }
                    }

                    @inline(__always)
                    func flushUlRun() {
                        if hasUlRun {
                            let spanX = Float(ulRunEnd - ulRunStart)
                            bgInstances.append(
                                BgInstance(
                                    cellPos: SIMD2<Float>(Float(ulRunStart), rowFloat + 0.90),
                                    span: SIMD2<Float>(spanX, 0.08),
                                    colorRgba: ulRunColor
                                )
                            )
                            if ulRunDouble {
                                bgInstances.append(
                                    BgInstance(
                                        cellPos: SIMD2<Float>(Float(ulRunStart), rowFloat + 0.78),
                                        span: SIMD2<Float>(spanX, 0.06),
                                        colorRgba: ulRunColor
                                    )
                                )
                            }
                            hasUlRun = false
                        }
                    }

                    for c in 0..<cols {
                        let idx = (rowOffset + c) * 16
                        let flags = raw.loadUnaligned(fromByteOffset: idx + 6, as: UInt16.self).littleEndian
                        if (flags & GridAttrFlag.wideTail) != 0 {
                            continue
                        }

                        let textOffset = Int(raw.loadUnaligned(fromByteOffset: idx, as: UInt32.self).littleEndian)
                        let textLen = Int(raw.loadUnaligned(fromByteOffset: idx + 4, as: UInt16.self).littleEndian)
                        let fgRaw = raw.loadUnaligned(fromByteOffset: idx + 8, as: UInt32.self).littleEndian
                        let bgRaw = raw.loadUnaligned(fromByteOffset: idx + 12, as: UInt32.self).littleEndian

                        var fg = (remapDefaultFg && fgRaw == defaultFgRgba) ? defFg : fgRaw
                        var bg = (remapUnsetBlack && bgRaw == defaultBgRgba) ? defBg : bgRaw

                        let isInverse = (flags & GridAttrFlag.inverse) != 0
                        if !isDarkMode && bgRaw == defaultBgRgba && !isInverse {
                            if luma255(fg) > 158 {
                                fg = darkenRgb(fg, factor256: 108)
                            }
                        }
                        if isInverse {
                            swap(&fg, &bg)
                        }
                        if (flags & GridAttrFlag.faint) != 0 {
                            fg = scaleAlpha(fg, factor256: 166)
                        }

                        let isWide = (flags & GridAttrFlag.wideLead) != 0
                        let cellSpanInt = isWide ? 2 : 1

                        if bgRaw != defaultBgRgba || isInverse {
                            if hasBgRun && bgRunColor == bg && bgRunEnd == c {
                                bgRunEnd = c + cellSpanInt
                            } else {
                                flushBgRun()
                                hasBgRun = true
                                bgRunStart = c
                                bgRunEnd = c + cellSpanInt
                                bgRunColor = bg
                            }
                        } else if hasBgRun {
                            flushBgRun()
                        }

                        let hasUnderline = (flags & underlineMask) != 0
                        let hasLink = (flags & GridAttrFlag.hyperlink) != 0
                        if hasUnderline || hasLink {
                            let lineColor = scaleAlpha(fg, factor256: hasUnderline ? 218 : 108)
                            let isDouble = (flags & GridAttrFlag.underlineDouble) != 0
                            if hasUlRun && ulRunColor == lineColor && ulRunDouble == isDouble && ulRunEnd == c {
                                ulRunEnd = c + cellSpanInt
                            } else {
                                flushUlRun()
                                hasUlRun = true
                                ulRunStart = c
                                ulRunEnd = c + cellSpanInt
                                ulRunColor = lineColor
                                ulRunDouble = isDouble
                            }
                        } else if hasUlRun {
                            flushUlRun()
                        }

                        if textLen > 0, (flags & GridAttrFlag.invisible) == 0,
                           textOffset + textLen <= textCount,
                           let textBase {
                            let bold = (flags & GridAttrFlag.bold) != 0
                            let italic = (flags & GridAttrFlag.italic) != 0
                            let uvPx: SIMD4<UInt16>
                            if textLen == 1 {
                                let b = textBase.load(fromByteOffset: textOffset, as: UInt8.self)
                                if b < 128 && !isWide {
                                    uvPx = atlas.asciiUvPx(byte: b, bold: bold, italic: italic)
                                } else {
                                    let slice = UnsafeRawBufferPointer(start: textBase.advanced(by: textOffset), count: 1)
                                    uvPx = atlas.graphemeUvPx(utf8: slice, bold: bold, italic: italic, wide: isWide)
                                }
                            } else {
                                let slice = UnsafeRawBufferPointer(start: textBase.advanced(by: textOffset), count: textLen)
                                uvPx = atlas.graphemeUvPx(utf8: slice, bold: bold, italic: italic, wide: isWide)
                            }
                            if uvPx.z > uvPx.x {
                                glyphInstances.append(
                                    GlyphInstance(
                                        cellPos: SIMD2<Float>(Float(c), rowFloat),
                                        span: SIMD2<Float>(isWide ? 2.0 : 1.0, 1.0),
                                        uvPx: uvPx,
                                        fgRgba: fg
                                    )
                                )
                            }
                        }
                    }

                    flushBgRun()
                    flushUlRun()
                }
            }
        }

        if cursorVisible {
            bgInstances.append(
                BgInstance(
                    cellPos: SIMD2<Float>(Float(cursorCol), Float(cursorRow)),
                    span: SIMD2<Float>(1.0, 1.0),
                    colorRgba: palette.cursorRgba
                )
            )
        }

        return defBg
    }
}
