mod alloc_tracker;
mod metrics;
mod workloads;

use std::env;
use std::fs;
use std::hint::black_box;
use std::path::{Path, PathBuf};

use prost::Message as _;
use serde::Serialize;
use zjm_core::predict::LocalEcho;
use zjm_core::proto::server_to_client_msg::Message as S2C;
use zjm_core::proto::{RenderMsg, ServerToClientMsg};
use zjm_core::term::{LocalTerminal, TerminalActor};
use zjm_core::tmux::{parse_cc_line, CcLine};
use zjm_ffi::{pack_snapshot, GridBuffer};

use crate::alloc_tracker::{AllocDelta, AllocSnapshot, TrackingAlloc};
use crate::metrics::{read_rss, run_bench, BenchCase, RssSnapshot};

#[global_allocator]
static GLOBAL: TrackingAlloc = TrackingAlloc;

#[derive(Debug, Serialize)]
struct MemoryFootprint {
    name: String,
    cols: u16,
    rows: u16,
    terminal_live_bytes: usize,
    snapshot_live_bytes: usize,
    grid_buffer_live_bytes: usize,
    cells_packed_bytes: usize,
    text_utf8_bytes: usize,
}

#[derive(Debug, Serialize)]
struct BenchReport {
    rss_start: RssSnapshot,
    rss_end: RssSnapshot,
    benchmarks: Vec<BenchCase>,
    memory: Vec<MemoryFootprint>,
}

struct CliOpts {
    json: bool,
    quick: bool,
    filter: Option<String>,
    dump_grids: Option<PathBuf>,
}

fn parse_args() -> CliOpts {
    let mut opts = CliOpts {
        json: false,
        quick: false,
        filter: None,
        dump_grids: None,
    };
    let mut args = env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--json" => opts.json = true,
            "--quick" => opts.quick = true,
            "--filter" => opts.filter = args.next(),
            "--dump-grids" => opts.dump_grids = args.next().map(PathBuf::from),
            _ => {}
        }
    }
    opts
}

fn should_run(filter: Option<&str>, name: &str) -> bool {
    filter.is_none_or(|f| name.contains(f))
}

fn write_grid_fixture(dir: &Path, name: &str, grid: &GridBuffer) {
    let mut out = Vec::with_capacity(32 + grid.cells_packed.len() + grid.text_utf8.len());
    // Little-endian header: cols(u16), rows(u16), default_fg(u32), default_bg(u32),
    // cursor_col(u16), cursor_row(u16), cursor_visible(u32), cells_len(u32), text_len(u32).
    out.extend_from_slice(&grid.cols.to_le_bytes());
    out.extend_from_slice(&grid.rows.to_le_bytes());
    out.extend_from_slice(&grid.default_fg_rgba.to_le_bytes());
    out.extend_from_slice(&grid.default_bg_rgba.to_le_bytes());
    out.extend_from_slice(&grid.cursor_col.to_le_bytes());
    out.extend_from_slice(&grid.cursor_row.to_le_bytes());
    out.extend_from_slice(&u32::from(grid.cursor_visible).to_le_bytes());
    out.extend_from_slice(&(grid.cells_packed.len() as u32).to_le_bytes());
    out.extend_from_slice(&(grid.text_utf8.len() as u32).to_le_bytes());
    out.extend_from_slice(&grid.cells_packed);
    out.extend_from_slice(&grid.text_utf8);
    let path = dir.join(format!("{name}.gridbin"));
    fs::write(&path, &out).unwrap_or_else(|e| panic!("failed to write {}: {e}", path.display()));
}

fn dump_swift_fixtures(dir: &Path) {
    fs::create_dir_all(dir).expect("create grid fixture dir");
    let specs: &[(&str, u16, u16, Vec<u8>)] = &[
        ("phone_code", 48, 42, workloads::dense_code_screen(48, 42)),
        ("phone_tui", 48, 42, workloads::tui_truecolor_frame(48, 42, 7)),
        ("desktop_code", 120, 40, workloads::dense_code_screen(120, 40)),
        ("desktop_tui", 120, 40, workloads::tui_truecolor_frame(120, 40, 7)),
        ("wide_tui", 200, 60, workloads::tui_truecolor_frame(200, 60, 7)),
        ("phone_unicode", 48, 42, workloads::unicode_nerd_screen(48, 42)),
        ("desktop_urls", 120, 40, workloads::url_dense_screen(120, 40)),
    ];
    for (name, cols, rows, vt) in specs {
        let mut term = LocalTerminal::new(*cols, *rows).expect("term init");
        term.feed_vt(vt);
        let snap = term.snapshot(true).expect("snap").expect("dirty");
        let grid = pack_snapshot(&snap, 1);
        write_grid_fixture(dir, name, &grid);
    }
}

fn measure_memory(name: &str, cols: u16, rows: u16, vt: &[u8]) -> MemoryFootprint {
    let s0 = AllocSnapshot::capture();
    let mut term = LocalTerminal::new(cols, rows).expect("term init");
    term.feed_vt(vt);
    let s1 = AllocSnapshot::capture();
    let snap = term.snapshot(true).expect("snap").expect("dirty");
    let s2 = AllocSnapshot::capture();
    let grid = pack_snapshot(&snap, 1);
    let s3 = AllocSnapshot::capture();

    let d_term = AllocDelta::between(s0, s1);
    let d_snap = AllocDelta::between(s1, s2);
    let d_grid = AllocDelta::between(s2, s3);

    let cells_packed_bytes = grid.cells_packed.len();
    let text_utf8_bytes = grid.text_utf8.len();
    black_box((&term, &snap, &grid));

    MemoryFootprint {
        name: name.to_owned(),
        cols,
        rows,
        terminal_live_bytes: d_term.net_live_delta_bytes.max(0) as usize,
        snapshot_live_bytes: d_snap.net_live_delta_bytes.max(0) as usize,
        grid_buffer_live_bytes: d_grid.net_live_delta_bytes.max(0) as usize,
        cells_packed_bytes,
        text_utf8_bytes,
    }
}

fn main() {
    let opts = parse_args();
    if let Some(dir) = &opts.dump_grids {
        dump_swift_fixtures(dir);
        if !opts.json {
            eprintln!("dumped packed grid fixtures to {}", dir.display());
        }
    }

    let rss_start = read_rss();
    let (warmup, iters_fast, iters_med, iters_heavy) = if opts.quick {
        (5, 30, 15, 8)
    } else {
        (20, 200, 100, 40)
    };

    let mut benchmarks = Vec::new();
    let filter = opts.filter.as_deref();

    // 1. Stage-isolated benchmarks (phone 48x42 & desktop 120x40)
    for (label, cols, rows) in [("phone", 48u16, 42u16), ("desktop", 120u16, 40u16)] {
        let name = format!("stage_vt_feed_{label}");
        if should_run(filter, &name) {
            let mut term = LocalTerminal::new(cols, rows).unwrap();
            let frames: Vec<Vec<u8>> = (0..8)
                .map(|i| workloads::tui_truecolor_frame(cols, rows, i))
                .collect();
            benchmarks.push(run_bench(&name, "stage", cols, rows, warmup, iters_fast, |i| {
                let bytes = &frames[i % frames.len()];
                term.feed_vt(bytes);
                bytes.len()
            }));
        }

        let name = format!("stage_snapshot_dirty_full_{label}");
        if should_run(filter, &name) {
            let mut term = LocalTerminal::new(cols, rows).unwrap();
            let frame = workloads::tui_truecolor_frame(cols, rows, 1);
            benchmarks.push(run_bench(&name, "stage", cols, rows, warmup, iters_med, |_| {
                term.feed_vt(&frame);
                let snap = term.snapshot(false).unwrap().unwrap();
                snap.cells.len()
            }));
        }

        let name = format!("stage_snapshot_dirty_1row_{label}");
        if should_run(filter, &name) {
            let mut term = LocalTerminal::new(cols, rows).unwrap();
            term.feed_vt(&workloads::dense_code_screen(cols, rows));
            let _ = term.snapshot(true).unwrap();
            let updates: Vec<Vec<u8>> = (0..16)
                .map(|i| workloads::single_row_update(cols, rows, i))
                .collect();
            benchmarks.push(run_bench(&name, "stage", cols, rows, warmup, iters_med, |i| {
                term.feed_vt(&updates[i % updates.len()]);
                let snap = term.snapshot(false).unwrap().unwrap();
                snap.cells.len()
            }));
        }

        let name = format!("stage_snapshot_clean_noforce_{label}");
        if should_run(filter, &name) {
            let mut term = LocalTerminal::new(cols, rows).unwrap();
            term.feed_vt(&workloads::dense_code_screen(cols, rows));
            let _ = term.snapshot(true).unwrap();
            benchmarks.push(run_bench(&name, "stage", cols, rows, warmup, iters_fast, |_| {
                let res = term.snapshot(false).unwrap();
                usize::from(res.is_some())
            }));
        }

        let name = format!("stage_snapshot_clean_force_{label}");
        if should_run(filter, &name) {
            let mut term = LocalTerminal::new(cols, rows).unwrap();
            term.feed_vt(&workloads::dense_code_screen(cols, rows));
            let _ = term.snapshot(true).unwrap();
            benchmarks.push(run_bench(&name, "stage", cols, rows, warmup, iters_med, |_| {
                let snap = term.snapshot(true).unwrap().unwrap();
                snap.cells.len()
            }));
        }

        let name = format!("stage_pack_snapshot_{label}");
        if should_run(filter, &name) {
            let mut term = LocalTerminal::new(cols, rows).unwrap();
            term.feed_vt(&workloads::tui_truecolor_frame(cols, rows, 3));
            let snap = term.snapshot(true).unwrap().unwrap();
            benchmarks.push(run_bench(&name, "stage", cols, rows, warmup, iters_fast, |i| {
                let buf = pack_snapshot(&snap, i as u64);
                buf.cells_packed.len() + buf.text_utf8.len()
            }));
        }
    }

    // 2. End-to-end Rust draw frame pipelines (VT -> snapshot -> pack_snapshot)
    for (label, cols, rows, iters) in [
        ("phone", 48u16, 42u16, iters_med),
        ("desktop", 120u16, 40u16, iters_med),
    ] {
        let name = format!("frame_typing_1char_{label}");
        if should_run(filter, &name) {
            let mut term = LocalTerminal::new(cols, rows).unwrap();
            term.feed_vt(&workloads::dense_code_screen(cols, rows));
            term.feed_vt(b"\x1b[2;10H");
            let _ = term.snapshot(true).unwrap();
            let chars = [b"a", b"b", b"c", b"d", b"e", b"f", b"g", b"h"];
            benchmarks.push(run_bench(&name, "frame", cols, rows, warmup, iters, |i| {
                if i % 32 == 0 {
                    term.feed_vt(b"\x1b[2;10H");
                }
                term.feed_vt(chars[i % chars.len()]);
                let snap = term.snapshot(true).unwrap().unwrap();
                let buf = pack_snapshot(&snap, i as u64);
                buf.cells_packed.len() + buf.text_utf8.len()
            }));
        }

        let name = format!("frame_scroll_stream_{label}");
        if should_run(filter, &name) {
            let mut term = LocalTerminal::new(cols, rows).unwrap();
            term.feed_vt(&workloads::dense_code_screen(cols, rows));
            let _ = term.snapshot(true).unwrap();
            let lines: Vec<Vec<u8>> = (0..32).map(workloads::scroll_log_line).collect();
            benchmarks.push(run_bench(&name, "frame", cols, rows, warmup, iters, |i| {
                term.feed_vt(&lines[i % lines.len()]);
                let snap = term.snapshot(true).unwrap().unwrap();
                let buf = pack_snapshot(&snap, i as u64);
                buf.cells_packed.len() + buf.text_utf8.len()
            }));
        }
    }

    for (label, cols, rows, iters) in [
        ("phone", 48u16, 42u16, iters_med),
        ("desktop", 120u16, 40u16, iters_med),
        ("wide", 200u16, 60u16, iters_heavy),
    ] {
        let name = format!("frame_tui_truecolor_{label}");
        if should_run(filter, &name) {
            let mut term = LocalTerminal::new(cols, rows).unwrap();
            let frames: Vec<Vec<u8>> = (0..8)
                .map(|i| workloads::tui_truecolor_frame(cols, rows, i))
                .collect();
            benchmarks.push(run_bench(&name, "frame", cols, rows, warmup, iters, |i| {
                term.feed_vt(&frames[i % frames.len()]);
                let snap = term.snapshot(true).unwrap().unwrap();
                let buf = pack_snapshot(&snap, i as u64);
                buf.cells_packed.len() + buf.text_utf8.len()
            }));
        }
    }

    let name = "frame_unicode_nerd_phone";
    if should_run(filter, name) {
        let mut term = LocalTerminal::new(48, 42).unwrap();
        let vt = workloads::unicode_nerd_screen(48, 42);
        benchmarks.push(run_bench(name, "frame", 48, 42, warmup, iters_med, |i| {
            term.feed_vt(&vt);
            let snap = term.snapshot(true).unwrap().unwrap();
            let buf = pack_snapshot(&snap, i as u64);
            buf.cells_packed.len() + buf.text_utf8.len()
        }));
    }

    let name = "frame_url_dense_desktop";
    if should_run(filter, name) {
        let mut term = LocalTerminal::new(120, 40).unwrap();
        let vt = workloads::url_dense_screen(120, 40);
        benchmarks.push(run_bench(name, "frame", 120, 40, warmup, iters_med, |i| {
            term.feed_vt(&vt);
            let snap = term.snapshot(true).unwrap().unwrap();
            let buf = pack_snapshot(&snap, i as u64);
            buf.cells_packed.len() + buf.text_utf8.len()
        }));
    }

    let name = "frame_watch_mode_desktop";
    if should_run(filter, name) {
        let mut term = LocalTerminal::new(120, 40).unwrap();
        let viewports: Vec<Vec<String>> = (0..4)
            .map(|i| workloads::watch_viewport_rows(120, 40, i))
            .collect();
        benchmarks.push(run_bench(name, "frame", 120, 40, warmup, iters_med, |i| {
            term.feed_watch_frame(&viewports[i % viewports.len()], Some((12, 5)));
            let snap = term.snapshot(true).unwrap().unwrap();
            let buf = pack_snapshot(&snap, i as u64);
            buf.cells_packed.len() + buf.text_utf8.len()
        }));
    }

    // Exact current DriveSession hot path via TerminalActor (single round-trip + pack).
    let name = "frame_actor_roundtrip_phone";
    if should_run(filter, name) {
        let actor = TerminalActor::spawn(48, 42).unwrap();
        let frames: Vec<Vec<u8>> = (0..8)
            .map(|i| workloads::tui_truecolor_frame(48, 42, i))
            .collect();
        benchmarks.push(run_bench(name, "actor", 48, 42, warmup, iters_med, |i| {
            let (snap, _clip) = actor
                .feed_vt_and_snapshot(frames[i % frames.len()].clone(), false)
                .unwrap();
            let snap = snap.unwrap();
            let buf = pack_snapshot(&snap, i as u64);
            buf.cells_packed.len() + buf.text_utf8.len()
        }));
    }

    // LocalEcho prediction + pack_snapshot (typing input -> UI feedback).
    let name = "frame_local_echo_phone";
    if should_run(filter, name) {
        let mut term = LocalTerminal::new(48, 42).unwrap();
        term.feed_vt(&workloads::dense_code_screen(48, 42));
        term.feed_vt(b"\x1b[2;4H");
        let mut snap = term.snapshot(true).unwrap().unwrap();
        let mut echo = LocalEcho::new();
        benchmarks.push(run_bench(name, "input", 48, 42, warmup, iters_fast, |i| {
            if let Some(c) = snap.cursor.as_mut() {
                c.col = 4 + (i as u16 % 30);
            }
            echo.predict(&mut snap, "x");
            let buf = pack_snapshot(&snap, i as u64);
            buf.cells_packed.len() + buf.text_utf8.len()
        }));
    }

    // Tmux burst: 50 small %output lines processed uncoalesced (current tmux.rs behavior).
    let name = "burst_tmux_50chunks_uncoalesced_phone";
    if should_run(filter, name) {
        let mut term = LocalTerminal::new(48, 42).unwrap();
        let burst = workloads::tmux_output_burst(50, 0);
        benchmarks.push(run_bench(name, "burst", 48, 42, 2, iters_heavy, |i| {
            let mut last_bytes = 0usize;
            for line in &burst {
                if let CcLine::Output { bytes, .. } = parse_cc_line(line) {
                    term.feed_vt(&bytes);
                    let _ = term.take_clipboard();
                    if let Some(snap) = term.snapshot(true).unwrap() {
                        let buf = pack_snapshot(&snap, i as u64);
                        last_bytes = buf.cells_packed.len() + buf.text_utf8.len();
                    }
                }
            }
            last_bytes
        }));
    }

    // Tmux burst: same 50 %output lines coalesced into 1 snapshot+pack (target behavior reference).
    let name = "burst_tmux_50chunks_coalesced_phone";
    if should_run(filter, name) {
        let mut term = LocalTerminal::new(48, 42).unwrap();
        let burst = workloads::tmux_output_burst(50, 0);
        benchmarks.push(run_bench(name, "burst", 48, 42, 2, iters_heavy, |i| {
            for line in &burst {
                if let CcLine::Output { bytes, .. } = parse_cc_line(line) {
                    term.feed_vt(&bytes);
                }
            }
            let _ = term.take_clipboard();
            let snap = term.snapshot(false).unwrap().unwrap();
            let buf = pack_snapshot(&snap, i as u64);
            buf.cells_packed.len() + buf.text_utf8.len()
        }));
    }

    // Protobuf decode of Zellij Render message containing a full desktop TUI frame.
    let name = "wire_protobuf_decode_tui_desktop";
    if should_run(filter, name) {
        let content = String::from_utf8(workloads::tui_truecolor_frame(120, 40, 5)).unwrap();
        let encoded = ServerToClientMsg {
            message: Some(S2C::Render(RenderMsg { content })),
        }
        .encode_to_vec();
        benchmarks.push(run_bench(name, "wire", 120, 40, warmup, iters_fast, |_| {
            let msg = ServerToClientMsg::decode(encoded.as_slice()).unwrap();
            match msg.message {
                Some(S2C::Render(r)) => r.content.len(),
                _ => 0,
            }
        }));
    }

    // 3. Steady-state memory footprints
    let memory = vec![
        measure_memory("phone_tui", 48, 42, &workloads::tui_truecolor_frame(48, 42, 1)),
        measure_memory("desktop_tui", 120, 40, &workloads::tui_truecolor_frame(120, 40, 1)),
        measure_memory("wide_tui", 200, 60, &workloads::tui_truecolor_frame(200, 60, 1)),
    ];

    let rss_end = read_rss();
    let report = BenchReport {
        rss_start,
        rss_end,
        benchmarks,
        memory,
    };

    if opts.json {
        println!("{}", serde_json::to_string_pretty(&report).unwrap());
    } else {
        println!(
            "{:<40} {:>7} {:>8} {:>8} {:>8} {:>8} {:>9} {:>10}",
            "BENCHMARK", "GRID", "MEAN us", "P50 us", "P95 us", "CPU us", "ALLOCS", "ALLOC KB"
        );
        for b in &report.benchmarks {
            println!(
                "{:<40} {:>3}x{:<3} {:>8.1} {:>8.1} {:>8.1} {:>8.1} {:>9.0} {:>10.1}",
                b.name,
                b.cols,
                b.rows,
                b.wall_us_mean,
                b.wall_us_p50,
                b.wall_us_p95,
                b.cpu_us_mean,
                b.alloc_calls_per_iter,
                b.alloc_bytes_per_iter / 1024.0
            );
        }
        println!();
        println!(
            "RSS: start={} KB, end={} KB, HWM={} KB",
            report.rss_start.vm_rss_kb, report.rss_end.vm_rss_kb, report.rss_end.vm_hwm_kb
        );
        for m in &report.memory {
            println!(
                "MEM {:<12} {:>3}x{:<3}: snapshot={:.1} KB, grid_buf={:.1} KB (cells={} B, text={} B)",
                m.name,
                m.cols,
                m.rows,
                m.snapshot_live_bytes as f64 / 1024.0,
                m.grid_buffer_live_bytes as f64 / 1024.0,
                m.cells_packed_bytes,
                m.text_utf8_bytes
            );
        }
    }
}
