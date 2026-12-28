use std::hint::black_box;
use std::time::Instant;

use serde::Serialize;

use crate::alloc_tracker::{AllocDelta, AllocSnapshot};

#[repr(C)]
#[derive(Default)]
struct Timespec {
    tv_sec: i64,
    tv_nsec: i64,
}

#[cfg(target_os = "linux")]
const CLOCK_PROCESS_CPUTIME_ID: i32 = 2;

#[cfg(target_os = "macos")]
const CLOCK_PROCESS_CPUTIME_ID: i32 = 12;

#[cfg(unix)]
unsafe extern "C" {
    fn clock_gettime(clk_id: i32, tp: *mut Timespec) -> i32;
}

pub fn process_cpu_ns() -> u64 {
    #[cfg(unix)]
    {
        let mut ts = Timespec::default();
        let rc = unsafe { clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &mut ts) };
        if rc == 0 && ts.tv_sec >= 0 && ts.tv_nsec >= 0 {
            return (ts.tv_sec as u64) * 1_000_000_000 + (ts.tv_nsec as u64);
        }
    }
    0
}

#[derive(Debug, Clone, Copy, Default, Serialize)]
pub struct RssSnapshot {
    pub vm_rss_kb: u64,
    pub vm_hwm_kb: u64,
}

pub fn read_rss() -> RssSnapshot {
    let mut snap = RssSnapshot::default();
    if let Ok(text) = std::fs::read_to_string("/proc/self/status") {
        for line in text.lines() {
            if let Some(rest) = line.strip_prefix("VmRSS:") {
                snap.vm_rss_kb = parse_kb(rest);
            } else if let Some(rest) = line.strip_prefix("VmHWM:") {
                snap.vm_hwm_kb = parse_kb(rest);
            }
        }
    }
    snap
}

fn parse_kb(raw: &str) -> u64 {
    raw.split_whitespace()
        .next()
        .and_then(|s| s.parse::<u64>().ok())
        .unwrap_or(0)
}

#[derive(Debug, Clone, Serialize)]
pub struct BenchCase {
    pub name: String,
    pub category: String,
    pub cols: u16,
    pub rows: u16,
    pub iterations: usize,
    pub wall_us_mean: f64,
    pub wall_us_p50: f64,
    pub wall_us_p95: f64,
    pub wall_us_min: f64,
    pub wall_us_max: f64,
    pub cpu_us_mean: f64,
    pub alloc_calls_per_iter: f64,
    pub realloc_calls_per_iter: f64,
    pub alloc_bytes_per_iter: f64,
    pub peak_live_delta_bytes: usize,
    pub output_bytes: usize,
}

pub fn run_bench<F>(
    name: &str,
    category: &str,
    cols: u16,
    rows: u16,
    warmup: usize,
    iterations: usize,
    mut f: F,
) -> BenchCase
where
    F: FnMut(usize) -> usize,
{
    for i in 0..warmup {
        black_box(f(i));
    }

    let mut samples_ns = Vec::with_capacity(iterations);
    let mut last_output_bytes = 0usize;

    AllocSnapshot::reset_peak();
    let alloc_start = AllocSnapshot::capture();
    let cpu_start = process_cpu_ns();

    for i in 0..iterations {
        let t0 = Instant::now();
        let out_bytes = black_box(f(warmup + i));
        let dt_ns = t0.elapsed().as_nanos() as u64;
        samples_ns.push(dt_ns);
        last_output_bytes = out_bytes;
    }

    let cpu_end = process_cpu_ns();
    let alloc_end = AllocSnapshot::capture();
    let delta = AllocDelta::between(alloc_start, alloc_end);

    samples_ns.sort_unstable();
    let sum_ns: u128 = samples_ns.iter().map(|&v| u128::from(v)).sum();
    let n = iterations.max(1) as f64;
    let wall_us_mean = (sum_ns as f64 / n) / 1_000.0;
    let wall_us_min = samples_ns.first().copied().unwrap_or(0) as f64 / 1_000.0;
    let wall_us_max = samples_ns.last().copied().unwrap_or(0) as f64 / 1_000.0;
    let wall_us_p50 = percentile_us(&samples_ns, 50);
    let wall_us_p95 = percentile_us(&samples_ns, 95);
    let cpu_us_mean = (cpu_end.saturating_sub(cpu_start) as f64 / n) / 1_000.0;

    BenchCase {
        name: name.to_owned(),
        category: category.to_owned(),
        cols,
        rows,
        iterations,
        wall_us_mean: round2(wall_us_mean),
        wall_us_p50: round2(wall_us_p50),
        wall_us_p95: round2(wall_us_p95),
        wall_us_min: round2(wall_us_min),
        wall_us_max: round2(wall_us_max),
        cpu_us_mean: round2(cpu_us_mean),
        alloc_calls_per_iter: round2(delta.alloc_calls as f64 / n),
        realloc_calls_per_iter: round2(delta.realloc_calls as f64 / n),
        alloc_bytes_per_iter: round2(delta.alloc_bytes as f64 / n),
        peak_live_delta_bytes: delta.peak_live_delta_bytes,
        output_bytes: last_output_bytes,
    }
}

fn percentile_us(sorted_ns: &[u64], pct: usize) -> f64 {
    if sorted_ns.is_empty() {
        return 0.0;
    }
    let idx = ((sorted_ns.len() - 1) * pct) / 100;
    sorted_ns[idx] as f64 / 1_000.0
}

fn round2(v: f64) -> f64 {
    (v * 100.0).round() / 100.0
}
