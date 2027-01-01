//! Samples processes for scripts/benchmark-bridge.js, on macOS only:
//! `process-stats <interval in ms> <pid>...` prints a JSON line per interval with each
//! process's physical footprint, its highest so far, and the processor time it has used.

// libc points to another crate for the clock's two types, which is not worth one here.
#[cfg(target_os = "macos")]
#[allow(deprecated)]
fn main() {
    use std::mem::MaybeUninit;

    /// `None` once the process has ended.
    fn usage(pid: i32) -> Option<libc::rusage_info_v4> {
        let mut usage = MaybeUninit::<libc::rusage_info_v4>::zeroed();
        // SAFETY: the flavor matches the buffer, which outlives the call and is valid
        // when zeroed.
        unsafe {
            let status = libc::proc_pid_rusage(pid, libc::RUSAGE_INFO_V4, usage.as_mut_ptr().cast());
            (status == 0).then(|| usage.assume_init())
        }
    }
    /// Processor time is counted in ticks of the system clock.
    fn nanoseconds_per_tick() -> f64 {
        let mut base = libc::mach_timebase_info { numer: 0, denom: 0 };
        // SAFETY: the pointer is to a local that outlives the call.
        unsafe {
            libc::mach_timebase_info(&raw mut base);
        }
        f64::from(base.numer) / f64::from(base.denom)
    }

    let mut numbers = std::env::args().skip(1).map(|argument| argument.parse::<u32>().expect("a number"));
    let interval = std::time::Duration::from_millis(numbers.next().expect("an interval").into());
    let pids: Vec<i32> = numbers.map(|pid| pid.try_into().expect("a process id")).collect();
    let tick = nanoseconds_per_tick();
    loop {
        let sample: serde_json::Map<String, serde_json::Value> = pids
            .iter()
            .filter_map(|pid| usage(*pid).map(|usage| (pid, usage)))
            .map(|(pid, usage)| {
                #[allow(clippy::cast_precision_loss)]
                let cpu_ms = (usage.ri_user_time + usage.ri_system_time) as f64 * tick / 1e6;
                let (now, peak) = (usage.ri_phys_footprint, usage.ri_lifetime_max_phys_footprint);
                (pid.to_string(), serde_json::json!({ "footprint": now, "peak": peak, "cpuMs": cpu_ms }))
            })
            .collect();
        println!("{}", serde_json::Value::Object(sample));
        std::thread::sleep(interval);
    }
}

#[cfg(not(target_os = "macos"))]
fn main() {
    eprintln!("process-stats runs on macOS only");
    std::process::exit(1);
}
