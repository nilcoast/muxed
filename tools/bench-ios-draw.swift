import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// Compiled directly alongside ios/Sources/GridInstanceBuilder.swift so Linux benchmarks
// exercise the exact production Swift draw-prep code shipped in the iOS app.

struct PackedGridFixture {
    let name: String
    let cols: UInt16
    let rows: UInt16
    let defaultFgRgba: UInt32
    let defaultBgRgba: UInt32
    let cursorCol: UInt16
    let cursorRow: UInt16
    let cursorVisible: Bool
    let cellsPacked: Data
    let textUtf8: Data

    static func load(from url: URL) throws -> PackedGridFixture {
        let data = try Data(contentsOf: url)
        guard data.count >= 28 else {
            throw NSError(domain: "BenchGrid", code: 1, userInfo: [NSLocalizedDescriptionKey: "truncated header"])
        }
        return data.withUnsafeBytes { raw in
            let cols = raw.loadUnaligned(fromByteOffset: 0, as: UInt16.self).littleEndian
            let rows = raw.loadUnaligned(fromByteOffset: 2, as: UInt16.self).littleEndian
            let defFg = raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian
            let defBg = raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian
            let curCol = raw.loadUnaligned(fromByteOffset: 12, as: UInt16.self).littleEndian
            let curRow = raw.loadUnaligned(fromByteOffset: 14, as: UInt16.self).littleEndian
            let curVis = raw.loadUnaligned(fromByteOffset: 16, as: UInt32.self).littleEndian != 0
            let cellsLen = Int(raw.loadUnaligned(fromByteOffset: 20, as: UInt32.self).littleEndian)
            let textLen = Int(raw.loadUnaligned(fromByteOffset: 24, as: UInt32.self).littleEndian)
            let cellsStart = 28
            let textStart = cellsStart + cellsLen
            let cells = data.subdata(in: cellsStart..<(cellsStart + cellsLen))
            let text = data.subdata(in: textStart..<(textStart + textLen))
            return PackedGridFixture(
                name: url.deletingPathExtension().lastPathComponent,
                cols: cols,
                rows: rows,
                defaultFgRgba: defFg,
                defaultBgRgba: defBg,
                cursorCol: curCol,
                cursorRow: curRow,
                cursorVisible: curVis,
                cellsPacked: cells,
                textUtf8: text
            )
        }
    }
}

final class StubGlyphAtlas: GlyphAtlasLookup {
    struct Key: Hashable {
        let text: String
        let bold: Bool
        let italic: Bool
        let wide: Bool
    }

    private var entries: [Key: SIMD4<UInt16>] = [:]
    private var asciiTable = [SIMD4<UInt16>](repeating: .zero, count: 512)
    private var nextX: UInt16 = 1

    var uniqueGlyphCount: Int { entries.count }

    private func allocUv(wide: Bool) -> SIMD4<UInt16> {
        let w: UInt16 = wide ? 48 : 24
        let x0 = nextX
        nextX = (nextX &+ w &+ 1) % 1800 + 1
        return SIMD4<UInt16>(x0, 1, x0 + w, 49)
    }

    @inline(__always)
    func asciiUvPx(byte: UInt8, bold: Bool, italic: Bool) -> SIMD4<UInt16> {
        let slot = (Int(byte) << 2) | (bold ? 2 : 0) | (italic ? 1 : 0)
        let cached = asciiTable[slot]
        if cached.z > 0 {
            return cached
        }
        let key = Key(text: String(UnicodeScalar(byte)), bold: bold, italic: italic, wide: false)
        let uv = entries[key] ?? {
            let v = allocUv(wide: false)
            entries[key] = v
            return v
        }()
        asciiTable[slot] = uv
        return uv
    }

    func graphemeUvPx(utf8: UnsafeRawBufferPointer, bold: Bool, italic: Bool, wide: Bool) -> SIMD4<UInt16> {
        let text = String(decoding: utf8, as: UTF8.self)
        guard !text.isEmpty else { return .zero }
        let key = Key(text: text, bold: bold, italic: italic, wide: wide)
        if let existing = entries[key] {
            return existing
        }
        let uv = allocUv(wide: wide)
        entries[key] = uv
        return uv
    }
}

final class MetalPrepRunner {
    private let atlas = StubGlyphAtlas()
    private var bgInstances: [BgInstance] = []
    private var glyphInstances: [GlyphInstance] = []
    private var bgStaging: [UInt8] = []
    private var glyphStaging: [UInt8] = []
    var isDarkMode: Bool

    init(isDarkMode: Bool = true) {
        self.isDarkMode = isDarkMode
    }

    var uniqueGlyphs: Int { atlas.uniqueGlyphCount }
    var bgCount: Int { bgInstances.count }
    var glyphCount: Int { glyphInstances.count }
    var bgByteCount: Int { bgInstances.count * MemoryLayout<BgInstance>.stride }
    var glyphByteCount: Int { glyphInstances.count * MemoryLayout<GlyphInstance>.stride }

    @inline(never)
    func rebuildInstances(from grid: PackedGridFixture) -> Int {
        _ = GridInstanceBuilder.build(
            cols: Int(grid.cols),
            rows: Int(grid.rows),
            defaultFgRgba: grid.defaultFgRgba,
            defaultBgRgba: grid.defaultBgRgba,
            cursorVisible: grid.cursorVisible,
            cursorCol: grid.cursorCol,
            cursorRow: grid.cursorRow,
            cellsPacked: grid.cellsPacked,
            textUtf8: grid.textUtf8,
            isDarkMode: isDarkMode,
            atlas: atlas,
            bgInstances: &bgInstances,
            glyphInstances: &glyphInstances
        )

        let bgBytes = bgByteCount
        if bgBytes > 0 {
            if bgStaging.count < bgBytes { bgStaging = [UInt8](repeating: 0, count: bgBytes) }
            bgInstances.withUnsafeBytes { src in
                bgStaging.withUnsafeMutableBytes { dst in
                    if let s = src.baseAddress, let d = dst.baseAddress {
                        memcpy(d, s, bgBytes)
                    }
                }
            }
        }
        let glyphBytes = glyphByteCount
        if glyphBytes > 0 {
            if glyphStaging.count < glyphBytes { glyphStaging = [UInt8](repeating: 0, count: glyphBytes) }
            glyphInstances.withUnsafeBytes { src in
                glyphStaging.withUnsafeMutableBytes { dst in
                    if let s = src.baseAddress, let d = dst.baseAddress {
                        memcpy(d, s, glyphBytes)
                    }
                }
            }
        }
        return bgInstances.count + glyphInstances.count
    }
}

func nowNs() -> UInt64 {
    var ts = timespec()
    clock_gettime(CLOCK_MONOTONIC, &ts)
    return UInt64(ts.tv_sec) * 1_000_000_000 + UInt64(ts.tv_nsec)
}

func processCpuNs() -> UInt64 {
    var ts = timespec()
    clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts)
    return UInt64(ts.tv_sec) * 1_000_000_000 + UInt64(ts.tv_nsec)
}

func readRssKb() -> (rss: Int, hwm: Int) {
    guard let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8) else {
        return (0, 0)
    }
    var rss = 0
    var hwm = 0
    for line in status.split(separator: "\n") {
        if line.hasPrefix("VmRSS:") {
            rss = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).dropFirst().first.flatMap { Int($0) } ?? 0
        } else if line.hasPrefix("VmHWM:") {
            hwm = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).dropFirst().first.flatMap { Int($0) } ?? 0
        }
    }
    return (rss, hwm)
}

struct SwiftBenchResult: Encodable {
    let name: String
    let cols: UInt16
    let rows: UInt16
    let iterations: Int
    let wall_us_mean: Double
    let wall_us_p50: Double
    let wall_us_p95: Double
    let cpu_us_mean: Double
    let bg_instances: Int
    let glyph_instances: Int
    let bg_bytes: Int
    let glyph_bytes: Int
    let unique_glyphs: Int
}

struct SwiftBenchReport: Encodable {
    let bg_instance_stride: Int
    let glyph_instance_stride: Int
    let rss_end_kb: Int
    let hwm_kb: Int
    let benchmarks: [SwiftBenchResult]
}

func round2(_ v: Double) -> Double {
    (v * 100.0).rounded() / 100.0
}

@main
struct BenchIosDrawMain {
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count >= 2 else {
            fputs("usage: bench-ios-draw <fixtures-dir> [--quick] [--json]\n", stderr)
            exit(2)
        }

        let fixturesDir = URL(fileURLWithPath: args[1], isDirectory: true)
        let quick = args.contains("--quick")
        let jsonOut = args.contains("--json")
        let warmup = quick ? 5 : 20
        let iterations = quick ? 40 : 200

        let files = try FileManager.default.contentsOfDirectory(at: fixturesDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "gridbin" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var results: [SwiftBenchResult] = []
        var blackhole = 0

        for file in files {
            let fixture = try PackedGridFixture.load(from: file)
            for (modeLabel, isDark) in [("dark", true), ("light", false)] {
                if modeLabel == "light" && fixture.name != "desktop_tui" {
                    continue
                }
                let prep = MetalPrepRunner(isDarkMode: isDark)
                for _ in 0..<warmup {
                    blackhole &+= prep.rebuildInstances(from: fixture)
                }
                var samples = [UInt64]()
                samples.reserveCapacity(iterations)
                let cpu0 = processCpuNs()
                for _ in 0..<iterations {
                    let t0 = nowNs()
                    blackhole &+= prep.rebuildInstances(from: fixture)
                    samples.append(nowNs() - t0)
                }
                let cpu1 = processCpuNs()
                samples.sort()
                let sumNs = samples.reduce(UInt64(0), +)
                let meanUs = (Double(sumNs) / Double(iterations)) / 1000.0
                let p50Us = Double(samples[(samples.count - 1) * 50 / 100]) / 1000.0
                let p95Us = Double(samples[(samples.count - 1) * 95 / 100]) / 1000.0
                let cpuUs = (Double(cpu1 - cpu0) / Double(iterations)) / 1000.0
                let caseName = modeLabel == "dark" ? "swift_prep_\(fixture.name)" : "swift_prep_\(fixture.name)_light"
                results.append(SwiftBenchResult(
                    name: caseName,
                    cols: fixture.cols,
                    rows: fixture.rows,
                    iterations: iterations,
                    wall_us_mean: round2(meanUs),
                    wall_us_p50: round2(p50Us),
                    wall_us_p95: round2(p95Us),
                    cpu_us_mean: round2(cpuUs),
                    bg_instances: prep.bgCount,
                    glyph_instances: prep.glyphCount,
                    bg_bytes: prep.bgByteCount,
                    glyph_bytes: prep.glyphByteCount,
                    unique_glyphs: prep.uniqueGlyphs
                ))
            }
        }

        let (rssEnd, hwmEnd) = readRssKb()
        let report = SwiftBenchReport(
            bg_instance_stride: MemoryLayout<BgInstance>.stride,
            glyph_instance_stride: MemoryLayout<GlyphInstance>.stride,
            rss_end_kb: rssEnd,
            hwm_kb: hwmEnd,
            benchmarks: results
        )

        if blackhole == -1 { fputs("", stderr) }

        if jsonOut {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(report)
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
        } else {
            func padRight(_ s: String, _ width: Int) -> String {
                s.count >= width ? s : s + String(repeating: " ", count: width - s.count)
            }
            func padLeft(_ s: String, _ width: Int) -> String {
                s.count >= width ? s : String(repeating: " ", count: width - s.count) + s
            }
            print("\(padRight("BENCHMARK", 30)) \(padLeft("GRID", 7)) \(padLeft("MEAN us", 8)) \(padLeft("P50 us", 8)) \(padLeft("P95 us", 8)) \(padLeft("CPU us", 8)) \(padLeft("BG_INST", 7)) \(padLeft("GL_INST", 7)) \(padLeft("GPU KB", 8))")
            for r in results {
                let gpuKb = Double(r.bg_bytes + r.glyph_bytes) / 1024.0
                let grid = "\(r.cols)x\(r.rows)"
                let line = [
                    padRight(r.name, 30),
                    padLeft(grid, 7),
                    padLeft(String(format: "%.1f", r.wall_us_mean), 8),
                    padLeft(String(format: "%.1f", r.wall_us_p50), 8),
                    padLeft(String(format: "%.1f", r.wall_us_p95), 8),
                    padLeft(String(format: "%.1f", r.cpu_us_mean), 8),
                    padLeft("\(r.bg_instances)", 7),
                    padLeft("\(r.glyph_instances)", 7),
                    padLeft(String(format: "%.1f", gpuKb), 8),
                ].joined(separator: " ")
                print(line)
            }
        }
    }
}
