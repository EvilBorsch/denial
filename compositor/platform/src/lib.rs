#![deny(unsafe_op_in_unsafe_fn)]
#![deny(clippy::undocumented_unsafe_blocks)]

pub mod bus;
pub mod cpu_scheduling;
pub mod loop_wake;
#[cfg(feature = "flutter")]
pub mod wakeup;

/// Суммарное время сна системы с момента загрузки (`CLOCK_BOOTTIME - CLOCK_MONOTONIC`).
pub fn time_suspended() -> std::time::Duration {
    fn read_clock(clock: libc::clockid_t) -> std::time::Duration {
        let mut ts = libc::timespec {
            tv_sec: 0,
            tv_nsec: 0,
        };
        // SAFETY: `ts` — валидный указатель на timespec для Linux clock_gettime.
        let rc = unsafe { libc::clock_gettime(clock, &mut ts) };
        if rc != 0 || ts.tv_sec < 0 || ts.tv_nsec < 0 {
            return std::time::Duration::ZERO;
        }
        std::time::Duration::new(ts.tv_sec as u64, ts.tv_nsec as u32)
    }
    let monotonic = read_clock(libc::CLOCK_MONOTONIC);
    let boottime = read_clock(libc::CLOCK_BOOTTIME);
    boottime.saturating_sub(monotonic)
}
