#!/usr/bin/env ruby
# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "optparse"
require "tempfile"
require "time"

REPO_ROOT = File.expand_path("..", __dir__)
PERF_DIR = File.join(REPO_ROOT, "target", "perf")
FIXTURES_DIR = File.join(PERF_DIR, "fixtures")
SWIFT_BIN = File.join(PERF_DIR, "bench-ios-draw")
LATEST_JSON = File.join(PERF_DIR, "latest.json")
DEFAULT_BASELINE = File.join(PERF_DIR, "baseline.json")

opts = {
  quick: false,
  build: true,
  save: nil,
  compare: nil,
  fail_pct: nil,
  json: false,
  filter: nil,
}

OptionParser.new do |o|
  o.banner = "Usage: tools/perf-harness.rb [options]"
  o.on("--quick", "Run fewer iterations for fast feedback") { opts[:quick] = true }
  o.on("--no-build", "Skip cargo/swiftc rebuilds") { opts[:build] = false }
  o.on("--save [PATH]", "Save JSON report as baseline (default: target/perf/baseline.json)") do |p|
    opts[:save] = p || DEFAULT_BASELINE
  end
  o.on("--compare [PATH]", "Compare against baseline JSON (default: target/perf/baseline.json)") do |p|
    opts[:compare] = p || DEFAULT_BASELINE
  end
  o.on("--fail-on-regression PCT", Float, "Exit non-zero if key metrics regress more than PCT%") do |pct|
    opts[:fail_pct] = pct
  end
  o.on("--filter SUBSTR", "Filter Rust benchmark names") { |s| opts[:filter] = s }
  o.on("--json", "Emit combined JSON report to stdout") { opts[:json] = true }
end.parse!

def run_cmd(*cmd, chdir: REPO_ROOT)
  out, err, status = Open3.capture3(*cmd, chdir: chdir)
  unless status.success?
    warn "command failed: #{cmd.join(' ')}"
    warn err unless err.empty?
    exit(status.exitstatus || 1)
  end
  out
end

def tool_version(cmd)
  out, _err, status = Open3.capture3(*cmd)
  status.success? ? out.lines.first.to_s.strip : "unknown"
end

def measure_binary_sizes
  so_path = File.join(REPO_ROOT, "target", "release", "libzjm_ffi.so")
  a_path = File.join(REPO_ROOT, "target", "release", "libzjm_ffi.a")
  res_dir = File.join(REPO_ROOT, "ios", "Resources")

  result = {
    "libzjm_ffi_a_bytes" => File.exist?(a_path) ? File.size(a_path) : 0,
    "libzjm_ffi_so_bytes" => File.exist?(so_path) ? File.size(so_path) : 0,
    "libzjm_ffi_so_stripped_bytes" => 0,
    "sections" => {},
    "top_namespaces" => [],
    "ios_resources" => {},
  }

  if File.exist?(so_path)
    Tempfile.create(["libzjm_ffi_stripped", ".so"]) do |tmp|
      tmp.close
      run_cmd("strip", "-o", tmp.path, so_path)
      result["libzjm_ffi_so_stripped_bytes"] = File.size(tmp.path)
    end

    sections = {}
    readelf = run_cmd("readelf", "-SW", so_path)
    readelf.each_line do |line|
      if line =~ /\]\s+(\.\S+)\s+\S+\s+[0-9a-f]+\s+[0-9a-f]+\s+([0-9a-f]+)/
        name = Regexp.last_match(1)
        size = Regexp.last_match(2).to_i(16)
        if %w[.text .rodata .data .data.rel.ro .bss .eh_frame .eh_frame_hdr .gcc_except_table .symtab .strtab].include?(name)
          sections[name] = size
        end
      end
    end
    result["sections"] = sections

    ns_totals = Hash.new(0)
    nm_out = run_cmd("nm", "--size-sort", "-C", "-S", so_path)
    nm_out.each_line do |line|
      parts = line.strip.split(/\s+/, 4)
      next unless parts.size == 4
      sz = parts[1].to_i(16)
      sym = parts[3]
      ns =
        case sym
        when /^<?([a-zA-Z0-9_]+)::/ then Regexp.last_match(1)
        when /^ghostty_/ then "ghostty_c_api"
        when /^(aws_lc_|EVP_|BN_|EC_|RSA_|SHA|AES|OPENSSL|CRYPTO|vpaes|aesni|gcm_|sha256|sha512|x25519|ED25519|chacha|poly1305|mlkem|mldsa|ecp_nistz)/
          "aws_lc_sys"
        when /^simdutf/ then "simdutf"
        when /^wuffs_/ then "wuffs_png"
        when /^uniffi_/ then "uniffi_scaffolding"
        else sym.split(/[.(<\s]/).first.to_s[0, 24]
        end
      ns_totals[ns] += sz
    end
    total_sym = ns_totals.values.sum.to_f
    result["top_namespaces"] = ns_totals.sort_by { |_, v| -v }.first(15).map do |k, v|
      { "name" => k, "bytes" => v, "pct" => total_sym > 0 ? ((v * 100.0 / total_sym).round(2)) : 0.0 }
    end
  end

  if Dir.exist?(res_dir)
    res_map = {}
    Dir.glob(File.join(res_dir, "*")).sort.each do |path|
      next unless File.file?(path)
      next if path.end_with?(".svg")
      res_map[File.basename(path)] = File.size(path)
    end
    result["ios_resources"] = res_map
  end

  result
end

def fmt_mb(bytes)
  format("%.2f MB", bytes.to_f / (1024.0 * 1024.0))
end

def fmt_kb(bytes)
  format("%.1f KB", bytes.to_f / 1024.0)
end

def fmt_delta(cur, base)
  return "" if base.nil? || base.to_f == 0.0
  pct = ((cur.to_f - base.to_f) / base.to_f) * 100.0
  sign = pct >= 0 ? "+" : ""
  format("%s%.1f%%", sign, pct)
end

FileUtils.mkdir_p(FIXTURES_DIR)

if opts[:build]
  warn "==> Building release zjm-ffi + zjm-bench..." unless opts[:json]
  run_cmd("cargo", "build", "--release", "-p", "zjm-ffi", "--lib")
  run_cmd("cargo", "build", "--release", "-p", "zjm-bench", "--bin", "zjm-bench")
  warn "==> Compiling Swift draw-prep benchmark (-O)..." unless opts[:json]
  run_cmd(
    "swiftc", "-O",
    File.join(REPO_ROOT, "ios", "Sources", "GridInstanceBuilder.swift"),
    File.join(REPO_ROOT, "tools", "bench-ios-draw.swift"),
    "-o", SWIFT_BIN
  )
end

rust_cmd = [File.join(REPO_ROOT, "target", "release", "zjm-bench"), "--json", "--dump-grids", FIXTURES_DIR]
rust_cmd << "--quick" if opts[:quick]
rust_cmd += ["--filter", opts[:filter]] if opts[:filter]
warn "==> Running Rust draw/CPU/memory benchmarks..." unless opts[:json]
rust_report = JSON.parse(run_cmd(*rust_cmd))

swift_cmd = [SWIFT_BIN, FIXTURES_DIR, "--json"]
swift_cmd << "--quick" if opts[:quick]
warn "==> Running Swift draw-prep benchmarks..." unless opts[:json]
swift_report = JSON.parse(run_cmd(*swift_cmd))

warn "==> Measuring release binary & asset sizes..." unless opts[:json]
binary_report = measure_binary_sizes

git_sha = run_cmd("git", "rev-parse", "--short", "HEAD").strip
git_dirty = !run_cmd("git", "status", "--porcelain", "--untracked-files=no").strip.empty?

combined = {
  "meta" => {
    "timestamp" => Time.now.utc.iso8601,
    "git_sha" => git_sha,
    "git_dirty" => git_dirty,
    "quick" => opts[:quick],
    "rustc" => tool_version(["rustc", "--version"]),
    "swiftc" => tool_version(["swiftc", "--version"]),
    "arch" => RUBY_PLATFORM,
  },
  "rust" => rust_report,
  "swift" => swift_report,
  "binary" => binary_report,
}

File.write(LATEST_JSON, "#{JSON.pretty_generate(combined)}\n")
if opts[:save]
  FileUtils.mkdir_p(File.dirname(opts[:save]))
  File.write(opts[:save], "#{JSON.pretty_generate(combined)}\n")
  warn "==> Saved baseline to #{opts[:save]}" unless opts[:json]
end

if opts[:json]
  puts JSON.pretty_generate(combined)
  exit 0
end

baseline = nil
if opts[:compare]
  if File.exist?(opts[:compare])
    baseline = JSON.parse(File.read(opts[:compare]))
  else
    warn "WARNING: baseline not found at #{opts[:compare]}"
  end
end

base_rust = baseline ? baseline.dig("rust", "benchmarks").to_h { |b| [b["name"], b] } : {}
base_swift = baseline ? baseline.dig("swift", "benchmarks").to_h { |b| [b["name"], b] } : {}
base_bin = baseline ? baseline["binary"] : nil

regressions = []
check_reg = lambda do |label, cur, base|
  return if opts[:fail_pct].nil? || base.nil? || base.to_f == 0.0
  pct = ((cur.to_f - base.to_f) / base.to_f) * 100.0
  regressions << format("%s regressed +%.1f%% (%.2f -> %.2f)", label, pct, base.to_f, cur.to_f) if pct > opts[:fail_pct]
end

puts "\n=== ZJM PERFORMANCE HARNESS (#{git_sha}#{git_dirty ? '-dirty' : ''}, quick=#{opts[:quick]}) ==="

puts "\n[1] RUST DRAW PIPELINE (VT -> RenderState -> LinkScan -> FFI Pack)"
hdr = format("%-40s %7s %8s %8s %8s %8s %9s %9s", "BENCHMARK", "GRID", "MEAN us", "P95 us", "CPU us", "ALLOCS", "ALLOC KB", "DELTA")
puts hdr
rust_report["benchmarks"].each do |b|
  prev = base_rust[b["name"]]
  delta = fmt_delta(b["wall_us_p50"], prev&.dig("wall_us_p50"))
  check_reg.call("rust:#{b['name']}:p50", b["wall_us_p50"], prev&.dig("wall_us_p50"))
  check_reg.call("rust:#{b['name']}:allocs", b["alloc_calls_per_iter"], prev&.dig("alloc_calls_per_iter"))
  grid = "#{b['cols']}x#{b['rows']}"
  puts format(
    "%-40s %7s %8.1f %8.1f %8.1f %8.0f %9.1f %9s",
    b["name"], grid, b["wall_us_mean"], b["wall_us_p95"], b["cpu_us_mean"],
    b["alloc_calls_per_iter"], b["alloc_bytes_per_iter"] / 1024.0, delta
  )
end

puts "\n[2] SWIFT DRAW-PREP (GridBuffer -> BgInstance/GlyphInstance -> Staging)"
puts format("%-30s %7s %8s %8s %8s %7s %7s %8s %9s", "BENCHMARK", "GRID", "MEAN us", "P95 us", "CPU us", "BG_INST", "GL_INST", "GPU KB", "DELTA")
swift_report["benchmarks"].each do |b|
  prev = base_swift[b["name"]]
  delta = fmt_delta(b["wall_us_p50"], prev&.dig("wall_us_p50"))
  check_reg.call("swift:#{b['name']}:p50", b["wall_us_p50"], prev&.dig("wall_us_p50"))
  grid = "#{b['cols']}x#{b['rows']}"
  gpu_kb = (b["bg_bytes"] + b["glyph_bytes"]) / 1024.0
  puts format(
    "%-30s %7s %8.1f %8.1f %8.1f %7d %7d %8.1f %9s",
    b["name"], grid, b["wall_us_mean"], b["wall_us_p95"], b["cpu_us_mean"],
    b["bg_instances"], b["glyph_instances"], gpu_kb, delta
  )
end

puts "\n[3] MEMORY FOOTPRINT"
puts format(
  "Rust process RSS: start=%d KB, end=%d KB, HWM=%d KB | Swift process RSS: end=%d KB, HWM=%d KB",
  rust_report.dig("rss_start", "vm_rss_kb"),
  rust_report.dig("rss_end", "vm_rss_kb"),
  rust_report.dig("rss_end", "vm_hwm_kb"),
  swift_report["rss_end_kb"],
  swift_report["hwm_kb"]
)
rust_report["memory"].each do |m|
  puts format(
    "  %-12s %3dx%-3d : GridSnapshot=%6.1f KB | GridBuffer=%6.1f KB (cells=%6d B, text=%5d B) | Total=%6.1f KB",
    m["name"], m["cols"], m["rows"],
    m["snapshot_live_bytes"] / 1024.0,
    m["grid_buffer_live_bytes"] / 1024.0,
    m["cells_packed_bytes"], m["text_utf8_bytes"],
    (m["snapshot_live_bytes"] + m["grid_buffer_live_bytes"]) / 1024.0
  )
end
puts format(
  "  Metal instance strides: BgInstance=%d B, GlyphInstance=%d B",
  swift_report["bg_instance_stride"], swift_report["glyph_instance_stride"]
)

puts "\n[4] BINARY SIZE & IOS ASSETS"
so_stripped = binary_report["libzjm_ffi_so_stripped_bytes"]
so_raw = binary_report["libzjm_ffi_so_bytes"]
a_raw = binary_report["libzjm_ffi_a_bytes"]
check_reg.call("binary:libzjm_ffi_so_stripped", so_stripped, base_bin&.dig("libzjm_ffi_so_stripped_bytes"))
puts format(
  "  libzjm_ffi.so (stripped)  : %s (%d B) %s",
  fmt_mb(so_stripped), so_stripped, fmt_delta(so_stripped, base_bin&.dig("libzjm_ffi_so_stripped_bytes"))
)
puts format(
  "  libzjm_ffi.so (unstripped): %s (%d B) %s",
  fmt_mb(so_raw), so_raw, fmt_delta(so_raw, base_bin&.dig("libzjm_ffi_so_bytes"))
)
puts format(
  "  libzjm_ffi.a  (archive)   : %s (%d B) %s",
  fmt_mb(a_raw), a_raw, fmt_delta(a_raw, base_bin&.dig("libzjm_ffi_a_bytes"))
)
secs = binary_report["sections"]
unless secs.empty?
  puts format(
    "  sections: .text=%s  .rodata=%s  .eh_frame=%s  .gcc_except=%s  .data=%s  .data.rel.ro=%s",
    fmt_mb(secs[".text"].to_i), fmt_mb(secs[".rodata"].to_i),
    fmt_kb(secs[".eh_frame"].to_i + secs[".eh_frame_hdr"].to_i),
    fmt_kb(secs[".gcc_except_table"].to_i),
    fmt_kb(secs[".data"].to_i), fmt_kb(secs[".data.rel.ro"].to_i)
  )
end
top_ns = binary_report["top_namespaces"].first(8).map { |n| "#{n['name']}=#{fmt_kb(n['bytes'])}(#{n['pct']}%)" }
puts "  top symbols: #{top_ns.join(', ')}" unless top_ns.empty?
binary_report["ios_resources"].each do |name, sz|
  puts format("  ios/Resources/%-32s: %s", name, fmt_mb(sz))
end

puts "\n[5] END-TO-END DRAW FRAME BUDGET (Rust + Swift prep, single host core)"
rust_by_name = rust_report["benchmarks"].to_h { |b| [b["name"], b] }
swift_by_name = swift_report["benchmarks"].to_h { |b| [b["name"], b] }
[
  ["phone 48x42 TUI (actor + swift)", "frame_actor_roundtrip_phone", "swift_prep_phone_tui"],
  ["phone 48x42 TUI (local + swift)", "frame_tui_truecolor_phone", "swift_prep_phone_tui"],
  ["desktop 120x40 TUI (local + swift)", "frame_tui_truecolor_desktop", "swift_prep_desktop_tui"],
  ["wide 200x60 TUI (local + swift)", "frame_tui_truecolor_wide", "swift_prep_wide_tui"],
].each do |label, rk, sk|
  rb = rust_by_name[rk]
  sb = swift_by_name[sk]
  next unless rb && sb
  tot = rb["wall_us_mean"] + sb["wall_us_mean"]
  pct_60 = (tot / 16_666.7) * 100.0
  pct_120 = (tot / 8_333.3) * 100.0
  puts format(
    "  %-36s: %6.1f us (rust %5.1f + swift %5.1f) | %4.1f%% of 60Hz | %4.1f%% of 120Hz",
    label, tot, rb["wall_us_mean"], sb["wall_us_mean"], pct_60, pct_120
  )
end

puts "\nReport written to #{LATEST_JSON}"

unless regressions.empty?
  warn "\nREGRESSIONS (> #{opts[:fail_pct]}%):"
  regressions.each { |r| warn "  - #{r}" }
  exit 1
end
