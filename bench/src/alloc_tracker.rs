use std::alloc::{GlobalAlloc, Layout, System};
use std::sync::atomic::{AtomicUsize, Ordering};

pub struct TrackingAlloc;

static ALLOC_CALLS: AtomicUsize = AtomicUsize::new(0);
static REALLOC_CALLS: AtomicUsize = AtomicUsize::new(0);
static ALLOC_BYTES: AtomicUsize = AtomicUsize::new(0);
static LIVE_BYTES: AtomicUsize = AtomicUsize::new(0);
static PEAK_LIVE_BYTES: AtomicUsize = AtomicUsize::new(0);

fn record_live_add(bytes: usize) {
    let cur = LIVE_BYTES.fetch_add(bytes, Ordering::Relaxed) + bytes;
    let mut peak = PEAK_LIVE_BYTES.load(Ordering::Relaxed);
    while cur > peak {
        match PEAK_LIVE_BYTES.compare_exchange_weak(
            peak,
            cur,
            Ordering::Relaxed,
            Ordering::Relaxed,
        ) {
            Ok(_) => break,
            Err(actual) => peak = actual,
        }
    }
}

unsafe impl GlobalAlloc for TrackingAlloc {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let ptr = unsafe { System.alloc(layout) };
        if !ptr.is_null() {
            ALLOC_CALLS.fetch_add(1, Ordering::Relaxed);
            ALLOC_BYTES.fetch_add(layout.size(), Ordering::Relaxed);
            record_live_add(layout.size());
        }
        ptr
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        unsafe { System.dealloc(ptr, layout) };
        LIVE_BYTES.fetch_sub(layout.size(), Ordering::Relaxed);
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        let ptr = unsafe { System.alloc_zeroed(layout) };
        if !ptr.is_null() {
            ALLOC_CALLS.fetch_add(1, Ordering::Relaxed);
            ALLOC_BYTES.fetch_add(layout.size(), Ordering::Relaxed);
            record_live_add(layout.size());
        }
        ptr
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        let out = unsafe { System.realloc(ptr, layout, new_size) };
        if !out.is_null() {
            REALLOC_CALLS.fetch_add(1, Ordering::Relaxed);
            if new_size >= layout.size() {
                let delta = new_size - layout.size();
                ALLOC_BYTES.fetch_add(delta, Ordering::Relaxed);
                record_live_add(delta);
            } else {
                let delta = layout.size() - new_size;
                LIVE_BYTES.fetch_sub(delta, Ordering::Relaxed);
            }
        }
        out
    }
}

#[derive(Debug, Clone, Copy, Default)]
pub struct AllocSnapshot {
    pub alloc_calls: usize,
    pub realloc_calls: usize,
    pub alloc_bytes: usize,
    pub live_bytes: usize,
    pub peak_live_bytes: usize,
}

impl AllocSnapshot {
    pub fn capture() -> Self {
        Self {
            alloc_calls: ALLOC_CALLS.load(Ordering::Relaxed),
            realloc_calls: REALLOC_CALLS.load(Ordering::Relaxed),
            alloc_bytes: ALLOC_BYTES.load(Ordering::Relaxed),
            live_bytes: LIVE_BYTES.load(Ordering::Relaxed),
            peak_live_bytes: PEAK_LIVE_BYTES.load(Ordering::Relaxed),
        }
    }

    pub fn reset_peak() {
        let cur = LIVE_BYTES.load(Ordering::Relaxed);
        PEAK_LIVE_BYTES.store(cur, Ordering::Relaxed);
    }
}

#[derive(Debug, Clone, Copy, Default)]
pub struct AllocDelta {
    pub alloc_calls: usize,
    pub realloc_calls: usize,
    pub alloc_bytes: usize,
    pub peak_live_delta_bytes: usize,
    pub net_live_delta_bytes: isize,
}

impl AllocDelta {
    pub fn between(start: AllocSnapshot, end: AllocSnapshot) -> Self {
        Self {
            alloc_calls: end.alloc_calls.saturating_sub(start.alloc_calls),
            realloc_calls: end.realloc_calls.saturating_sub(start.realloc_calls),
            alloc_bytes: end.alloc_bytes.saturating_sub(start.alloc_bytes),
            peak_live_delta_bytes: end.peak_live_bytes.saturating_sub(start.live_bytes),
            net_live_delta_bytes: end.live_bytes as isize - start.live_bytes as isize,
        }
    }
}
