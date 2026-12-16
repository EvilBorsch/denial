//! Private, bounded protocol between `deniald` and `denial-portal`.
//!
//! Each message is one `SOCK_SEQPACKET` record. The fixed representation keeps
//! parsing independent from the user-editable settings document and leaves no
//! ambiguity about partial reads or unbounded allocation.
//!
//! Version 3 adds input emulation: the portal asks for an EIS connection on
//! behalf of an app the user allowed, and deniald answers with one end of a
//! new socket pair, attached as `SCM_RIGHTS`, or a refusal. The portal closes
//! it when the session ends; deniald closes them all when the portal goes.
//!
//! Version 4 adds inhibitors: the portal serves `org.freedesktop.ScreenSaver`
//! and the Inhibit portal, and sends deniald what everyone holding one asks
//! for together, each time that changes. They end when the portal goes.

use std::fmt;

pub const PORTAL_SOCKET_FILE: &str = "portal.sock";
/// 4: снимок несёт состояние оболочки для приложений (`org.denialwm.shell`),
/// масштаб текста, запросы эмуляции ввода EIS и ингибиторы бездействия/сна от портала.
pub const PROTOCOL_VERSION: u16 = 4;
const MAGIC: [u8; 8] = *b"DENIALP\0";
const HEADER_BYTES: usize = 16;
const SNAPSHOT_PAYLOAD_BYTES: usize = 24;
const SHELL_FLAG_KEYBOARD_ATTACHED: u8 = 1 << 0;
const SHELL_FLAG_TABLET_MODE: u8 = 1 << 1;
const SHELL_FLAGS: u8 = SHELL_FLAG_KEYBOARD_ATTACHED | SHELL_FLAG_TABLET_MODE;
/// The text scales apps may be given, in thousandths: GNOME's
/// org.gnome.desktop.interface text-scaling-factor from 0.5 to 3.
pub const TEXT_SCALING_MILLI: std::ops::RangeInclusive<u16> = 500..=3000;
pub const MAX_MESSAGE_BYTES: usize = HEADER_BYTES + SNAPSHOT_PAYLOAD_BYTES;
const KIND_HELLO: u16 = 1;
const KIND_THEME_SNAPSHOT: u16 = 2;
const KIND_CONNECT_EIS: u16 = 3;
const KIND_EIS_CONTEXT: u16 = 4;
const KIND_CLOSE_EIS: u16 = 5;
const KIND_INHIBIT: u16 = 6;
const KIND_USER_ACTIVITY: u16 = 7;
const CONNECT_EIS_PAYLOAD_BYTES: usize = 8;
const CLOSE_EIS_PAYLOAD_BYTES: usize = 4;
const EIS_CONTEXT_PAYLOAD_BYTES: usize = 5;
const INHIBIT_PAYLOAD_BYTES: usize = 4;

/// Input devices an emulated-input connection may create, as the
/// RemoteDesktop portal numbers them.
pub const EIS_DEVICE_KEYBOARD: u32 = 1;
pub const EIS_DEVICE_POINTER: u32 = 2;
pub const EIS_DEVICE_TOUCHSCREEN: u32 = 4;
const EIS_DEVICES: u32 = EIS_DEVICE_KEYBOARD | EIS_DEVICE_POINTER | EIS_DEVICE_TOUCHSCREEN;

/// Something holds idling off: no screen-off, lock or sleep on inactivity.
pub const INHIBIT_IDLE: u32 = 1;
/// Something holds automatic sleep off; the screen still turns off and locks.
pub const INHIBIT_SUSPEND: u32 = 2;
const INHIBITS: u32 = INHIBIT_IDLE | INHIBIT_SUSPEND;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum DesktopColorSchemePreference {
    NoPreference = 0,
    PreferDark = 1,
    PreferLight = 2,
}

impl DesktopColorSchemePreference {
    pub const fn settings_name(self) -> &'static str {
        match self {
            Self::NoPreference => "noPreference",
            Self::PreferDark => "preferDark",
            Self::PreferLight => "preferLight",
        }
    }

    pub fn from_settings_name(value: &str) -> Option<Self> {
        match value {
            "noPreference" => Some(Self::NoPreference),
            "preferDark" => Some(Self::PreferDark),
            "preferLight" => Some(Self::PreferLight),
            _ => None,
        }
    }

    pub const fn effective_brightness(self) -> DesktopThemeBrightness {
        match self {
            Self::PreferLight => DesktopThemeBrightness::Light,
            Self::NoPreference | Self::PreferDark => DesktopThemeBrightness::Dark,
        }
    }

    pub const fn portal_value(self) -> u32 {
        match self {
            Self::NoPreference => 0,
            Self::PreferDark => 1,
            Self::PreferLight => 2,
        }
    }
}

impl TryFrom<u8> for DesktopColorSchemePreference {
    type Error = ProtocolError;

    fn try_from(value: u8) -> Result<Self, Self::Error> {
        match value {
            0 => Ok(Self::NoPreference),
            1 => Ok(Self::PreferDark),
            2 => Ok(Self::PreferLight),
            _ => Err(ProtocolError::InvalidPreference(value)),
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum DesktopThemeBrightness {
    Dark = 0,
    Light = 1,
}

impl DesktopThemeBrightness {
    pub const fn flutter_name(self) -> &'static str {
        match self {
            Self::Dark => "dark",
            Self::Light => "light",
        }
    }
}

impl TryFrom<u8> for DesktopThemeBrightness {
    type Error = ProtocolError;

    fn try_from(value: u8) -> Result<Self, Self::Error> {
        match value {
            0 => Ok(Self::Dark),
            1 => Ok(Self::Light),
            _ => Err(ProtocolError::InvalidBrightness(value)),
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct DesktopAccentColor {
    pub red: u8,
    pub green: u8,
    pub blue: u8,
}

impl DesktopAccentColor {
    /// Denial's brand accent, used only until Flutter resolves a wallpaper.
    pub const DENIAL_DEFAULT: Self = Self::new(0xd0, 0xbc, 0xff);

    pub const fn new(red: u8, green: u8, blue: u8) -> Self {
        Self { red, green, blue }
    }

    pub const fn from_srgb24(value: u32) -> Self {
        Self::new(
            ((value >> 16) & 0xff) as u8,
            ((value >> 8) & 0xff) as u8,
            (value & 0xff) as u8,
        )
    }

    pub const fn srgb24(self) -> u32 {
        ((self.red as u32) << 16) | ((self.green as u32) << 8) | self.blue as u32
    }

    pub fn portal_value(self) -> (f64, f64, f64) {
        (
            f64::from(self.red) / 255.0,
            f64::from(self.green) / 255.0,
            f64::from(self.blue) / 255.0,
        )
    }
}

impl Default for DesktopAccentColor {
    fn default() -> Self {
        Self::DENIAL_DEFAULT
    }
}

/// What the shell presents on the built-in screen.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
#[repr(u8)]
pub enum DesktopPresentation {
    /// A desktop's shell, or the tablet with a monitor beside it.
    #[default]
    Desktop = 0,
    /// A tablet's shell: the mobile profile, or the Desktop mode tile off.
    Tablet = 1,
}

impl DesktopPresentation {
    /// The value of org.denialwm.shell `presentation`.
    pub const fn portal_name(self) -> &'static str {
        match self {
            Self::Desktop => "desktop",
            Self::Tablet => "tablet",
        }
    }
}

impl TryFrom<u8> for DesktopPresentation {
    type Error = ProtocolError;

    fn try_from(value: u8) -> Result<Self, Self::Error> {
        match value {
            0 => Ok(Self::Desktop),
            1 => Ok(Self::Tablet),
            _ => Err(ProtocolError::InvalidPresentation(value)),
        }
    }
}

/// The shell's state as apps may follow it: the portal's org.denialwm.shell
/// namespace, and the text scale apps get in the current presentation.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct DesktopShellState {
    pub presentation: DesktopPresentation,
    /// A keyboard to type on is attached, such as a keyboard cover.
    pub keyboard_attached: bool,
    /// Apps should show their touch layouts: the shell is a tablet's and the
    /// user lets apps follow it (`apps.followMode`).
    pub tablet_mode: bool,
    /// org.gnome.desktop.interface text-scaling-factor for apps, in
    /// thousandths, while apps follow the shell and one is set for this
    /// presentation; otherwise the desktop's own setting stands.
    pub text_scaling_milli: Option<u16>,
}

impl DesktopShellState {
    /// The text scale as the portal's double.
    pub fn text_scaling_factor(self) -> Option<f64> {
        self.text_scaling_milli
            .map(|milli| f64::from(milli) / 1000.0)
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct DesktopThemeSnapshot {
    pub revision: u64,
    pub configured_preference: DesktopColorSchemePreference,
    pub effective_brightness: DesktopThemeBrightness,
    pub portal_color_scheme: u32,
    pub accent_color: DesktopAccentColor,
    pub shell: DesktopShellState,
}

impl DesktopThemeSnapshot {
    pub const fn new(revision: u64, configured_preference: DesktopColorSchemePreference) -> Self {
        Self {
            revision,
            configured_preference,
            effective_brightness: configured_preference.effective_brightness(),
            portal_color_scheme: configured_preference.portal_value(),
            accent_color: DesktopAccentColor::DENIAL_DEFAULT,
            shell: DesktopShellState {
                presentation: DesktopPresentation::Desktop,
                keyboard_attached: false,
                tablet_mode: false,
                text_scaling_milli: None,
            },
        }
    }

    pub const fn with_accent(mut self, accent_color: DesktopAccentColor) -> Self {
        self.accent_color = accent_color;
        self
    }

    pub const fn with_shell(mut self, shell: DesktopShellState) -> Self {
        self.shell = shell;
        self
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ClientMessage {
    Hello,
    /// Ask for an EIS connection limited to `devices`, a set of the
    /// `EIS_DEVICE_*` bits. `request` comes back in the answer.
    ConnectEis {
        request: u32,
        devices: u32,
    },
    /// End the connection `ConnectEis` with this `request` made.
    CloseEis {
        request: u32,
    },
    /// What every inhibitor asks for together, `INHIBIT_*` bits; zero when
    /// none is left.
    Inhibit {
        inhibits: u32,
    },
    /// An app said the user is active (`SimulateUserActivity`).
    UserActivity,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ServerMessage {
    ThemeSnapshot(DesktopThemeSnapshot),
    /// The answer to `ConnectEis`. When granted, the record carries the
    /// client end of the connection as its only `SCM_RIGHTS` descriptor.
    EisContext {
        request: u32,
        granted: bool,
    },
}

pub fn encode_client_message(message: ClientMessage) -> Vec<u8> {
    match message {
        ClientMessage::Hello => encode_header(KIND_HELLO, 0).to_vec(),
        ClientMessage::ConnectEis { request, devices } => {
            let mut bytes = encode_header(KIND_CONNECT_EIS, CONNECT_EIS_PAYLOAD_BYTES).to_vec();
            bytes.extend_from_slice(&request.to_le_bytes());
            bytes.extend_from_slice(&devices.to_le_bytes());
            bytes
        }
        ClientMessage::CloseEis { request } => {
            let mut bytes = encode_header(KIND_CLOSE_EIS, CLOSE_EIS_PAYLOAD_BYTES).to_vec();
            bytes.extend_from_slice(&request.to_le_bytes());
            bytes
        }
        ClientMessage::Inhibit { inhibits } => {
            let mut bytes = encode_header(KIND_INHIBIT, INHIBIT_PAYLOAD_BYTES).to_vec();
            bytes.extend_from_slice(&inhibits.to_le_bytes());
            bytes
        }
        ClientMessage::UserActivity => encode_header(KIND_USER_ACTIVITY, 0).to_vec(),
    }
}

pub fn decode_client_message(bytes: &[u8]) -> Result<ClientMessage, ProtocolError> {
    let (kind, payload) = decode_header(bytes)?;
    match (kind, payload.len()) {
        (KIND_HELLO, 0) => Ok(ClientMessage::Hello),
        (KIND_CONNECT_EIS, CONNECT_EIS_PAYLOAD_BYTES) => {
            let request = u32::from_le_bytes(payload[..4].try_into().expect("request width"));
            let devices = u32::from_le_bytes(payload[4..].try_into().expect("devices width"));
            if devices == 0 || devices & !EIS_DEVICES != 0 {
                return Err(ProtocolError::InvalidDevices(devices));
            }
            Ok(ClientMessage::ConnectEis { request, devices })
        }
        (KIND_CLOSE_EIS, CLOSE_EIS_PAYLOAD_BYTES) => Ok(ClientMessage::CloseEis {
            request: u32::from_le_bytes(payload.try_into().expect("request width")),
        }),
        (KIND_INHIBIT, INHIBIT_PAYLOAD_BYTES) => {
            let inhibits = u32::from_le_bytes(payload.try_into().expect("inhibit width"));
            if inhibits & !INHIBITS != 0 {
                return Err(ProtocolError::InvalidInhibits(inhibits));
            }
            Ok(ClientMessage::Inhibit { inhibits })
        }
        (KIND_USER_ACTIVITY, 0) => Ok(ClientMessage::UserActivity),
        (
            KIND_HELLO | KIND_CONNECT_EIS | KIND_CLOSE_EIS | KIND_INHIBIT | KIND_USER_ACTIVITY,
            length,
        ) => Err(ProtocolError::InvalidPayloadLength(length)),
        (kind, _) => Err(ProtocolError::UnexpectedKind(kind)),
    }
}

pub fn encode_server_message(message: ServerMessage) -> Vec<u8> {
    match message {
        ServerMessage::ThemeSnapshot(snapshot) => {
            let mut bytes = vec![0; MAX_MESSAGE_BYTES];
            bytes[..HEADER_BYTES]
                .copy_from_slice(&encode_header(KIND_THEME_SNAPSHOT, SNAPSHOT_PAYLOAD_BYTES));
            bytes[HEADER_BYTES..HEADER_BYTES + 8].copy_from_slice(&snapshot.revision.to_le_bytes());
            bytes[HEADER_BYTES + 8] = snapshot.configured_preference as u8;
            bytes[HEADER_BYTES + 9] = snapshot.effective_brightness as u8;
            bytes[HEADER_BYTES + 10..HEADER_BYTES + 14]
                .copy_from_slice(&snapshot.portal_color_scheme.to_le_bytes());
            bytes[HEADER_BYTES + 14] = snapshot.accent_color.red;
            bytes[HEADER_BYTES + 15] = snapshot.accent_color.green;
            bytes[HEADER_BYTES + 16] = snapshot.accent_color.blue;
            let shell = snapshot.shell;
            bytes[HEADER_BYTES + 17] = shell.presentation as u8;
            let mut flags = 0;
            if shell.keyboard_attached {
                flags |= SHELL_FLAG_KEYBOARD_ATTACHED;
            }
            if shell.tablet_mode {
                flags |= SHELL_FLAG_TABLET_MODE;
            }
            bytes[HEADER_BYTES + 18] = flags;
            bytes[HEADER_BYTES + 20..HEADER_BYTES + 22]
                .copy_from_slice(&shell.text_scaling_milli.unwrap_or(0).to_le_bytes());
            bytes
        }
        ServerMessage::EisContext { request, granted } => {
            let mut bytes = encode_header(KIND_EIS_CONTEXT, EIS_CONTEXT_PAYLOAD_BYTES).to_vec();
            bytes.extend_from_slice(&request.to_le_bytes());
            bytes.push(u8::from(granted));
            bytes
        }
    }
}

pub fn decode_server_message(bytes: &[u8]) -> Result<ServerMessage, ProtocolError> {
    let (kind, payload) = decode_header(bytes)?;
    if kind == KIND_EIS_CONTEXT {
        if payload.len() != EIS_CONTEXT_PAYLOAD_BYTES {
            return Err(ProtocolError::InvalidPayloadLength(payload.len()));
        }
        let request = u32::from_le_bytes(payload[..4].try_into().expect("request width"));
        let granted = match payload[4] {
            0 => false,
            1 => true,
            value => return Err(ProtocolError::InvalidGrant(value)),
        };
        return Ok(ServerMessage::EisContext { request, granted });
    }
    if kind != KIND_THEME_SNAPSHOT {
        return Err(ProtocolError::UnexpectedKind(kind));
    }
    if payload.len() != SNAPSHOT_PAYLOAD_BYTES {
        return Err(ProtocolError::InvalidPayloadLength(payload.len()));
    }
    let revision = u64::from_le_bytes(
        payload[..8]
            .try_into()
            .expect("validated snapshot revision width"),
    );
    if revision == 0 {
        return Err(ProtocolError::InvalidRevision);
    }
    let configured_preference = DesktopColorSchemePreference::try_from(payload[8])?;
    let effective_brightness = DesktopThemeBrightness::try_from(payload[9])?;
    let portal_color_scheme = u32::from_le_bytes(
        payload[10..14]
            .try_into()
            .expect("validated portal value width"),
    );
    let accent_color = DesktopAccentColor::new(payload[14], payload[15], payload[16]);
    let shell = decode_shell_state(payload)?;
    let expected = DesktopThemeSnapshot::new(revision, configured_preference)
        .with_accent(accent_color)
        .with_shell(shell);
    if effective_brightness != expected.effective_brightness
        || portal_color_scheme != expected.portal_color_scheme
    {
        return Err(ProtocolError::InconsistentSnapshot);
    }
    Ok(ServerMessage::ThemeSnapshot(expected))
}

fn decode_shell_state(payload: &[u8]) -> Result<DesktopShellState, ProtocolError> {
    let presentation = DesktopPresentation::try_from(payload[17])?;
    let flags = payload[18];
    if flags & !SHELL_FLAGS != 0 || payload[19] != 0 || payload[22..24] != [0, 0] {
        return Err(ProtocolError::InvalidShellState);
    }
    let tablet_mode = flags & SHELL_FLAG_TABLET_MODE != 0;
    // Apps follow a tablet's shell only.
    if tablet_mode && presentation != DesktopPresentation::Tablet {
        return Err(ProtocolError::InconsistentSnapshot);
    }
    let milli = u16::from_le_bytes(
        payload[20..22]
            .try_into()
            .expect("validated text scale width"),
    );
    let text_scaling_milli = match milli {
        0 => None,
        milli if TEXT_SCALING_MILLI.contains(&milli) => Some(milli),
        milli => return Err(ProtocolError::InvalidTextScaling(milli)),
    };
    Ok(DesktopShellState {
        presentation,
        keyboard_attached: flags & SHELL_FLAG_KEYBOARD_ATTACHED != 0,
        tablet_mode,
        text_scaling_milli,
    })
}

fn encode_header(kind: u16, payload_bytes: usize) -> [u8; HEADER_BYTES] {
    let mut bytes = [0; HEADER_BYTES];
    bytes[..8].copy_from_slice(&MAGIC);
    bytes[8..10].copy_from_slice(&PROTOCOL_VERSION.to_le_bytes());
    bytes[10..12].copy_from_slice(&kind.to_le_bytes());
    bytes[12..16].copy_from_slice(
        &u32::try_from(payload_bytes)
            .expect("portal protocol payload length fits u32")
            .to_le_bytes(),
    );
    bytes
}

fn decode_header(bytes: &[u8]) -> Result<(u16, &[u8]), ProtocolError> {
    if bytes.len() < HEADER_BYTES {
        return Err(ProtocolError::Truncated(bytes.len()));
    }
    if bytes[..8] != MAGIC {
        return Err(ProtocolError::InvalidMagic);
    }
    let version = u16::from_le_bytes(bytes[8..10].try_into().expect("header version width"));
    if version != PROTOCOL_VERSION {
        return Err(ProtocolError::UnsupportedVersion(version));
    }
    let kind = u16::from_le_bytes(bytes[10..12].try_into().expect("header kind width"));
    let payload_bytes = u32::from_le_bytes(
        bytes[12..16]
            .try_into()
            .expect("header payload length width"),
    ) as usize;
    if payload_bytes > MAX_MESSAGE_BYTES - HEADER_BYTES
        || bytes.len() != HEADER_BYTES + payload_bytes
    {
        return Err(ProtocolError::InvalidPayloadLength(payload_bytes));
    }
    Ok((kind, &bytes[HEADER_BYTES..]))
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ProtocolError {
    Truncated(usize),
    InvalidMagic,
    UnsupportedVersion(u16),
    UnexpectedKind(u16),
    InvalidPayloadLength(usize),
    InvalidRevision,
    InvalidPreference(u8),
    InvalidBrightness(u8),
    InvalidPresentation(u8),
    InvalidShellState,
    InvalidTextScaling(u16),
    InconsistentSnapshot,
    InvalidDevices(u32),
    InvalidGrant(u8),
    InvalidInhibits(u32),
}

impl fmt::Display for ProtocolError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Truncated(length) => {
                write!(formatter, "truncated portal message ({length} bytes)")
            }
            Self::InvalidMagic => formatter.write_str("invalid portal message magic"),
            Self::UnsupportedVersion(version) => {
                write!(formatter, "unsupported portal protocol version {version}")
            }
            Self::UnexpectedKind(kind) => {
                write!(formatter, "unexpected portal message kind {kind}")
            }
            Self::InvalidPayloadLength(length) => {
                write!(formatter, "invalid portal payload length {length}")
            }
            Self::InvalidRevision => formatter.write_str("portal snapshot revision is zero"),
            Self::InvalidPreference(value) => {
                write!(formatter, "invalid color-scheme preference {value}")
            }
            Self::InvalidBrightness(value) => {
                write!(formatter, "invalid desktop brightness {value}")
            }
            Self::InvalidPresentation(value) => {
                write!(formatter, "invalid shell presentation {value}")
            }
            Self::InvalidShellState => formatter.write_str("invalid shell state flags"),
            Self::InvalidTextScaling(value) => {
                write!(formatter, "invalid text scale {value}/1000")
            }
            Self::InconsistentSnapshot => {
                formatter.write_str("portal snapshot derived values are inconsistent")
            }
            Self::InvalidDevices(devices) => {
                write!(formatter, "invalid EIS device set {devices:#x}")
            }
            Self::InvalidGrant(value) => write!(formatter, "invalid EIS grant {value}"),
            Self::InvalidInhibits(inhibits) => {
                write!(formatter, "invalid inhibitor set {inhibits:#x}")
            }
        }
    }
}

impl std::error::Error for ProtocolError {}

#[cfg(test)]
mod tests {
    use super::*;

    fn snapshot() -> DesktopThemeSnapshot {
        DesktopThemeSnapshot::new(7, DesktopColorSchemePreference::PreferDark)
            .with_accent(DesktopAccentColor::new(0x12, 0x34, 0x56))
    }

    fn round_trip(snapshot: DesktopThemeSnapshot) -> Result<ServerMessage, ProtocolError> {
        decode_server_message(&encode_server_message(ServerMessage::ThemeSnapshot(
            snapshot,
        )))
    }

    #[test]
    fn snapshots_carry_the_shell_state_both_ways() {
        let plain = snapshot();
        assert_eq!(round_trip(plain), Ok(ServerMessage::ThemeSnapshot(plain)));
        for shell in [
            DesktopShellState {
                presentation: DesktopPresentation::Tablet,
                keyboard_attached: false,
                tablet_mode: true,
                text_scaling_milli: Some(1150),
            },
            DesktopShellState {
                presentation: DesktopPresentation::Tablet,
                keyboard_attached: true,
                tablet_mode: false,
                text_scaling_milli: None,
            },
            DesktopShellState {
                presentation: DesktopPresentation::Desktop,
                keyboard_attached: true,
                tablet_mode: false,
                text_scaling_milli: Some(*TEXT_SCALING_MILLI.start()),
            },
        ] {
            let followed = plain.with_shell(shell);
            assert_eq!(
                round_trip(followed),
                Ok(ServerMessage::ThemeSnapshot(followed))
            );
        }
        let scaled = DesktopShellState {
            text_scaling_milli: Some(1250),
            ..DesktopShellState::default()
        };
        assert_eq!(scaled.text_scaling_factor(), Some(1.25));
        assert_eq!(DesktopShellState::default().text_scaling_factor(), None);
    }

    #[test]
    fn malformed_shell_state_is_rejected() {
        let bytes = encode_server_message(ServerMessage::ThemeSnapshot(snapshot()));
        let corrupt = |offset: usize, value: u8| {
            let mut bytes = bytes.clone();
            bytes[HEADER_BYTES + offset] = value;
            decode_server_message(&bytes)
        };
        assert_eq!(corrupt(17, 2), Err(ProtocolError::InvalidPresentation(2)));
        assert_eq!(corrupt(18, 4), Err(ProtocolError::InvalidShellState));
        assert_eq!(corrupt(19, 1), Err(ProtocolError::InvalidShellState));
        assert_eq!(corrupt(23, 1), Err(ProtocolError::InvalidShellState));
        // Touch layouts while the shell is a desktop's cannot be published.
        assert_eq!(
            corrupt(18, SHELL_FLAG_TABLET_MODE),
            Err(ProtocolError::InconsistentSnapshot)
        );
        let mut scale = bytes;
        for milli in [499u16, 3001] {
            scale[HEADER_BYTES + 20..HEADER_BYTES + 22].copy_from_slice(&milli.to_le_bytes());
            assert_eq!(
                decode_server_message(&scale),
                Err(ProtocolError::InvalidTextScaling(milli))
            );
        }
    }

    #[test]
    fn every_message_round_trips() {
        for message in [
            ClientMessage::Hello,
            ClientMessage::ConnectEis {
                request: 7,
                devices: EIS_DEVICE_KEYBOARD | EIS_DEVICE_POINTER,
            },
            ClientMessage::CloseEis { request: 7 },
            ClientMessage::Inhibit { inhibits: 0 },
            ClientMessage::Inhibit {
                inhibits: INHIBIT_IDLE | INHIBIT_SUSPEND,
            },
            ClientMessage::UserActivity,
        ] {
            assert_eq!(
                decode_client_message(&encode_client_message(message)),
                Ok(message)
            );
        }
        let snapshot = DesktopThemeSnapshot::new(3, DesktopColorSchemePreference::PreferLight)
            .with_accent(DesktopAccentColor::new(1, 2, 3));
        for message in [
            ServerMessage::ThemeSnapshot(snapshot),
            ServerMessage::EisContext {
                request: u32::MAX,
                granted: true,
            },
            ServerMessage::EisContext {
                request: 0,
                granted: false,
            },
        ] {
            let bytes = encode_server_message(message);
            assert!(bytes.len() <= MAX_MESSAGE_BYTES);
            assert_eq!(decode_server_message(&bytes), Ok(message));
        }
    }

    #[test]
    fn an_eis_request_names_known_devices() {
        for devices in [0, 8, EIS_DEVICE_KEYBOARD | 16] {
            let bytes = encode_client_message(ClientMessage::ConnectEis {
                request: 1,
                devices,
            });
            assert_eq!(
                decode_client_message(&bytes),
                Err(ProtocolError::InvalidDevices(devices))
            );
        }
    }

    #[test]
    fn a_peer_of_the_previous_protocol_is_refused() {
        let mut bytes = encode_server_message(ServerMessage::ThemeSnapshot(snapshot()));
        bytes[8..10].copy_from_slice(&3u16.to_le_bytes());
        assert_eq!(
            decode_server_message(&bytes),
            Err(ProtocolError::UnsupportedVersion(3))
        );
    }

    #[test]
    fn an_inhibit_names_known_bits() {
        let bytes = encode_client_message(ClientMessage::Inhibit { inhibits: 4 });
        assert_eq!(
            decode_client_message(&bytes),
            Err(ProtocolError::InvalidInhibits(4))
        );
    }

    #[test]
    fn an_older_peer_is_refused() {
        let mut bytes = encode_client_message(ClientMessage::Hello);
        bytes[8..10].copy_from_slice(&3u16.to_le_bytes());
        assert_eq!(
            decode_client_message(&bytes),
            Err(ProtocolError::UnsupportedVersion(3))
        );
    }
}
