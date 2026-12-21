//! Compositor-owned inactivity policy for locking, display power, and suspend.
//!
//! Flutter publishes one bounded, versioned configuration packet. Physical
//! input, visible Wayland idle inhibitors and logind's block inhibitors remain
//! native concerns, so the policy keeps working while the shell is busy,
//! restarting, or all outputs are powered down.
//!
//! A logind block inhibitor on `idle` holds the session out of idle as a
//! visible Wayland inhibitor does: the caller passes either as `inhibited`.
//! One on `sleep` holds only automatic suspend off: the screen still goes
//! dark and the session still locks ([`IdlePolicy::set_sleep_inhibited`]).
//!
//! Stay awake (`power.stayAwake`) keeps the screen on and the session
//! unlocked ([`IdlePolicy::set_stay_awake`]): nothing happens on inactivity,
//! and the power button does not turn a lit screen off.
//!
//! The system suspends as a phone sleeps: the suspend timeout counts from
//! the moment the screen went dark, whatever turned it off (the display
//! timeout, the power button, the shell's Screen off, the cover, a client),
//! and any input restarts it. The policy sees the screen dark when every
//! output it is given is off.
//!
//! While a media player plays (MPRIS, as the shell reports it), the system
//! does not suspend by itself: a video or music goes on under a dark screen,
//! and the suspend timeout counts from the end of playback. The power button
//! and the cover still put it to sleep ([`IdlePolicy::set_media_playing`]).
//!
//! On line power the system may refuse to sleep every time it is asked: a
//! kernel can keep it awake while a charger charges it. A suspend that did
//! not sleep there is not asked for again until input or the end of line
//! power ([`IdlePolicy::note_resume`]).
//!
//! Система проснулась сама (будильник Android, таймер), экран остался тёмным
//! и ввода не было: никто пробуждения не видел, и сон снова наступает через
//! короткую паузу от выхода из сна, а не через полный срок. Ввод, зажжённый
//! экран и всё, что начинает срок заново, возвращают полный срок. Экран,
//! горевший до сна, после настоящего сна сам не зажигается
//! ([`IdlePolicy::restore_after_resume`]).

use std::collections::BTreeSet;
use std::error::Error;
use std::ffi::CStr;
use std::fmt;
use std::time::{Duration, Instant};

use denial_core::topology::OutputId;

pub const CHANNEL: &CStr = c"denial/idle_policy";
pub const DISPLAY_POWER_CHANNEL: &CStr = c"denial/display_power";
/// From the shell: one byte, 1 while a media player plays, else 0.
pub const MEDIA_PLAYBACK_CHANNEL: &CStr = c"denial/media_playback";

const LEGACY_PACKET_BYTES: usize = size_of::<u64>();
const PACKET_BYTES: usize = 32;
const LEGACY_CONFIGURATION_PACKET_VERSION: u8 = 1;
const SUSPEND_MODE_CONFIGURATION_PACKET_VERSION: u8 = 2;
const POWER_BUTTON_CONFIGURATION_PACKET_VERSION: u8 = 3;
const SCREEN_OFF_LOCK_PACKET_VERSION: u8 = 4;
/// Version 4 with the long press in the high nibble of the power button byte.
const LONG_PRESS_PACKET_VERSION: u8 = 5;
/// Version 5 with the idle sleep in the high nibble of the suspend mode byte.
const PACKET_VERSION: u8 = 6;
const LOCK_ENABLED: u8 = 1 << 0;
const DPMS_ENABLED: u8 = 1 << 1;
const SUSPEND_ENABLED: u8 = 1 << 2;
const SCREEN_OFF_LOCK_ENABLED: u8 = 1 << 3;
const ENABLED_MASK: u8 = LOCK_ENABLED | DPMS_ENABLED | SUSPEND_ENABLED;
const DISPLAY_POWER_OFF: u8 = 1;
const DISPLAY_POWER_ON: u8 = 2;
/// From deniald to the shell on the display power channel: the power button
/// was held, so the shell opens its power menu.
pub const DISPLAY_POWER_MENU: u8 = 3;
/// From deniald to the shell on the display power channel: the session is
/// ending, so the shell covers every output while the apps quit.
pub const DISPLAY_POWER_SESSION_ENDING: u8 = 4;
/// How long the power button is held before it counts as a long press.
const LONG_PRESS: Duration = Duration::from_millis(500);
const MAX_TIMEOUT: Duration = Duration::from_secs(7 * 24 * 60 * 60);
const LOCK_AFTER_DPMS_DELAY: Duration = Duration::from_secs(5);
/// Сколько система бодрствует после пробуждения, которого никто не видел
/// (будильник, таймер), прежде чем снова попросить сон. Wi‑Fi после выхода из
/// сна подключается примерно через 8 с, ещё несколько секунд — сети и
/// пуш-клиентам, чтобы доставить ожидающие сообщения.
const UNATTENDED_WAKE_SUSPEND: Duration = Duration::from_secs(15);

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct IdlePowerRequest {
    pub output: OutputId,
    pub powered: bool,
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct IdlePolicyConfiguration {
    pub lock_timeout: Option<Duration>,
    pub dpms_timeout: Option<Duration>,
    /// How long after the screen went dark the system suspends, whatever
    /// turned it off: the display timeout, the power button, the shell's
    /// Screen off, the cover. Independent of the other two timeouts.
    pub suspend_timeout: Option<Duration>,
    pub suspend_mode: SuspendMode,
    /// What `suspend_timeout` puts the system into.
    pub idle_sleep: IdleSleep,
    pub power_button_action: PowerButtonAction,
    /// What holding the power button does on the desktop. The mobile shell
    /// always opens its power menu.
    pub power_button_long_press: PowerButtonLongPress,
    /// How long a session stays unlocked once its screen goes dark, by the
    /// power button or by the idle timeout. None locks at once on the power
    /// button, unless idle locking is off too, and leaves idle locking to
    /// `lock_timeout`.
    pub lock_after_screen_off: Option<Duration>,
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
#[repr(u8)]
pub enum PowerButtonAction {
    #[default]
    Dpms = 0,
    Suspend = 1,
    Hibernate = 2,
    PowerOff = 3,
    /// Only the idle sleep asks for this; the power button never sends it.
    SuspendThenHibernate = 4,
}

impl PowerButtonAction {
    fn decode(value: u8) -> Option<Self> {
        match value {
            0 => Some(Self::Dpms),
            1 => Some(Self::Suspend),
            2 => Some(Self::Hibernate),
            3 => Some(Self::PowerOff),
            _ => None,
        }
    }

    pub fn logind_method(self) -> Option<&'static str> {
        match self {
            Self::Dpms => None,
            Self::Suspend => Some("Suspend"),
            Self::Hibernate => Some("Hibernate"),
            Self::PowerOff => Some("PowerOff"),
            Self::SuspendThenHibernate => Some("SuspendThenHibernate"),
        }
    }
}

/// What the system does once it has been idle for `suspend_timeout`.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
#[repr(u8)]
pub enum IdleSleep {
    #[default]
    Suspend = 0,
    Hibernate = 1,
    /// logind suspends, then hibernates after its own delay.
    SuspendThenHibernate = 2,
}

impl IdleSleep {
    fn decode(value: u8) -> Option<Self> {
        match value {
            0 => Some(Self::Suspend),
            1 => Some(Self::Hibernate),
            2 => Some(Self::SuspendThenHibernate),
            _ => None,
        }
    }

    pub fn power_action(self) -> PowerButtonAction {
        match self {
            Self::Suspend => PowerButtonAction::Suspend,
            Self::Hibernate => PowerButtonAction::Hibernate,
            Self::SuspendThenHibernate => PowerButtonAction::SuspendThenHibernate,
        }
    }
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
#[repr(u8)]
pub enum PowerButtonLongPress {
    #[default]
    Nothing = 0,
    PowerMenu = 1,
    Suspend = 2,
    Hibernate = 3,
    PowerOff = 4,
}

impl PowerButtonLongPress {
    fn decode(value: u8) -> Option<Self> {
        match value {
            0 => Some(Self::Nothing),
            1 => Some(Self::PowerMenu),
            2 => Some(Self::Suspend),
            3 => Some(Self::Hibernate),
            4 => Some(Self::PowerOff),
            _ => None,
        }
    }

    /// The system action this long press asks logind for, if any.
    pub fn system_action(self) -> Option<PowerButtonAction> {
        match self {
            Self::Nothing | Self::PowerMenu => None,
            Self::Suspend => Some(PowerButtonAction::Suspend),
            Self::Hibernate => Some(PowerButtonAction::Hibernate),
            Self::PowerOff => Some(PowerButtonAction::PowerOff),
        }
    }
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
#[repr(u8)]
pub enum SuspendMode {
    #[default]
    SystemDefault = 0,
    S2Idle = 1,
    Shallow = 2,
    Deep = 3,
}

impl SuspendMode {
    fn decode(value: u8) -> Option<Self> {
        match value {
            0 => Some(Self::SystemDefault),
            1 => Some(Self::S2Idle),
            2 => Some(Self::Shallow),
            3 => Some(Self::Deep),
            _ => None,
        }
    }

    pub fn kernel_value(self) -> Option<&'static str> {
        match self {
            Self::SystemDefault => None,
            Self::S2Idle => Some("s2idle"),
            Self::Shallow => Some("shallow"),
            Self::Deep => Some("deep"),
        }
    }
}

#[derive(Debug, Default, Eq, PartialEq)]
pub struct IdlePolicyActions {
    pub power_requests: Vec<IdlePowerRequest>,
    pub lock: bool,
    pub suspend: bool,
    /// The suspend timeout passed while a sleep inhibitor holds suspend off.
    /// Reported once per idle interval.
    pub suspend_withheld: bool,
    /// Automatic suspend waited after the system did not sleep on line
    /// power, and input, a new policy or the end of line power ended the
    /// wait. Reported once.
    pub suspend_rearmed: bool,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum IdlePolicyPacketError {
    InvalidSize(usize),
    UnsupportedVersion(u8),
    InvalidFlags(u8),
    InvalidSuspendMode(u8),
    InvalidIdleSleep(u8),
    InvalidPowerButtonAction(u8),
    InvalidPowerButtonLongPress(u8),
    NonZeroReservedBytes,
    ZeroTimeout(&'static str),
    TimeoutTooLarge {
        action: &'static str,
        milliseconds: u64,
    },
}

impl fmt::Display for IdlePolicyPacketError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidSize(size) => write!(
                formatter,
                "idle policy packet has {size} bytes; expected {LEGACY_PACKET_BYTES} or {PACKET_BYTES}"
            ),
            Self::UnsupportedVersion(version) => {
                write!(
                    formatter,
                    "unsupported idle policy packet version {version}"
                )
            }
            Self::InvalidFlags(flags) => {
                write!(
                    formatter,
                    "idle policy packet has invalid flags {flags:#04x}"
                )
            }
            Self::InvalidSuspendMode(mode) => {
                write!(
                    formatter,
                    "idle policy packet has invalid suspend mode {mode}"
                )
            }
            Self::InvalidIdleSleep(sleep) => {
                write!(
                    formatter,
                    "idle policy packet has invalid idle sleep {sleep}"
                )
            }
            Self::InvalidPowerButtonAction(action) => {
                write!(
                    formatter,
                    "idle policy packet has invalid power button action {action}"
                )
            }
            Self::InvalidPowerButtonLongPress(action) => {
                write!(
                    formatter,
                    "idle policy packet has invalid power button long press {action}"
                )
            }
            Self::NonZeroReservedBytes => {
                formatter.write_str("idle policy packet reserved bytes must be zero")
            }
            Self::ZeroTimeout(action) => {
                write!(formatter, "idle {action} timeout must be greater than zero")
            }
            Self::TimeoutTooLarge {
                action,
                milliseconds,
            } => write!(
                formatter,
                "idle {action} timeout {milliseconds} ms exceeds the seven-day limit"
            ),
        }
    }
}

impl Error for IdlePolicyPacketError {}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum DisplayPowerPacketError {
    InvalidPacket,
}

impl fmt::Display for DisplayPowerPacketError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("display power packet must contain a one-byte DPMS command")
    }
}

impl Error for DisplayPowerPacketError {}

/// What the shell asks of the displays.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum DisplayPowerRequest {
    /// The screen goes dark as the power button turns it off.
    Off,
    /// The dark displays light up, as an input would light them: a
    /// notification arrived.
    On,
}

/// Whether a media player plays, from the shell's one-byte packet.
pub fn decode_media_playback(packet: &[u8]) -> Option<bool> {
    match packet {
        [0] => Some(false),
        [1] => Some(true),
        _ => None,
    }
}

pub fn decode_display_power(packet: &[u8]) -> Result<DisplayPowerRequest, DisplayPowerPacketError> {
    match packet {
        [DISPLAY_POWER_OFF] => Ok(DisplayPowerRequest::Off),
        [DISPLAY_POWER_ON] => Ok(DisplayPowerRequest::On),
        _ => Err(DisplayPowerPacketError::InvalidPacket),
    }
}

pub fn decode_configuration(
    packet: &[u8],
) -> Result<IdlePolicyConfiguration, IdlePolicyPacketError> {
    if packet.len() == LEGACY_PACKET_BYTES {
        let milliseconds = u64::from_le_bytes(
            packet
                .try_into()
                .expect("legacy idle policy packet size was checked"),
        );
        return Ok(IdlePolicyConfiguration {
            dpms_timeout: (milliseconds != 0)
                .then(|| decode_timeout("display power-off", milliseconds))
                .transpose()?,
            ..IdlePolicyConfiguration::default()
        });
    }
    if packet.len() != PACKET_BYTES {
        return Err(IdlePolicyPacketError::InvalidSize(packet.len()));
    }
    let mut lock_after_screen_off = None;
    let mut enabled_mask = ENABLED_MASK;
    let mut power_button_long_press = PowerButtonLongPress::Nothing;
    let mut idle_sleep = IdleSleep::Suspend;
    let (suspend_mode, power_button_action) = match packet[0] {
        LEGACY_CONFIGURATION_PACKET_VERSION => {
            if packet[2..8].iter().any(|byte| *byte != 0) {
                return Err(IdlePolicyPacketError::NonZeroReservedBytes);
            }
            (SuspendMode::SystemDefault, PowerButtonAction::Dpms)
        }
        SUSPEND_MODE_CONFIGURATION_PACKET_VERSION => {
            if packet[3..8].iter().any(|byte| *byte != 0) {
                return Err(IdlePolicyPacketError::NonZeroReservedBytes);
            }
            (
                SuspendMode::decode(packet[2])
                    .ok_or(IdlePolicyPacketError::InvalidSuspendMode(packet[2]))?,
                PowerButtonAction::Dpms,
            )
        }
        POWER_BUTTON_CONFIGURATION_PACKET_VERSION => {
            if packet[4..8].iter().any(|byte| *byte != 0) {
                return Err(IdlePolicyPacketError::NonZeroReservedBytes);
            }
            (
                SuspendMode::decode(packet[2])
                    .ok_or(IdlePolicyPacketError::InvalidSuspendMode(packet[2]))?,
                PowerButtonAction::decode(packet[3])
                    .ok_or(IdlePolicyPacketError::InvalidPowerButtonAction(packet[3]))?,
            )
        }
        version @ (SCREEN_OFF_LOCK_PACKET_VERSION | LONG_PRESS_PACKET_VERSION | PACKET_VERSION) => {
            let mut button = packet[3];
            let mut mode = packet[2];
            if version == PACKET_VERSION {
                idle_sleep = IdleSleep::decode(mode >> 4)
                    .ok_or(IdlePolicyPacketError::InvalidIdleSleep(mode >> 4))?;
                mode &= 0x0f;
            }
            if version >= LONG_PRESS_PACKET_VERSION {
                power_button_long_press = PowerButtonLongPress::decode(button >> 4).ok_or(
                    IdlePolicyPacketError::InvalidPowerButtonLongPress(button >> 4),
                )?;
                button &= 0x0f;
            }
            enabled_mask |= SCREEN_OFF_LOCK_ENABLED;
            let milliseconds = u32::from_le_bytes(
                packet[4..8]
                    .try_into()
                    .expect("screen-off lock delay has a fixed packet width"),
            );
            if packet[1] & SCREEN_OFF_LOCK_ENABLED != 0 {
                lock_after_screen_off =
                    Some(decode_timeout("screen-off lock", u64::from(milliseconds))?);
            } else if milliseconds != 0 {
                return Err(IdlePolicyPacketError::NonZeroReservedBytes);
            }
            (
                SuspendMode::decode(mode).ok_or(IdlePolicyPacketError::InvalidSuspendMode(mode))?,
                PowerButtonAction::decode(button)
                    .ok_or(IdlePolicyPacketError::InvalidPowerButtonAction(button))?,
            )
        }
        version => return Err(IdlePolicyPacketError::UnsupportedVersion(version)),
    };
    let flags = packet[1];
    if flags & !enabled_mask != 0 {
        return Err(IdlePolicyPacketError::InvalidFlags(flags));
    }
    let lock_timeout = decode_packet_timeout("lock", &packet[8..16])?;
    let dpms_timeout = decode_packet_timeout("display power-off", &packet[16..24])?;
    // The suspend counts from the screen going dark, so it may be shorter
    // than the display or lock timeout.
    let suspend_timeout = decode_packet_timeout("suspend", &packet[24..32])?;

    Ok(IdlePolicyConfiguration {
        lock_timeout: (flags & LOCK_ENABLED != 0).then_some(lock_timeout),
        dpms_timeout: (flags & DPMS_ENABLED != 0).then_some(dpms_timeout),
        suspend_timeout: (flags & SUSPEND_ENABLED != 0).then_some(suspend_timeout),
        suspend_mode,
        idle_sleep,
        power_button_action,
        power_button_long_press,
        lock_after_screen_off,
    })
}

fn decode_packet_timeout(
    action: &'static str,
    bytes: &[u8],
) -> Result<Duration, IdlePolicyPacketError> {
    let milliseconds = u64::from_le_bytes(
        bytes
            .try_into()
            .expect("idle policy timeout has a fixed packet width"),
    );
    if milliseconds == 0 {
        return Err(IdlePolicyPacketError::ZeroTimeout(action));
    }
    decode_timeout(action, milliseconds)
}

fn decode_timeout(
    action: &'static str,
    milliseconds: u64,
) -> Result<Duration, IdlePolicyPacketError> {
    let timeout = Duration::from_millis(milliseconds);
    if timeout > MAX_TIMEOUT {
        return Err(IdlePolicyPacketError::TimeoutTooLarge {
            action,
            milliseconds,
        });
    }
    Ok(timeout)
}

/// Physical power keys are consumed before ordinary input-to-wake handling.
/// Releases and duplicate presses must never reverse the requested transition.
/// With `chords` (the mobile shell), Power and Volume Down together, in
/// either order, take a screenshot instead.
/// Maximum gap between two Volume Down presses to trigger T3 Code voice input.
const VOLUME_DOWN_DOUBLE_PRESS_WINDOW: Duration = Duration::from_millis(380);

#[derive(Default)]
pub struct PowerButton {
    held_devices: BTreeSet<String>,
    toggle_pending: bool,
    // Два нажатия в одном пакете после пробуждения не должны взаимно гасить
    // включение тёмного экрана.
    wake_press_seen: bool,
    volume_down_held: bool,
    /// Volume Down's press waits for Power, which may follow at once.
    volume_down_held_back: bool,
    /// Volume Down's press went to a screenshot, so its release does too.
    volume_down_taken: bool,
    screenshot_requested: bool,
    /// Timestamp of the previous standalone Volume Down press for double-press detection.
    last_volume_down_press: Option<Instant>,
    /// Double-press of Volume Down asked to toggle T3 Code voice input.
    t3_voice_toggle_requested: bool,
    /// When the press still held becomes a long press. It counts only while
    /// its toggle still waits for the release.
    long_press_at: Option<Instant>,
}

/// Where a Volume Down transition goes.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum VolumeDownRoute {
    /// To the seat, as usual.
    Deliver,
    /// Nowhere: it is part of a screenshot.
    Take,
    /// Nowhere yet: Power may follow. Deliver the press once
    /// `take_held_volume_down` says it still waits.
    HoldBack,
    /// A release while the press waited: deliver the press, then this.
    DeliverHeldPress,
}

impl PowerButton {
    pub fn note_key(&mut self, device: &str, pressed: bool, chords: bool, now: Instant) {
        if pressed {
            if self.held_devices.insert(device.to_owned()) {
                if chords && self.volume_down_held {
                    self.screenshot_requested = true;
                    // A press that still waits never reaches the seat.
                    self.volume_down_taken = std::mem::take(&mut self.volume_down_held_back);
                    self.long_press_at = None;
                } else {
                    self.toggle_pending = !self.toggle_pending;
                    self.wake_press_seen = true;
                    self.long_press_at = now.checked_add(LONG_PRESS);
                }
            }
        } else {
            self.held_devices.remove(device);
            if self.held_devices.is_empty() {
                self.long_press_at = None;
            }
        }
    }

    #[cfg(test)]
    pub fn note_volume_down(&mut self, pressed: bool, chords: bool) -> VolumeDownRoute {
        self.note_volume_down_with_double_press(pressed, chords, false, Instant::now())
    }

    pub fn note_volume_down_with_double_press(
        &mut self,
        pressed: bool,
        chords: bool,
        allow_double_press: bool,
        now: Instant,
    ) -> VolumeDownRoute {
        if !pressed {
            self.volume_down_held = false;
            if std::mem::take(&mut self.volume_down_taken) {
                return VolumeDownRoute::Take;
            }
            if std::mem::take(&mut self.volume_down_held_back) {
                return VolumeDownRoute::DeliverHeldPress;
            }
            return VolumeDownRoute::Deliver;
        }
        self.volume_down_held = true;
        if chords && !self.held_devices.is_empty() {
            // Power's toggle waits for its release; the chord cancels it.
            self.toggle_pending = false;
            self.wake_press_seen = false;
            self.long_press_at = None;
            self.last_volume_down_press = None;
            self.screenshot_requested = true;
            self.volume_down_taken = true;
            return VolumeDownRoute::Take;
        }
        if allow_double_press && self.held_devices.is_empty() {
            if let Some(prev) = self.last_volume_down_press
                && now.saturating_duration_since(prev) <= VOLUME_DOWN_DOUBLE_PRESS_WINDOW
            {
                self.last_volume_down_press = None;
                self.volume_down_held_back = false;
                self.volume_down_taken = true;
                self.t3_voice_toggle_requested = true;
                return VolumeDownRoute::Take;
            }
            self.last_volume_down_press = Some(now);
        } else {
            self.last_volume_down_press = None;
        }
        if !chords {
            return VolumeDownRoute::Deliver;
        }
        self.volume_down_held_back = true;
        VolumeDownRoute::HoldBack
    }

    /// Power did not follow: whether the held press still waits, now to be
    /// delivered.
    pub fn take_held_volume_down(&mut self) -> bool {
        std::mem::take(&mut self.volume_down_held_back)
    }

    pub fn remove_device(&mut self, device: &str) {
        self.held_devices.remove(device);
        if self.held_devices.is_empty() {
            self.long_press_at = None;
        }
    }

    /// Whether the button has been held long enough while its toggle waited
    /// for the release. The long press takes the toggle: the release does
    /// nothing.
    pub fn take_long_press(&mut self, now: Instant) -> bool {
        let Some(at) = self.long_press_at else {
            return false;
        };
        if !self.toggle_pending {
            // The press already acted, as a dark screen wakes at once.
            self.long_press_at = None;
            return false;
        }
        if now < at {
            return false;
        }
        self.long_press_at = None;
        self.toggle_pending = false;
        self.wake_press_seen = false;
        true
    }

    pub fn limit_dispatch_timeout(&self, now: Instant, timeout: Duration) -> Duration {
        match self.long_press_at {
            Some(at) if self.toggle_pending => timeout.min(at.saturating_duration_since(now)),
            _ => timeout,
        }
    }

    /// The toggle a press asked for. With `wait_for_release` it comes only
    /// once the button is up, so Volume Down can still turn it into a
    /// screenshot.
    pub fn take_toggle(&mut self, wait_for_release: bool) -> bool {
        if wait_for_release && !self.held_devices.is_empty() {
            return false;
        }
        self.wake_press_seen = false;
        std::mem::take(&mut self.toggle_pending)
    }

    /// Любое одиночное или повторное нажатие кнопки питания при тёмном экране
    /// будит экран, даже если два нажатия пришли в одном пакете после разморозки.
    pub fn take_wake(&mut self) -> bool {
        self.toggle_pending = false;
        self.long_press_at = None;
        std::mem::take(&mut self.wake_press_seen)
    }

    pub fn take_screenshot(&mut self) -> bool {
        std::mem::take(&mut self.screenshot_requested)
    }

    pub fn take_t3_voice_toggle(&mut self) -> bool {
        std::mem::take(&mut self.t3_voice_toggle_requested)
    }
}

/// While a desk shares the session, the phone's panel keeps its own idle
/// clock: it goes dark when nobody touches it, and the power button turns
/// only it off and on, without locking.
#[derive(Debug)]
struct PhoneScreen {
    output: OutputId,
    last_touch: Instant,
    dpms_triggered: bool,
}

#[derive(Debug)]
pub struct IdlePolicy {
    configuration: IdlePolicyConfiguration,
    last_activity: Instant,
    inhibited: bool,
    /// An app holds automatic sleep off; the screen still turns off and
    /// locks on time.
    suspend_inhibited: bool,
    lock_triggered: bool,
    dpms_triggered: bool,
    suspend_triggered: bool,
    sleep_preparing: bool,
    /// A logind block inhibitor on `sleep` holds automatic suspend off.
    sleep_inhibited: bool,
    /// Stay awake is on: the screen stays on and the session unlocked.
    stay_awake: bool,
    /// When the suspend timeout last started over without input: the last
    /// sleep inhibitor ended, or line power ended while a refused suspend
    /// waited. It counts from there if that came after the screen went dark.
    suspend_restarted_at: Option<Instant>,
    /// Since when every output has been off, as [`Self::evaluate`] saw them,
    /// in this idle interval: the suspend timeout counts from there.
    dark_since: Option<Instant>,
    /// The withheld suspend was reported in this idle interval.
    suspend_withheld: bool,
    /// The system runs on line power.
    line_power: bool,
    /// On line power the system did not sleep when it last tried in this
    /// idle interval: automatic suspend waits for input or the end of line
    /// power.
    suspend_refused: bool,
    /// That wait ended and is yet to be reported.
    suspend_rearmed: bool,
    blanked_outputs: BTreeSet<OutputId>,
    manually_blanked: bool,
    /// Плеер играет: сам по себе сон не наступает.
    media_playing: bool,
    /// Экран погасили кнопкой питания или чехлом: играющий плеер сон не
    /// сдерживает.
    darkened_for_sleep: bool,
    /// When the dark screen locks, while `lock_after_screen_off` counts.
    screen_off_lock_at: Option<Instant>,
    /// When an inhibition that lasts only while something keeps happening
    /// ends unless it happens again: idling is looked at again then.
    inhibition_lapses_at: Option<Instant>,
    phone: Option<PhoneScreen>,
    /// Пробуждение, которого никто не видел: после настоящего сна экран так и
    /// не зажёгся и ввода не было. Сон — через [`UNATTENDED_WAKE_SUSPEND`].
    unattended_wake: bool,
}

impl Default for IdlePolicy {
    fn default() -> Self {
        Self {
            // Remain disabled until the persisted Flutter setting reaches the
            // compositor. This avoids applying a transient default while the
            // shell restores its settings file.
            configuration: IdlePolicyConfiguration::default(),
            last_activity: Instant::now(),
            inhibited: false,
            suspend_inhibited: false,
            lock_triggered: false,
            dpms_triggered: false,
            suspend_triggered: false,
            sleep_preparing: false,
            sleep_inhibited: false,
            stay_awake: false,
            suspend_restarted_at: None,
            dark_since: None,
            suspend_withheld: false,
            line_power: false,
            suspend_refused: false,
            suspend_rearmed: false,
            blanked_outputs: BTreeSet::new(),
            manually_blanked: false,
            media_playing: false,
            darkened_for_sleep: false,
            screen_off_lock_at: None,
            inhibition_lapses_at: None,
            phone: None,
            unattended_wake: false,
        }
    }
}

impl IdlePolicy {
    /// What the idle timeout puts the system into.
    pub fn idle_sleep(&self) -> IdleSleep {
        self.configuration.idle_sleep
    }

    pub fn power_button_action(&self) -> PowerButtonAction {
        self.configuration.power_button_action
    }

    pub fn power_button_long_press(&self) -> PowerButtonLongPress {
        self.configuration.power_button_long_press
    }

    /// Follows a desk joining the phone (`phone` names the phone's panel) or
    /// leaving it. Returns whether to lock: the phone's panel went dark at the
    /// desk without locking, and it is now the only screen.
    pub fn set_phone_with_desk(&mut self, phone: Option<OutputId>, now: Instant) -> bool {
        let current = self.phone.as_ref().map(|screen| screen.output);
        if current == phone {
            return false;
        }
        self.phone = phone.map(|output| PhoneScreen {
            output,
            last_touch: now,
            dpms_triggered: false,
        });
        match (current, phone) {
            (Some(output), None) if self.blanked_outputs.contains(&output) => {
                self.manually_blanked = true;
                self.screen_went_off(now)
                    .unwrap_or(self.configuration.lock_timeout.is_some())
            }
            _ => false,
        }
    }

    /// Whether the phone's panel keeps its own idle clock.
    pub fn phone_output(&self) -> Option<OutputId> {
        self.phone.as_ref().map(|screen| screen.output)
    }

    /// A finger touched the phone's panel.
    pub fn note_phone_touch(&mut self, now: Instant) {
        if let Some(phone) = self.phone.as_mut() {
            phone.last_touch = now;
            phone.dpms_triggered = false;
        }
    }

    /// The phone's panel goes dark once nobody touched it for the display
    /// timeout, while the desk keeps its own. A visible inhibitor on the
    /// phone holds it lit, and so does Stay awake.
    pub fn evaluate_phone(
        &mut self,
        now: Instant,
        inhibited: bool,
        powered: bool,
    ) -> Option<IdlePowerRequest> {
        let timeout = self.configuration.dpms_timeout;
        let stay_awake = self.stay_awake;
        let phone = self.phone.as_mut()?;
        if inhibited || stay_awake {
            phone.last_touch = now;
            phone.dpms_triggered = false;
            return None;
        }
        if phone.dpms_triggered
            || !powered
            || timeout
                .is_none_or(|timeout| now.saturating_duration_since(phone.last_touch) < timeout)
        {
            return None;
        }
        phone.dpms_triggered = true;
        self.blanked_outputs.insert(phone.output);
        Some(IdlePowerRequest {
            output: phone.output,
            powered: false,
        })
    }

    /// A physical power press overrides the current output power state, even
    /// when an external power client originally switched the displays off.
    /// With a desk, it turns only the phone's panel off and on and never
    /// locks: the user goes on at the desk.
    ///
    /// Under Stay awake ([`Self::set_stay_awake`]) the press leaves a lit
    /// screen as it is; it still lights a dark one.
    pub fn toggle_now(
        &mut self,
        outputs: impl IntoIterator<Item = (OutputId, bool)>,
        now: Instant,
    ) -> IdlePolicyActions {
        self.reset_idle_interval(now);
        let outputs = outputs.into_iter().collect::<Vec<_>>();
        if self.stay_awake && self.button_screen_lit(&outputs) {
            return IdlePolicyActions::default();
        }
        if let Some(actions) = self.toggle_phone(&outputs, now) {
            return actions;
        }
        if outputs.iter().any(|(_, powered)| *powered) {
            IdlePolicyActions {
                power_requests: self.blank_now(outputs, now),
                lock: self
                    .screen_went_off(now)
                    .unwrap_or(self.configuration.lock_timeout.is_some()),
                ..IdlePolicyActions::default()
            }
        } else {
            self.blanked_outputs.clear();
            self.manually_blanked = false;
            self.darkened_for_sleep = false;
            self.screen_off_lock_at = None;
            IdlePolicyActions {
                power_requests: outputs
                    .into_iter()
                    .map(|(output, _)| IdlePowerRequest {
                        output,
                        powered: true,
                    })
                    .collect(),
                ..IdlePolicyActions::default()
            }
        }
    }

    /// The shell asks for the screen to go dark: its Screen off tile, a
    /// double tap on the home screen or the lock screen. That is the power
    /// button pressed on a lit screen ([`Self::toggle_now`]), except that a
    /// dark screen stays dark and that it acts under Stay awake too: an
    /// explicit request. Under Stay awake nothing locks, neither at once nor
    /// after the screen-off delay, and input or the power button lights the
    /// screen again without the lock screen. Beside a desk the request
    /// concerns the phone's panel alone, as the button does.
    ///
    /// Unlike the button, it does not put the system to sleep while a media
    /// player plays: the user darkens the screen to go on listening.
    pub fn screen_off_now(
        &mut self,
        outputs: impl IntoIterator<Item = (OutputId, bool)>,
        now: Instant,
    ) -> IdlePolicyActions {
        let outputs = outputs.into_iter().collect::<Vec<_>>();
        if !self.button_screen_lit(&outputs) {
            return IdlePolicyActions::default();
        }
        let actions = if self.stay_awake {
            self.reset_idle_interval(now);
            match self.toggle_phone(&outputs, now) {
                Some(actions) => actions,
                None => IdlePolicyActions {
                    power_requests: self.blank_now(outputs, now),
                    ..IdlePolicyActions::default()
                },
            }
        } else {
            self.toggle_now(outputs, now)
        };
        self.darkened_for_sleep = false;
        actions
    }

    /// Whether the screen the power button turns off is lit: beside a desk,
    /// the phone's panel; otherwise any output.
    fn button_screen_lit(&self, outputs: &[(OutputId, bool)]) -> bool {
        let phone = self.phone_output();
        outputs
            .iter()
            .any(|(output, powered)| *powered && phone.is_none_or(|phone| *output == phone))
    }

    /// Beside a desk the power button turns the phone's panel alone off and
    /// on, and never locks. None without a desk.
    fn toggle_phone(
        &mut self,
        outputs: &[(OutputId, bool)],
        now: Instant,
    ) -> Option<IdlePolicyActions> {
        let phone = self.phone.as_mut()?;
        let output = phone.output;
        let powered = outputs
            .iter()
            .any(|(candidate, powered)| *candidate == output && *powered);
        if powered {
            phone.dpms_triggered = true;
            self.blanked_outputs.insert(output);
        } else {
            phone.last_touch = now;
            phone.dpms_triggered = false;
            self.blanked_outputs.remove(&output);
        }
        Some(IdlePolicyActions {
            power_requests: vec![IdlePowerRequest {
                output,
                powered: !powered,
            }],
            ..IdlePolicyActions::default()
        })
    }

    /// Blanks every powered output explicitly while retaining native
    /// input-to-wake semantics independently of the configured idle timeout.
    /// The power button and the cover darken the screen so: the system
    /// sleeps after the suspend timeout even while a media player plays, and
    /// also after a resume that left the screen dark.
    pub fn blank_now(
        &mut self,
        outputs: impl IntoIterator<Item = (OutputId, bool)>,
        now: Instant,
    ) -> Vec<IdlePowerRequest> {
        // Чехол поверх экрана, который не спал из-за плеера: полный срок сна
        // от закрытия, а не от давнего погашения.
        if !std::mem::replace(&mut self.darkened_for_sleep, true) && self.media_playing {
            self.suspend_restarted_at = Some(now);
        }
        let mut requests = Vec::new();
        for (output, powered) in outputs {
            if powered && self.blanked_outputs.insert(output) {
                requests.push(IdlePowerRequest {
                    output,
                    powered: false,
                });
            }
        }
        self.manually_blanked |= !requests.is_empty();
        requests
    }

    pub fn configure(
        &mut self,
        configuration: IdlePolicyConfiguration,
        now: Instant,
    ) -> Vec<IdlePowerRequest> {
        if self.configuration == configuration {
            return Vec::new();
        }
        self.configuration = configuration;
        self.reset_idle_interval(now);
        if configuration.dpms_timeout.is_none() {
            return self.wake_blanked_outputs();
        }
        Vec::new()
    }

    /// The wake key targets the built-in panel, including an externally
    /// blanked display. It can never toggle a lit display off or unlock.
    pub fn wake_output_now(&mut self, output: OutputId, now: Instant) -> IdlePowerRequest {
        self.reset_idle_interval(now);
        if let Some(phone) = self.phone.as_mut().filter(|phone| phone.output == output) {
            phone.last_touch = now;
            phone.dpms_triggered = false;
        }
        self.blanked_outputs.remove(&output);
        self.manually_blanked &= !self.blanked_outputs.is_empty();
        self.darkened_for_sleep = false;
        self.screen_off_lock_at = None;
        IdlePowerRequest {
            output,
            powered: true,
        }
    }

    /// How long the user has not touched any input device.
    pub fn idle_for(&self, now: Instant) -> Duration {
        now.saturating_duration_since(self.last_activity)
    }

    pub fn note_sleep_preparing(&mut self) {
        self.sleep_preparing = true;
    }

    /// The system came back from sleep. An alarm or a timer may have woken
    /// it, not the user, so a fresh interval starts and the next timeout
    /// suspends again. Dark screens stay dark: `Instant` stops during sleep,
    /// so without this the interval before the sleep would still count.
    ///
    /// logind reports a sleep that did not happen alike; `slept` tells them
    /// apart. On line power the system then waits: asked again, it would
    /// refuse again, and each attempt takes the network down and freezes the
    /// session for nothing. Input, a new policy or the end of line power
    /// ([`Self::set_line_power`]) ends the wait. On battery it tries again
    /// after the timeout, as after a sleep: something brief, such as a
    /// wakeup event, may have stopped it. Returns whether it waits.
    pub fn note_resume(&mut self, slept: bool, now: Instant) -> bool {
        self.sleep_preparing = false;
        self.reset_idle_interval(now);
        // Пока экран тёмный и ввода нет, пробуждение считается невиденным.
        self.unattended_wake = slept;
        if !slept && self.line_power {
            // A wait that goes on has not ended.
            self.suspend_refused = true;
            self.suspend_rearmed = false;
        }
        self.suspend_refused
    }

    /// Экраны, которые горели до подготовки ко сну, и горят ли они сейчас
    /// (кнопка питания могла зажечь их раньше, чем logind сообщил о выходе из
    /// сна). После настоящего сна тёмные из них остаются тёмными: проснуться
    /// мог и будильник, а экран зажигает пользователь — кнопкой, вводом,
    /// чехлом, как после кнопки питания. Если сна не было (система отказала)
    /// или включено «Не засыпать», они зажигаются, как раньше. Возвращает,
    /// что зажечь.
    pub fn restore_after_resume(
        &mut self,
        slept: bool,
        outputs: impl IntoIterator<Item = (OutputId, bool)>,
    ) -> Vec<IdlePowerRequest> {
        let dark = outputs
            .into_iter()
            .filter_map(|(output, powered)| (!powered).then_some(output));
        if !slept || self.stay_awake {
            return dark
                .map(|output| IdlePowerRequest {
                    output,
                    powered: true,
                })
                .collect();
        }
        let blanked = self.blanked_outputs.len();
        self.blanked_outputs.extend(dark);
        if self.blanked_outputs.len() > blanked {
            // Экран погасили «на сон»: ни запрет простоя, ни играющий плеер
            // его не зажигают и сон не держат.
            self.manually_blanked = true;
            self.darkened_for_sleep = true;
        }
        Vec::new()
    }

    /// Follows whether the system runs on line power. Its end lets a suspend
    /// that did not sleep on line power try again, a full suspend timeout
    /// later, as the end of a sleep inhibitor does.
    pub fn set_line_power(&mut self, on: bool, now: Instant) {
        self.line_power = on;
        if !on && std::mem::take(&mut self.suspend_refused) {
            self.suspend_rearmed = true;
            self.suspend_restarted_at = Some(now);
        }
    }

    /// Follows logind's block inhibitors on `sleep`. While one is held,
    /// inactivity never suspends the system; locking and display power-off
    /// go on as configured. When the last one ends, the full suspend timeout
    /// counts again from that moment, as the end of a Wayland inhibitor gives
    /// the user a full interval: a finished download or backup does not put
    /// the system to sleep at once.
    pub fn set_sleep_inhibited(&mut self, inhibited: bool, now: Instant) {
        if !std::mem::replace(&mut self.sleep_inhibited, inhibited) || inhibited {
            return;
        }
        self.suspend_restarted_at = Some(now);
        // A suspend asked for before the hold, and refused or failed, counts
        // anew too. One the system did not sleep on line power still waits:
        // the inhibitor did not stop it.
        self.suspend_triggered = false;
        self.suspend_withheld = false;
    }

    /// Follows Stay awake (`power.stayAwake`). While it is on the screen
    /// stays on and the session unlocked, so that someone working on the
    /// device from afar sees it and can take screenshots: inactivity neither
    /// turns the screen off, nor locks, nor suspends, and the power button
    /// does not turn a lit screen off. An explicit Screen off from the shell
    /// still darkens it, without locking ([`Self::screen_off_now`]).
    ///
    /// Turning it on lights a screen that went dark on inactivity or by the
    /// power button and drops a pending screen-off lock; a session already
    /// locked stays locked. Turning it off starts a full idle interval.
    /// Returns the outputs to light.
    pub fn set_stay_awake(&mut self, on: bool, now: Instant) -> Vec<IdlePowerRequest> {
        if std::mem::replace(&mut self.stay_awake, on) == on {
            return Vec::new();
        }
        self.reset_idle_interval(now);
        if let Some(phone) = self.phone.as_mut() {
            phone.last_touch = now;
            phone.dpms_triggered = false;
        }
        if !on {
            return Vec::new();
        }
        self.wake_blanked_outputs()
    }

    pub fn stay_awake(&self) -> bool {
        self.stay_awake
    }

    /// Follows whether a media player plays. While one does, a dark screen
    /// does not suspend the system, unless the power button or the cover
    /// turned it off; when playback ends, the full suspend timeout counts
    /// from there.
    pub fn set_media_playing(&mut self, playing: bool, now: Instant) {
        if std::mem::replace(&mut self.media_playing, playing)
            && !playing
            && !self.darkened_for_sleep
        {
            self.suspend_restarted_at = Some(now);
        }
    }

    /// Hold automatic sleep off, or let it come again. Sleep that the
    /// inactivity already earned comes at the next evaluation once released.
    /// An inhibition holds only until `at` unless renewed, as a moving
    /// full-screen window's does: the policy looks again then.
    pub fn inhibition_lapses_at(&mut self, at: Option<Instant>) {
        self.inhibition_lapses_at = at;
    }

    pub fn set_suspend_inhibited(&mut self, inhibited: bool) {
        self.suspend_inhibited = inhibited;
    }

    pub fn note_activity(&mut self, now: Instant) -> Vec<IdlePowerRequest> {
        self.reset_idle_interval(now);
        self.wake_blanked_outputs()
    }

    pub fn evaluate<I>(&mut self, now: Instant, inhibited: bool, outputs: I) -> IdlePolicyActions
    where
        I: IntoIterator<Item = (OutputId, bool)>,
        I::IntoIter: Clone,
    {
        let suspend_rearmed = std::mem::take(&mut self.suspend_rearmed);
        if self.stay_awake {
            // A screen the shell turned off stays dark until input lights
            // it. A full interval counts once Stay awake ends.
            return IdlePolicyActions {
                suspend_rearmed,
                ..IdlePolicyActions::default()
            };
        }
        // The dark screen locks on time even while playback holds idling
        // off: the user chose to turn it off.
        let screen_off_lock = self.screen_off_lock_at.is_some_and(|at| now >= at);
        if screen_off_lock {
            self.screen_off_lock_at = None;
        }
        if inhibited {
            if !std::mem::replace(&mut self.inhibited, true) {
                self.reset_idle_interval(now);
            }
            // If playback starts remotely or between the timeout edge and the
            // KMS transition, honor it immediately rather than requiring a
            // separate physical input event.
            return IdlePolicyActions {
                // Inhibitors prevent automatic sleep; they cannot undo the
                // user's power button or explicit screen-off request.
                power_requests: if self.manually_blanked {
                    Vec::new()
                } else {
                    self.wake_blanked_outputs()
                },
                lock: screen_off_lock,
                suspend_rearmed,
                ..IdlePolicyActions::default()
            };
        }
        if std::mem::replace(&mut self.inhibited, false) {
            // Give the user a full configured interval after playback ends.
            self.reset_idle_interval(now);
        }

        let outputs = outputs.into_iter();
        self.blanked_outputs
            .retain(|blanked| outputs.clone().any(|(output, _)| output == *blanked));
        let elapsed = now.saturating_duration_since(self.last_activity);
        let mut actions = IdlePolicyActions {
            lock: screen_off_lock,
            suspend_rearmed,
            ..IdlePolicyActions::default()
        };

        if !self.lock_triggered
            && self
                .effective_lock_timeout()
                .is_some_and(|timeout| elapsed >= timeout)
        {
            self.lock_triggered = true;
            actions.lock = true;
        }

        let phone = self.phone_output();
        if !self.dpms_triggered
            && self
                .configuration
                .dpms_timeout
                .is_some_and(|timeout| elapsed >= timeout)
        {
            self.dpms_triggered = true;
            // The phone's panel keeps its own clock beside a desk.
            for (output, powered) in outputs.clone().filter(|(output, _)| Some(*output) != phone) {
                if powered && self.blanked_outputs.insert(output) {
                    actions.power_requests.push(IdlePowerRequest {
                        output,
                        powered: false,
                    });
                }
            }
            if !actions.power_requests.is_empty() && self.screen_went_off(now) == Some(true) {
                actions.lock = true;
            }
        }

        // The suspend counts from the moment every output is off; nothing
        // suspends while a screen is lit, beside a desk either. A display
        // power-off asked for in this turn is committed before it counts.
        let dark = !outputs.clone().any(|(_, powered)| powered);
        self.note_outputs_dark(dark, now);
        if actions.power_requests.is_empty()
            && dark
            && !self.suspend_inhibited
            && !self.suspend_triggered
            && !self.suspend_refused
            && self
                .suspend_deadline()
                .is_some_and(|deadline| now >= deadline)
        {
            if self.sleep_inhibited {
                // logind refuses a suspend that a block inhibitor holds off,
                // so it is not asked. The interval starts again once the
                // inhibitor ends.
                actions.suspend_withheld = !std::mem::replace(&mut self.suspend_withheld, true);
            } else {
                self.suspend_triggered = true;
                actions.suspend = true;
            }
        }
        actions
    }

    /// The next instant at which inactivity can trigger an action.
    ///
    /// Input, inhibitor, configuration, and explicit power events wake the
    /// compositor independently. Between those edges the idle policy needs no
    /// polling; this deadline is the only timer it contributes. Stay awake
    /// sets none: nothing happens on inactivity.
    pub fn next_deadline(&self) -> Option<Instant> {
        if self.stay_awake {
            return None;
        }
        let phone = self.phone.as_ref().and_then(|phone| {
            (!phone.dpms_triggered)
                .then_some(self.configuration.dpms_timeout?)
                .map(|timeout| phone.last_touch + timeout)
        });
        let idle = match (self.next_idle_deadline(), phone) {
            (Some(idle), Some(phone)) => Some(idle.min(phone)),
            (idle, phone) => idle.or(phone),
        };
        [idle, self.screen_off_lock_at, self.inhibition_lapses_at]
            .into_iter()
            .flatten()
            .min()
    }

    fn next_idle_deadline(&self) -> Option<Instant> {
        if self.inhibited {
            return None;
        }
        let mut timeout = None;
        if !self.lock_triggered {
            timeout = earlier(timeout, self.effective_lock_timeout());
        }
        if !self.dpms_triggered {
            timeout = earlier(timeout, self.configuration.dpms_timeout);
        }
        let deadline = timeout.map(|timeout| self.last_activity + timeout);
        // A held suspend waits for the inhibitor's end, a refused one for
        // input or the end of line power; each wakes the compositor by
        // itself.
        if self.suspend_triggered
            || self.suspend_refused
            || self.sleep_inhibited
            || self.suspend_inhibited
        {
            return deadline;
        }
        match (deadline, self.suspend_deadline()) {
            (Some(deadline), Some(suspend)) => Some(deadline.min(suspend)),
            (deadline, suspend) => deadline.or(suspend),
        }
    }

    /// When inactivity suspends the system: the suspend timeout after the
    /// screen went dark, or after it last started over if that came later.
    /// None while the screen is lit.
    fn suspend_deadline(&self) -> Option<Instant> {
        if self.sleep_preparing || (self.media_playing && !self.darkened_for_sleep) {
            return None;
        }
        let timeout = self.configuration.suspend_timeout?;
        let dark = self.dark_since?;
        match self.suspend_restarted_at {
            Some(restarted) => Some(restarted.max(dark) + timeout),
            // Тёмный экран с выхода из сна: пауза считается от него.
            None if self.unattended_wake => Some(dark + timeout.min(UNATTENDED_WAKE_SUSPEND)),
            None => Some(dark + timeout),
        }
    }

    /// Follows whether every output is off, as the compositor commits them:
    /// the suspend timeout counts from the moment they all went off, and a
    /// lit output stops it. An output lit only to draw the always-on clock
    /// counts as off.
    pub fn note_outputs_dark(&mut self, dark: bool, now: Instant) {
        if !dark {
            self.dark_since = None;
            self.unattended_wake = false;
        } else if self.dark_since.is_none() {
            self.dark_since = Some(now);
        }
    }

    pub fn limit_dispatch_timeout(&self, now: Instant, timeout: Duration) -> Duration {
        self.next_deadline().map_or(timeout, |deadline| {
            timeout.min(deadline.saturating_duration_since(now))
        })
    }

    pub fn note_external_power_request(&mut self, output: OutputId, powered: bool) {
        // Explicit clients own their choice. In particular, an output which
        // wlopm leaves off must not be revived by the next activity edge.
        self.blanked_outputs.remove(&output);
        self.darkened_for_sleep &= !powered;
    }

    pub fn note_power_failure(&mut self, output: OutputId, _now: Instant) {
        self.blanked_outputs.remove(&output);
        // `dpms_triggered` remains set so a rejected KMS transition does not
        // retry every event-loop turn or postpone later suspend.
    }

    fn reset_idle_interval(&mut self, now: Instant) {
        self.last_activity = now;
        self.lock_triggered = false;
        self.dpms_triggered = false;
        self.suspend_triggered = false;
        self.suspend_restarted_at = None;
        self.suspend_withheld = false;
        self.suspend_rearmed |= std::mem::take(&mut self.suspend_refused);
        self.unattended_wake = false;
        // Input, a resume or a new policy starts the suspend timeout again
        // on a screen that stays dark; one that lights up stops it.
        if self.dark_since.is_some() {
            self.dark_since = Some(now);
        }
    }

    /// The screen just went dark: with a screen-off delay configured,
    /// whether to lock now, else when, kept for `evaluate`. None when no
    /// delay is configured.
    fn screen_went_off(&mut self, now: Instant) -> Option<bool> {
        let delay = self.configuration.lock_after_screen_off?;
        if delay.is_zero() {
            return Some(true);
        }
        self.screen_off_lock_at.get_or_insert(now + delay);
        Some(false)
    }

    fn effective_lock_timeout(&self) -> Option<Duration> {
        self.configuration.lock_timeout.map(|timeout| {
            if self.configuration.dpms_timeout == Some(timeout) {
                timeout + LOCK_AFTER_DPMS_DELAY
            } else {
                timeout
            }
        })
    }

    /// Beside a desk, the phone's dark panel stays dark: only its power
    /// button, the wake key or a touch on it light it.
    fn wake_blanked_outputs(&mut self) -> Vec<IdlePowerRequest> {
        self.manually_blanked = false;
        self.darkened_for_sleep = false;
        self.screen_off_lock_at = None;
        let mut blanked = std::mem::take(&mut self.blanked_outputs);
        if let Some(phone) = self.phone_output()
            && blanked.remove(&phone)
        {
            self.blanked_outputs.insert(phone);
        }
        blanked
            .into_iter()
            .map(|output| IdlePowerRequest {
                output,
                powered: true,
            })
            .collect()
    }
}

fn earlier(current: Option<Duration>, candidate: Option<Duration>) -> Option<Duration> {
    match (current, candidate) {
        (Some(current), Some(candidate)) => Some(current.min(candidate)),
        (current, candidate) => current.or(candidate),
    }
}

#[cfg(test)]
#[path = "idle_policy/tests.rs"]
mod tests;
