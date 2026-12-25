//! An interaction floor for a GPU whose kernel driver scales it by load.
//!
//! A devfreq governor such as simple_ondemand averages GPU utilization over a
//! polling window, typically 50 ms. Denial's frames are serialized: the GPU
//! waits while the CPU prepares each frame, and its work must finish before
//! the next vblank. A frame that misses its vblank halves the frame rate and
//! so lowers the measured load. The governor then sees headroom exactly when
//! frames are late, and an animation can run at the device's lowest useful
//! frequency from its first frame to its last.
//!
//! The semantic hint worker knows when the user interacts or the shell moves
//! before any frame work starts. For the same hold time as the CPU floors
//! (and while the shell animates or is dragged, plus a short hold after), the
//! GPU holds a minimum frequency, and afterwards Denial withdraws it (writes
//! 0, devfreq's "no minimum"):
//!
//! - On drivers that honor frame fence deadlines (Adreno, panfrost), the floor
//!   is the lowest operating point of at least half the highest. The deadlines
//!   Denial sets on frame fences raise the clock from there for any frame that
//!   needs more. The shell's own motion has a level of its own,
//!   [`SHELL_MOTION_CLOCK`].
//! - On drivers that ignore fence deadlines (panthor, and msm in a kernel
//!   without [`MSM_DEADLINE_LEAD`]), nothing would raise the clock from the
//!   lower level, so the floor stays at the highest operating point.
//!
//! Identical swipes on a Motorola Edge 70 at 120 Hz (Adreno, 259 to 1150 MHz,
//! 2026-12-24), as frames dropped and battery power:
//!
//! | minimum | scrolling an app | the shade (before) | the shade (after) |
//! |---|---|---|---|
//! | none | 2.2 %, 1.53 W | 2.7 %, 1.58 W | |
//! | 645 MHz | 1.6 %, 1.57 W | 1.8 %, 1.62 W | 0.0-0.3 % |
//! | 1150 MHz | 1.5 %, 2.02 W | 0.2 %, 1.86 W | 0.0-0.2 % |
//!
//! Withdrawing restores no value read back: `min_freq` reads the effective
//! minimum, which includes the GPU driver's own short boosts
//! (`msm_devfreq_boost`), so a minimum read before raising and written back
//! afterwards kept msm GPUs at twice an idle clock for good (684 MHz on
//! SM8750 / Xiaomi 17, 922 MHz on RedMagic 11 Pro). The system grants the
//! write to Denial alone, so no one else's minimum is lost; Denial also
//! withdraws any minimum when it starts, such as one an earlier Denial left
//! raised when it exited.
//!
//! Denial raises no floor while something caps the GPU below its highest
//! operating point: a power-saver profile, a thermal limit. devfreq clamps a
//! minimum to the current maximum, so the floor would pin the GPU at its cap
//! for the whole interaction, the opposite of what the cap is for. The cap
//! is read when an interaction starts: devfreq announces no change to
//! `max_freq`, and one read per interaction is cheaper than watching it.
//!
//! Only a GPU devfreq device whose `min_freq` Denial may write is used. The
//! system grants that permission with a udev rule (the phone image does for
//! Adreno and Mali GPUs), so a GPU without devfreq, or one whose system does
//! not opt in, is unchanged.
//!
//! DENIAL_GPU_HINTS=0 disables the floor.
use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::unix::fs::FileExt;
use std::path::{Path, PathBuf};

const DEVFREQ: &str = "/sys/class/devfreq";
/// Kernel drivers whose devfreq device is a GPU. The msm driver binds its
/// Adreno GPU as "adreno"; ARM Mali GPUs bind as "panfrost" (Midgard, Bifrost
/// and Valhall JM) or "panthor" (Valhall and 5th-generation CSF).
const GPU_DRIVERS: &[&str] = &["adreno", "panfrost", "panthor"];
/// Those among them that ignore fence deadlines.
const WITHOUT_DEADLINES: &[&str] = &["panthor"];
/// За сколько микросекунд до срока msm поднимает частоту; 0 — не поднимает.
/// Параметр появился в ядре планшета вместе с исправлением этих сроков. Без
/// него msm перестаёт их замечать после 256 кадров, когда номер кадра
/// переходит через 2^32, и опоздавшему кадру частоту не поднимет никто.
const MSM_DEADLINE_LEAD: &str = "/sys/module/msm/parameters/deadline_lead_us";

/// The clock the GPU holds while the shell itself moves, under a finger or in
/// an animation. Input alone, such as scrolling an application, holds half.
const SHELL_MOTION_CLOCK: Clock = Clock::Half;

/// A minimum frequency on a GPU whose driver honors fence deadlines; without
/// them every floor is the highest operating point.
#[derive(Clone, Copy)]
#[allow(dead_code, reason = "SHELL_MOTION_CLOCK names one of them")]
enum Clock {
    /// The lowest operating point of at least half the highest.
    Half,
    /// The highest operating point.
    Top,
}

/// Why the GPU has a floor.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Level {
    /// The user interacts with something, such as an application.
    Input,
    /// The shell itself moves.
    Shell,
}

/// A devfreq device's frequency attributes. A write to `min_freq` replaces
/// the minimum this attribute requests (0 withdraws it); a read returns the
/// device's effective minimum, which driver boosts can raise and `max_freq`
/// can lower.
pub(super) trait DevfreqAccess {
    fn read_min_hz(&self) -> Option<u64>;
    fn read_max_hz(&self) -> Option<u64>;
    fn write_min_hz(&self, hz: u64) -> io::Result<()>;
}

pub(super) struct SysfsDevfreq {
    min_freq: File,
    /// `None` when it cannot be read; the floor then ignores caps.
    max_freq: Option<File>,
}

impl DevfreqAccess for SysfsDevfreq {
    fn read_min_hz(&self) -> Option<u64> {
        read_hz(&self.min_freq)
    }

    fn read_max_hz(&self) -> Option<u64> {
        self.max_freq.as_ref().and_then(read_hz)
    }

    fn write_min_hz(&self, hz: u64) -> io::Result<()> {
        let value = hz.to_string();
        let written = self.min_freq.write_at(value.as_bytes(), 0)?;
        if written == value.len() {
            Ok(())
        } else {
            Err(io::ErrorKind::WriteZero.into())
        }
    }
}

pub(super) struct GpuFloor<D: DevfreqAccess = SysfsDevfreq> {
    device: PathBuf,
    devfreq: D,
    /// The minimum frequency held for [`Level::Input`].
    input: u64,
    /// The minimum frequency held for [`Level::Shell`].
    shell: u64,
    /// The highest operating point, used to detect external frequency caps.
    top: u64,
    state: State,
    /// Whether the last interaction found the GPU capped, to log changes only.
    capped: bool,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum State {
    /// No minimum from Denial.
    Withdrawn,
    /// The minimum is this frequency until the level changes or the
    /// interaction ends.
    Raised(u64),
    /// This interaction raises nothing: the GPU is capped.
    Declined,
}

impl GpuFloor {
    /// Finds the first GPU devfreq device Denial may raise. Returns `None`
    /// without a log line when the system has no such GPU at all.
    pub(super) fn discover() -> Option<Self> {
        Self::discover_in(Path::new(DEVFREQ), Path::new(MSM_DEADLINE_LEAD))
    }

    fn discover_in(devfreq: &Path, msm_deadline_lead: &Path) -> Option<Self> {
        let mut entries = fs::read_dir(devfreq)
            .ok()?
            .flatten()
            .map(|entry| entry.path())
            .collect::<Vec<_>>();
        entries.sort();
        for device in entries {
            let driver = fs::read_link(device.join("device/driver")).ok();
            let Some(driver) = driver.as_deref().and_then(Path::file_name) else {
                continue;
            };
            if !GPU_DRIVERS.iter().any(|known| driver == *known) {
                continue;
            }
            let path = device.join("min_freq");
            let min_freq = match OpenOptions::new().read(true).write(true).open(&path) {
                Ok(file) => file,
                Err(error) => {
                    tracing::info!(
                        %error,
                        device = %device.display(),
                        "GPU interaction floor unavailable: the platform does not let Denial raise this GPU"
                    );
                    continue;
                }
            };
            let Ok(frequencies) = fs::read_to_string(device.join("available_frequencies")) else {
                continue;
            };
            let deadlines = if driver == "adreno" {
                match fs::read_to_string(msm_deadline_lead) {
                    Ok(lead) => lead.trim() != "0",
                    Err(error) if error.kind() == io::ErrorKind::NotFound => false,
                    Err(error) => {
                        tracing::warn!(%error, "could not read whether msm keeps fence deadlines");
                        false
                    }
                }
            } else {
                !WITHOUT_DEADLINES.iter().any(|known| driver == *known)
            };
            let max_freq = File::open(device.join("max_freq")).ok();
            let devfreq = SysfsDevfreq { min_freq, max_freq };
            if let Some(floor) = Self::new(device, devfreq, &frequencies, deadlines) {
                return Some(floor);
            }
        }
        None
    }
}

impl<D: DevfreqAccess> GpuFloor<D> {
    /// Takes over the device's minimum and withdraws any floor left behind
    /// when an earlier Denial exited. `deadlines`: the driver honors fence
    /// deadlines.
    fn new(device: PathBuf, devfreq: D, frequencies: &str, deadlines: bool) -> Option<Self> {
        let (half, top) = half_and_highest(frequencies)?;
        let hz = |clock| match clock {
            Clock::Half if deadlines => half,
            Clock::Half | Clock::Top => top,
        };
        let floor = Self {
            device,
            devfreq,
            input: hz(Clock::Half),
            shell: hz(SHELL_MOTION_CLOCK),
            top,
            state: State::Withdrawn,
            capped: false,
        };
        if let Err(error) = floor.devfreq.write_min_hz(0) {
            tracing::info!(
                %error,
                device = %floor.device.display(),
                "GPU interaction floor unavailable: could not withdraw the GPU minimum frequency"
            );
            return None;
        }
        tracing::info!(
            device = %floor.device.display(),
            input_hz = floor.input,
            shell_hz = floor.shell,
            highest_hz = floor.top,
            minimum_hz = floor.current(),
            "GPU interaction floor active"
        );
        Some(floor)
    }

    /// Holds the minimum frequency of `level`. A GPU capped below its highest
    /// operating point is left alone until the interaction ends. On an
    /// uncapped GPU, the floor is written even when `min_freq` already reads
    /// that high: the reading may be the driver's short boost
    /// (`msm_devfreq_boost`), which lapses after 50 ms.
    pub(super) fn raise(&mut self, level: Level) {
        let hz = match level {
            Level::Input => self.input,
            Level::Shell => self.shell,
        };
        if self.state == State::Declined || self.state == State::Raised(hz) {
            return;
        }
        let cap = self.devfreq.read_max_hz();
        let capped = cap.is_some_and(|cap| cap < self.top);
        if capped != self.capped {
            self.capped = capped;
            if capped {
                tracing::info!(
                    maximum_hz = cap,
                    highest_hz = self.top,
                    "GPU interaction floor paused: the GPU is capped below its highest operating point"
                );
            } else {
                tracing::info!("GPU interaction floor resumed: the GPU cap is lifted");
            }
        }
        if capped {
            self.lower();
            self.state = State::Declined;
            return;
        }
        match self.devfreq.write_min_hz(hz) {
            Ok(()) => self.state = State::Raised(hz),
            Err(error) => tracing::debug!(%error, "could not raise the GPU interaction floor"),
        }
    }

    /// Ends the interaction, withdrawing the minimum that [`Self::raise`]
    /// set.
    pub(super) fn lower(&mut self) {
        if let State::Raised(_) = std::mem::replace(&mut self.state, State::Withdrawn) {
            self.withdraw();
        }
    }

    /// Leaves the GPU without a minimum from Denial: devfreq reads 0 as none.
    fn withdraw(&self) {
        if let Err(error) = self.devfreq.write_min_hz(0) {
            tracing::warn!(%error, "could not withdraw the GPU minimum frequency");
        }
    }

    fn current(&self) -> Option<u64> {
        self.devfreq.read_min_hz()
    }
}

impl<D: DevfreqAccess> Drop for GpuFloor<D> {
    fn drop(&mut self) {
        self.lower();
    }
}

/// Reads a devfreq frequency attribute from the start, without reopening it.
fn read_hz(file: &File) -> Option<u64> {
    let mut buffer = [0u8; 32];
    let length = file.read_at(&mut buffer, 0).ok()?;
    std::str::from_utf8(&buffer[..length])
        .ok()?
        .trim()
        .parse()
        .ok()
}

/// The lowest operating point of at least half the highest, and the highest.
fn half_and_highest(list: &str) -> Option<(u64, u64)> {
    let rates = || {
        list.split_whitespace()
            .filter_map(|value| value.parse::<u64>().ok())
    };
    let top = rates().max()?;
    let half = rates().filter(|rate| *rate >= top.div_ceil(2)).min()?;
    Some((half, top))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::{Cell, RefCell};
    use std::os::unix::fs::symlink;
    use std::sync::atomic::{AtomicUsize, Ordering};

    /// The Adreno 830 of the OnePlus Pad 3 (SM8750).
    const FREQUENCIES: &str = "1100000000 967000000 900000000 832000000 734000000 660000000 \
                               607000000 525000000 443000000 389000000 342000000 222000000 \
                               160000000\n";
    const LOWEST: u64 = 160_000_000;
    /// The lowest operating point of at least half the highest.
    const HALF: u64 = 607_000_000;
    const HIGHEST: u64 = 1_100_000_000;

    /// A GPU devfreq device as msm and devfreq keep it. PM QoS holds every
    /// minimum request in kHz; `min_freq` shows the highest of them, at
    /// least the lowest operating point and at most the current maximum
    /// (`devfreq_get_freq_range`). A write replaces only the request that
    /// `min_freq` owns (`min_freq_store`, rounded down to kHz); 0 withdraws it.
    struct Devfreq {
        maximum_khz: Cell<u64>,
        user_khz: Cell<u64>,
        /// msm's boost request (`msm_devfreq_boost`), 0 when none is active.
        boost_khz: Cell<u64>,
        writes: RefCell<Vec<u64>>,
    }

    impl Devfreq {
        fn new() -> Self {
            Self {
                maximum_khz: Cell::new(HIGHEST / 1000),
                user_khz: Cell::new(0),
                boost_khz: Cell::new(0),
                writes: RefCell::new(Vec::new()),
            }
        }

        /// The driver's boost: twice the frequency it runs at.
        fn boost(&self, running_hz: u64) {
            self.boost_khz.set(running_hz * 2 / 1000);
        }

        fn boost_lapses(&self) {
            self.boost_khz.set(0);
        }

        fn user_hz(&self) -> u64 {
            self.user_khz.get() * 1000
        }
    }

    impl DevfreqAccess for &Devfreq {
        fn read_min_hz(&self) -> Option<u64> {
            let requested = self.user_khz.get().max(self.boost_khz.get()) * 1000;
            let maximum = self.maximum_khz.get() * 1000;
            Some(requested.max(LOWEST).min(maximum))
        }

        fn read_max_hz(&self) -> Option<u64> {
            Some(self.maximum_khz.get() * 1000)
        }

        fn write_min_hz(&self, hz: u64) -> io::Result<()> {
            self.writes.borrow_mut().push(hz);
            self.user_khz.set(hz / 1000);
            Ok(())
        }
    }

    fn mock_floor(devfreq: &Devfreq) -> GpuFloor<&Devfreq> {
        GpuFloor::new(
            PathBuf::from("/sys/class/devfreq/3d00000.gpu"),
            devfreq,
            FREQUENCIES,
            true,
        )
        .unwrap()
    }

    #[test]
    fn finds_half_and_the_highest_operating_point() {
        assert_eq!(half_and_highest(FREQUENCIES), Some((HALF, HIGHEST)));
        let unordered = "259000000 645000000 515000000 900000000 1150000000 975000000\n";
        assert_eq!(
            half_and_highest(unordered),
            Some((645_000_000, 1_150_000_000))
        );
        assert_eq!(half_and_highest("400\n"), Some((400, 400)));
        assert_eq!(half_and_highest(" \n"), None);
    }

    /// The tablet's minimum stuck at 684 MHz: a touch arrived while msm
    /// boosted the GPU from 342 MHz, and the boost was read back as the
    /// minimum to restore. Withdrawing with 0 lets the GPU return to idle.
    #[test]
    fn touches_during_driver_boosts_withdraw_to_zero() {
        let devfreq = Devfreq::new();
        let mut floor = mock_floor(&devfreq);
        assert_eq!(devfreq.user_hz(), 0);
        for running in [342_000_000, 734_000_000, 222_000_000, 660_000_000] {
            devfreq.boost(running);
            floor.raise(Level::Input);
            assert_eq!(devfreq.user_hz(), HALF);
            floor.lower();
            assert_eq!(devfreq.user_hz(), 0, "after a touch at {running} Hz");
            devfreq.boost_lapses();
            assert_eq!((&devfreq).read_min_hz(), Some(LOWEST));
        }
        assert_eq!(
            *devfreq.writes.borrow(),
            [0, HALF, 0, HALF, 0, HALF, 0, HALF, 0]
        );
    }

    /// A boost from 550 MHz or more reads as the highest operating point.
    /// The floor must still be requested, or it ends with the boost, 50 ms
    /// into the touch.
    #[test]
    fn raises_while_a_driver_boost_reads_as_the_highest_point() {
        let devfreq = Devfreq::new();
        let mut floor = mock_floor(&devfreq);
        devfreq.boost(607_000_000);
        assert_eq!((&devfreq).read_min_hz(), Some(HIGHEST));
        floor.raise(Level::Input);
        devfreq.boost_lapses();
        assert_eq!((&devfreq).read_min_hz(), Some(HALF));
        floor.lower();
        assert_eq!((&devfreq).read_min_hz(), Some(LOWEST));
    }

    /// A thermal or power-saver cap pauses the interaction floor so the GPU
    /// stays governed across its allowed range rather than pinned at the cap.
    #[test]
    fn a_thermal_limit_pauses_the_floor_until_the_cap_lifts() {
        let devfreq = Devfreq::new();
        let mut floor = mock_floor(&devfreq);
        devfreq.maximum_khz.set(734_000);
        floor.raise(Level::Input);
        assert_eq!(floor.state, State::Declined);
        assert_eq!(devfreq.user_hz(), 0);
        floor.lower();
        devfreq.maximum_khz.set(HIGHEST / 1000);
        floor.raise(Level::Input);
        assert_eq!(floor.state, State::Raised(HALF));
        assert_eq!(devfreq.user_hz(), HALF);
        floor.lower();
        assert_eq!(devfreq.user_hz(), 0);
    }

    /// A swipe that scrolls an application, then drags the shade, then ends
    /// with the shell's own animation: each level holds its own minimum, and
    /// the GPU rests without one.
    #[test]
    fn the_shell_level_replaces_the_input_level_and_both_withdraw() {
        let devfreq = Devfreq::new();
        let mut floor = mock_floor(&devfreq);
        floor.shell = HIGHEST;
        floor.raise(Level::Input);
        assert_eq!(devfreq.user_hz(), HALF);
        floor.raise(Level::Shell);
        floor.raise(Level::Shell);
        assert_eq!(devfreq.user_hz(), HIGHEST);
        floor.raise(Level::Input);
        assert_eq!(devfreq.user_hz(), HALF);
        // A cap that arrives between levels leaves no floor behind.
        devfreq.maximum_khz.set(734_000);
        floor.raise(Level::Shell);
        assert_eq!(devfreq.user_hz(), 0);
        floor.lower();
        assert_eq!(*devfreq.writes.borrow(), [0, HALF, HIGHEST, HALF, 0]);
    }

    /// Nothing raises the clock of a late frame on such a GPU.
    #[test]
    fn a_gpu_without_fence_deadlines_holds_its_highest_point() {
        let devfreq = Devfreq::new();
        let device = PathBuf::from("/sys/class/devfreq/fb000000.gpu");
        let mut floor = GpuFloor::new(device, &devfreq, FREQUENCIES, false).unwrap();
        floor.raise(Level::Input);
        assert_eq!(devfreq.user_hz(), HIGHEST);
        floor.raise(Level::Shell);
        assert_eq!(devfreq.user_hz(), HIGHEST);
    }

    #[test]
    fn start_undoes_a_floor_left_behind_and_drop_lowers() {
        let devfreq = Devfreq::new();
        // An earlier Denial exited with its floor raised, or with a boost
        // kept as its minimum; msm is boosting as well.
        devfreq.user_khz.set(684_000);
        devfreq.boost(734_000_000);
        let mut floor = mock_floor(&devfreq);
        assert_eq!(devfreq.user_hz(), 0);
        floor.raise(Level::Input);
        floor.raise(Level::Input);
        assert_eq!(
            devfreq.writes.borrow().len(),
            2,
            "a raised floor is not rewritten"
        );
        drop(floor);
        assert_eq!(devfreq.user_hz(), 0);
        assert_eq!(*devfreq.writes.borrow(), [0, HALF, 0]);
    }

    #[test]
    fn lowering_without_a_raise_writes_nothing() {
        let devfreq = Devfreq::new();
        let mut floor = mock_floor(&devfreq);
        floor.lower();
        drop(floor);
        assert_eq!(*devfreq.writes.borrow(), [0]);
    }

    static NEXT_FIXTURE: AtomicUsize = AtomicUsize::new(0);

    /// A `/sys/class/devfreq` with a storage controller and an Adreno GPU.
    struct SysfsFixture(PathBuf);

    impl SysfsFixture {
        fn new() -> Self {
            let sequence = NEXT_FIXTURE.fetch_add(1, Ordering::Relaxed);
            let root = std::env::temp_dir().join(format!(
                "denial-gpu-floor-{}-{sequence}",
                std::process::id()
            ));
            for directory in [
                "devfreq",
                "devices",
                "drivers/adreno",
                "drivers/ufshcd-qcom",
            ] {
                fs::create_dir_all(root.join(directory)).unwrap();
            }
            let sysfs = Self(root);
            fs::write(sysfs.deadline_lead(), "1000\n").unwrap();
            sysfs
        }

        /// The msm module's parameter in a kernel whose deadlines work.
        fn deadline_lead(&self) -> PathBuf {
            self.0.join("deadline_lead_us")
        }

        fn discover(&self) -> Option<GpuFloor> {
            GpuFloor::discover_in(&self.0.join("devfreq"), &self.deadline_lead())
        }

        fn device(&self, name: &str, driver: &str, minimum: &str) -> PathBuf {
            let device = self.0.join("devices").join(name);
            fs::create_dir(&device).unwrap();
            symlink(self.0.join("drivers").join(driver), device.join("driver")).unwrap();
            let node = self.0.join("devfreq").join(name);
            fs::create_dir(&node).unwrap();
            symlink(&device, node.join("device")).unwrap();
            fs::write(node.join("min_freq"), minimum).unwrap();
            fs::write(node.join("available_frequencies"), FREQUENCIES).unwrap();
            node
        }
    }

    impl Drop for SysfsFixture {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn discovers_the_adreno_device_and_withdraws_its_floor() {
        let sysfs = SysfsFixture::new();
        // Sorted first, but not a GPU: left alone.
        let storage = sysfs.device("1d84000.ufshc", "ufshcd-qcom", "300000000\n");
        let gpu = sysfs.device("3d00000.gpu", "adreno", "684000000\n");
        let mut floor = sysfs.discover().unwrap();
        assert_eq!(floor.device, gpu);
        assert_eq!((floor.input, floor.top), (HALF, HIGHEST));
        assert!(fs::read_to_string(gpu.join("min_freq"))
            .unwrap()
            .starts_with('0'));
        assert_eq!(
            fs::read_to_string(storage.join("min_freq")).unwrap(),
            "300000000\n"
        );
        floor.raise(Level::Input);
        assert_eq!(floor.current(), Some(HALF));
    }

    /// The tablet with the kernel it had before the deadlines were fixed, and
    /// with the fixed one switched off: half the clock would have to do for
    /// every frame.
    #[test]
    fn an_adreno_whose_deadlines_do_not_work_holds_its_highest_point() {
        for lead in [None, Some("0\n")] {
            let sysfs = SysfsFixture::new();
            sysfs.device("3d00000.gpu", "adreno", "160000000\n");
            fs::remove_file(sysfs.deadline_lead()).unwrap();
            if let Some(lead) = lead {
                fs::write(sysfs.deadline_lead(), lead).unwrap();
            }
            let floor = sysfs.discover().unwrap();
            assert_eq!((floor.input, floor.shell), (HIGHEST, HIGHEST), "{lead:?}");
        }
    }

    #[test]
    fn discovery_skips_a_gpu_without_operating_points() {
        let sysfs = SysfsFixture::new();
        let gpu = sysfs.device("3d00000.gpu", "adreno", "684000000\n");
        fs::write(gpu.join("available_frequencies"), "\n").unwrap();
        assert!(sysfs.discover().is_none());
        assert_eq!(
            fs::read_to_string(gpu.join("min_freq")).unwrap(),
            "684000000\n"
        );
    }

    /// A floor over plain files standing in for devfreq's `min_freq` and
    /// `max_freq`.
    fn file_floor(name: &str, min_hz: u64, max_hz: u64) -> (GpuFloor, PathBuf) {
        let device =
            std::env::temp_dir().join(format!("denial-gpu-floor-{name}-{}", std::process::id()));
        fs::create_dir_all(&device).unwrap();
        fs::write(device.join("min_freq"), format!("{min_hz:<10}\n")).unwrap();
        fs::write(device.join("max_freq"), format!("{max_hz}\n")).unwrap();
        let min_freq = OpenOptions::new()
            .read(true)
            .write(true)
            .open(device.join("min_freq"))
            .unwrap();
        let max_freq = File::open(device.join("max_freq")).ok();
        let floor = GpuFloor {
            device: device.clone(),
            devfreq: SysfsDevfreq { min_freq, max_freq },
            input: 646_000_000,
            shell: 1_200_000_000,
            top: 1_200_000_000,
            state: State::Withdrawn,
            capped: false,
        };
        (floor, device)
    }

    #[test]
    fn follows_the_level_and_withdraws_it() {
        let (mut floor, device) = file_floor("uncapped", 160_000_000, 1_200_000_000);
        // Files keep the tail of a longer value that sysfs replaces whole.
        let minimum = |floor: &GpuFloor| floor.current().unwrap() / 1_000_000;
        floor.raise(Level::Shell);
        assert_eq!(minimum(&floor), 1_200);
        assert_eq!(floor.state, State::Raised(1_200_000_000));
        floor.lower();
        assert_eq!(floor.state, State::Withdrawn);
        fs::write(device.join("min_freq"), "160000000\n").unwrap();
        floor.raise(Level::Input);
        assert_eq!(minimum(&floor), 646);
        floor.raise(Level::Shell);
        assert_eq!(minimum(&floor), 1_200);
        drop(floor);
        fs::remove_dir_all(device).unwrap();
    }

    #[test]
    fn leaves_a_capped_gpu_alone_until_the_interaction_ends() {
        let (mut floor, device) = file_floor("capped", 160_000_000, 646_000_000);
        floor.raise(Level::Input);
        assert_eq!(floor.state, State::Declined);
        assert_eq!(floor.current(), Some(160_000_000));
        // The cap lifts mid-interaction: the next interaction raises.
        fs::write(device.join("max_freq"), "1200000000\n").unwrap();
        floor.raise(Level::Input);
        assert_eq!(floor.current(), Some(160_000_000));
        floor.lower();
        floor.raise(Level::Input);
        assert_eq!(floor.state, State::Raised(646_000_000));
        assert_eq!(floor.current(), Some(646_000_000));
        drop(floor);
        fs::remove_dir_all(device).unwrap();
    }
}
