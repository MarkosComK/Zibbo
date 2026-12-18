//! Memory and CPU accounting.
//!
//! `Counting` wraps the system allocator and tracks live heap bytes, the Rust
//! counterpart of the JVM's "heap used after GC" that the Java side reports.
//! It costs one relaxed atomic add per allocation, a small handicap for Rust
//! that we accept for an exact number.

use std::alloc::{GlobalAlloc, Layout, System};
use std::sync::atomic::{AtomicUsize, Ordering};

pub struct Counting;

static LIVE: AtomicUsize = AtomicUsize::new(0);

unsafe impl GlobalAlloc for Counting {
    #[inline]
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let p = System.alloc(layout);
        if !p.is_null() {
            LIVE.fetch_add(layout.size(), Ordering::Relaxed);
        }
        p
    }
    #[inline]
    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        let p = System.alloc_zeroed(layout);
        if !p.is_null() {
            LIVE.fetch_add(layout.size(), Ordering::Relaxed);
        }
        p
    }
    #[inline]
    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        System.dealloc(ptr, layout);
        LIVE.fetch_sub(layout.size(), Ordering::Relaxed);
    }
    #[inline]
    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        let p = System.realloc(ptr, layout, new_size);
        if !p.is_null() {
            if new_size >= layout.size() {
                LIVE.fetch_add(new_size - layout.size(), Ordering::Relaxed);
            } else {
                LIVE.fetch_sub(layout.size() - new_size, Ordering::Relaxed);
            }
        }
        p
    }
}

/// Live heap bytes requested through the global allocator (needs
/// `#[global_allocator] static A: Counting = Counting;` in the binary).
pub fn live_bytes() -> usize {
    LIVE.load(Ordering::Relaxed)
}

/// Resident set size of this process.
pub fn rss_bytes() -> Option<usize> {
    #[cfg(target_os = "linux")]
    {
        let s = std::fs::read_to_string("/proc/self/status").ok()?;
        let line = s.lines().find(|l| l.starts_with("VmRSS:"))?;
        let kb: usize = line.split_whitespace().nth(1)?.parse().ok()?;
        Some(kb * 1024)
    }
    #[cfg(target_os = "macos")]
    {
        mac::rss()
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        None
    }
}

/// Process CPU time (user + system) in seconds, all threads.
pub fn cpu_seconds() -> f64 {
    #[repr(C)]
    struct TimeVal {
        sec: i64,
        #[cfg(target_os = "macos")]
        usec: i32,
        #[cfg(not(target_os = "macos"))]
        usec: i64,
    }
    #[repr(C)]
    struct RUsage {
        utime: TimeVal,
        stime: TimeVal,
        rest: [i64; 14],
    }
    extern "C" {
        fn getrusage(who: i32, usage: *mut RUsage) -> i32;
    }
    let mut ru = std::mem::MaybeUninit::<RUsage>::zeroed();
    // RUSAGE_SELF = 0 on Linux and macOS
    if unsafe { getrusage(0, ru.as_mut_ptr()) } != 0 {
        return 0.0;
    }
    let ru = unsafe { ru.assume_init() };
    let t = |tv: &TimeVal| tv.sec as f64 + tv.usec as f64 / 1e6;
    t(&ru.utime) + t(&ru.stime)
}

#[cfg(target_os = "macos")]
mod mac {
    #[repr(C)]
    struct MachTaskBasicInfo {
        virtual_size: u64,
        resident_size: u64,
        resident_size_max: u64,
        user_time: [i32; 2],
        system_time: [i32; 2],
        policy: i32,
        suspend_count: i32,
    }
    extern "C" {
        static mach_task_self_: u32;
        fn task_info(task: u32, flavor: i32, info: *mut i32, count: *mut u32) -> i32;
    }
    const MACH_TASK_BASIC_INFO: i32 = 20;

    pub fn rss() -> Option<usize> {
        let mut info = std::mem::MaybeUninit::<MachTaskBasicInfo>::zeroed();
        let mut count = (std::mem::size_of::<MachTaskBasicInfo>() / 4) as u32;
        let kr = unsafe { task_info(mach_task_self_, MACH_TASK_BASIC_INFO, info.as_mut_ptr() as *mut i32, &mut count) };
        if kr != 0 {
            return None;
        }
        Some(unsafe { info.assume_init() }.resident_size as usize)
    }
}
