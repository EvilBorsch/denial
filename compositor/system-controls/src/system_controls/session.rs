use super::*;
use futures_lite::{StreamExt, future};
use std::fs::OpenOptions;
use std::io::Write;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::sync::atomic::{AtomicU64, Ordering};

const SUSPEND_MODE_DIRECTORY: &str = "denial";
const SLEEP_MONITOR_RECONNECT_DELAY: Duration = Duration::from_secs(2);
const LOGIND: &str = "org.freedesktop.login1";
const LOGIND_PATH: &str = "/org/freedesktop/login1";
const LOGIND_MANAGER: &str = "org.freedesktop.login1.Manager";
const UPOWER: &str = "org.freedesktop.UPower";
const UPOWER_PATH: &str = "/org/freedesktop/UPower";
/// A sleep shorter than this did not happen. The two clocks that measure it
/// are read one after the other, so they never agree to the nanosecond.
const MIN_SLEEP: Duration = Duration::from_millis(100);
/// logind's `Inhibit` arguments for the lid switch: what, who, why, mode.
/// Only the lid's own handling is blocked, never `sleep`, so a suspend asked
/// for any other way still happens.
const LID_SWITCH_INHIBITOR: (&str, &str, &str, &str) = (
    "handle-lid-switch",
    "Denial",
    "Stay awake is on: closing the cover keeps the screen on",
    "block",
);
static SUSPEND_MODE_TEMP_SEQUENCE: AtomicU64 = AtomicU64::new(0);

pub(super) async fn run_session_worker(commands: async_channel::Receiver<SessionCommand>) {
    while let Ok(command) = commands.recv().await {
        match command {
            SessionCommand::SetSuspendMode(mode) => {
                if let Err(error) = synchronize_suspend_mode(mode) {
                    warn!(%error, "could not publish the selected suspend mode");
                }
            }
            SessionCommand::Power {
                action,
                interactive,
            } => {
                // Spawn power requests independently on the shared async
                // executor so an interactive polkit wait never delays suspend
                // mode updates or shutdown cleanup.
                let spawned = denial_platform::services::spawn(async move {
                    if let Err(error) = perform_power_action(action, interactive).await {
                        warn!(%error, ?action, "system power action failed");
                    }
                });
                match spawned {
                    Ok(task) => task.detach(),
                    Err(error) => warn!(%error, ?action, "could not schedule system power action"),
                }
            }
            SessionCommand::Stop => break,
        }
    }
    if let Err(error) = remove_suspend_mode_marker() {
        warn!(%error, "could not remove the suspend mode marker");
    }
}

pub(super) async fn run_sleep_monitor(shared: Arc<SleepMonitorShared>) {
    let mut sleep_in_progress = None;
    while !shared.stopping() {
        if let Err(error) = monitor_sleep_transitions(&shared, &mut sleep_in_progress).await
            && !shared.stopping()
        {
            warn!(%error, "logind sleep monitoring is unavailable; retrying");
        }
        shared.release_delay_inhibitor();
        shared.release_shutdown_delay_inhibitor();
        shared.release_power_key_inhibitor();
        // The lid switch inhibitor stays: logind keeps an inhibitor's
        // pipe across its own restart, and letting go while the cover is
        // closed would have logind suspend at once. The next connection
        // takes it only if it is not held.
        //
        // Without logind nobody holds an inhibitor; the next connection
        // reads them again.
        shared.set_blocks(LogindBlocks::default());
        shared.set_logind_lid_closed(None);
        // Nor is line power known: a suspend the system does not take is
        // asked for again after each timeout, as on battery.
        shared.set_line_power(false);
        future::race(shared.stopped(), async {
            async_io::Timer::after(SLEEP_MONITOR_RECONNECT_DELAY).await;
        })
        .await;
    }
}

/// What wakes the logind monitor.
enum ManagerEvent {
    Sleep(Option<zbus::Message>),
    Shutdown(Option<zbus::Message>),
    Properties(Option<zbus::Message>),
    /// The compositor changed whether it wants the lid switch.
    LidSwitch,
    /// UPower's properties changed, or UPower came or went: false when its
    /// signals ended.
    LinePower(bool),
    Stop,
}

/// Follows logind's sleep/shutdown transitions, block inhibitors and lid, and
/// UPower's line power. `sleep_in_progress` holds, while logind sleeps, how
/// long the system had been suspended since boot when the sleep began, across
/// reconnections.
async fn monitor_sleep_transitions(
    shared: &Arc<SleepMonitorShared>,
    sleep_in_progress: &mut Option<Duration>,
) -> Result<(), String> {
    let connection = denial_platform::bus::system()
        .await
        .map_err(|error| format!("could not connect to the system bus: {error}"))?;
    let manager = zbus::proxy::Builder::<zbus::Proxy<'_>>::new(&connection)
        .destination(LOGIND)
        .and_then(|builder| builder.path(LOGIND_PATH))
        .and_then(|builder| builder.interface(LOGIND_MANAGER))
        .map_err(|error| format!("could not open the logind manager: {error}"))?
        .cache_properties(zbus::proxy::CacheProperties::No)
        .build()
        .await
        .map_err(|error| format!("could not open the logind manager: {error}"))?;
    let properties = zbus::proxy::Builder::<zbus::Proxy<'_>>::new(&connection)
        .destination(LOGIND)
        .and_then(|builder| builder.path(LOGIND_PATH))
        .and_then(|builder| builder.interface("org.freedesktop.DBus.Properties"))
        .map_err(|error| format!("could not open the logind manager properties: {error}"))?
        .cache_properties(zbus::proxy::CacheProperties::No)
        .build()
        .await
        .map_err(|error| format!("could not open the logind manager properties: {error}"))?;
    if let Err(error) = acquire_power_key_inhibitor(&manager, shared).await {
        warn!(%error, "could not acquire the logind power-key inhibitor");
    }
    synchronize_lid_switch_inhibitor(&manager, shared).await;
    let mut signals = manager
        .receive_signal("PrepareForSleep")
        .await
        .map_err(|error| format!("could not subscribe to PrepareForSleep: {error}"))?;
    if let Err(error) = acquire_sleep_delay(&manager, shared).await {
        warn!(%error, "could not acquire the logind sleep delay inhibitor");
    }
    if let Some(suspended) = *sleep_in_progress
        && !manager
            .get_property::<bool>("PreparingForSleep")
            .await
            .map_err(|error| {
                format!("could not read PreparingForSleep after reconnecting: {error}")
            })?
    {
        *sleep_in_progress = None;
        shared.publish(SleepTransition::Resumed {
            slept: time_suspended() >= suspended + MIN_SLEEP,
        });
    }
    let mut shutdown_signals = manager
        .receive_signal("PrepareForShutdown")
        .await
        .map_err(|error| format!("could not subscribe to PrepareForShutdown: {error}"))?;
    if let Err(error) = acquire_shutdown_delay(&manager, shared).await {
        warn!(%error, "could not acquire the logind shutdown delay inhibitor");
    }
    // logind announces every change of its block inhibitors as a change of
    // BlockInhibited. Subscribe before the first read, so that no change
    // falls between the two. Sleep preparation works without either.
    let mut changes = match properties.receive_signal("PropertiesChanged").await {
        Ok(changes) => {
            refresh_blocks(&properties, shared).await;
            refresh_lid_closed(&properties, shared).await;
            Some(changes)
        }
        Err(error) => {
            warn!(%error, "could not follow logind's block inhibitors");
            None
        }
    };
    // UPower says whether the system runs on line power, where a suspend the
    // system did not take waits instead of being asked for again. Without
    // UPower the idle policy takes the battery and goes on as before.
    let upower = zbus::Proxy::new(
        &connection,
        UPOWER,
        UPOWER_PATH,
        "org.freedesktop.DBus.Properties",
    )
    .await
    .map_err(|error| format!("could not open UPower's properties: {error}"))?;
    let mut line_power = match (
        upower.receive_signal("PropertiesChanged").await,
        upower.receive_owner_changed().await,
    ) {
        (Ok(changes), Ok(owners)) => {
            refresh_line_power(&upower, shared).await;
            Some((changes, owners))
        }
        (Err(error), _) | (_, Err(error)) => {
            warn!(%error, "could not follow UPower's line power");
            None
        }
    };

    loop {
        if shared.stopping() {
            return Ok(());
        }
        let event = future::race(
            future::race(
                future::race(
                    future::race(
                        async { ManagerEvent::Sleep(signals.next().await) },
                        async { ManagerEvent::Shutdown(shutdown_signals.next().await) },
                    ),
                    async {
                        match changes.as_mut() {
                            Some(changes) => ManagerEvent::Properties(changes.next().await),
                            None => future::pending().await,
                        }
                    },
                ),
                future::race(
                    async {
                        shared.lid_switch_wake.wait().await;
                        ManagerEvent::LidSwitch
                    },
                    async {
                        match line_power.as_mut() {
                            Some((changes, owners)) => ManagerEvent::LinePower(
                                future::race(async { changes.next().await.is_some() }, async {
                                    owners.next().await.is_some()
                                })
                                .await,
                            ),
                            None => future::pending().await,
                        }
                    },
                ),
            ),
            async {
                shared.stopped().await;
                ManagerEvent::Stop
            },
        )
        .await;
        let message = match event {
            ManagerEvent::Stop => return Ok(()),
            ManagerEvent::LidSwitch => {
                synchronize_lid_switch_inhibitor(&manager, shared).await;
                continue;
            }
            ManagerEvent::LinePower(following) => {
                if !following {
                    return Err("UPower signal stream ended".to_owned());
                }
                refresh_line_power(&upower, shared).await;
                continue;
            }
            ManagerEvent::Properties(change) => {
                let change =
                    change.ok_or_else(|| "logind property change stream ended".to_owned())?;
                if changes_block_inhibitors(&change) {
                    refresh_blocks(&properties, shared).await;
                }
                if changes_lid_closed(&change) {
                    refresh_lid_closed(&properties, shared).await;
                }
                continue;
            }
            ManagerEvent::Shutdown(message) => {
                let message =
                    message.ok_or_else(|| "PrepareForShutdown stream ended".to_owned())?;
                let preparing = message
                    .body()
                    .deserialize::<bool>()
                    .map_err(|error| format!("could not decode PrepareForShutdown: {error}"))?;
                if preparing {
                    info!("logind is about to power off or reboot");
                    shared.publish(SleepTransition::ShuttingDown);
                } else if let Err(error) = acquire_shutdown_delay(&manager, shared).await {
                    // A cancelled shutdown: be ready for the next one.
                    warn!(%error, "could not reacquire the logind shutdown delay inhibitor");
                }
                continue;
            }
            ManagerEvent::Sleep(message) => message,
        };
        let message = message.ok_or_else(|| "PrepareForSleep stream ended".to_owned())?;
        let preparing = message
            .body()
            .deserialize::<bool>()
            .map_err(|error| format!("could not decode PrepareForSleep: {error}"))?;
        if preparing {
            // Read before the compositor hears of the sleep: Denial's delay
            // inhibitor, let go only after that, holds the sleep until then.
            *sleep_in_progress = Some(time_suspended());
            shared.publish(SleepTransition::Preparing);
            info!("logind requested sleep preparation");
        } else {
            // A sleep that began before this connection counts as slept, as
            // before.
            let slept = sleep_in_progress
                .take()
                .is_none_or(|suspended| time_suspended() >= suspended + MIN_SLEEP);
            // Arm the next cycle before publishing resume. The compositor may
            // finish processing this event immediately and must not release
            // the newly acquired inhibitor as if it belonged to the old one.
            if let Err(error) = acquire_sleep_delay(&manager, shared).await {
                warn!(%error, "could not reacquire the logind sleep delay inhibitor");
            }
            shared.publish(SleepTransition::Resumed { slept });
            info!(slept, "logind completed the sleep transition");
        }
    }
}

/// How long the system has been suspended since boot. CLOCK_BOOTTIME counts
/// on while the system is suspended, CLOCK_MONOTONIC does not, so only a
/// suspend the kernel went through adds to it: logind reports a sleep the
/// kernel refused, or that failed, as it reports one that happened.
fn time_suspended() -> Duration {
    denial_platform::time_suspended()
}

/// Publishes whether the system runs on line power: UPower's `OnBattery`
/// is false. Without UPower the system counts as on battery.
async fn refresh_line_power(upower: &zbus::Proxy<'_>, shared: &SleepMonitorShared) {
    let on_battery = upower
        .call::<_, _, zbus::zvariant::OwnedValue>("Get", &(UPOWER, "OnBattery"))
        .await
        .map_err(|error| error.to_string())
        .and_then(|value| bool::try_from(value).map_err(|error| error.to_string()));
    match on_battery {
        Ok(on_battery) => shared.set_line_power(!on_battery),
        Err(error) => {
            warn!(%error, "could not read UPower's OnBattery");
            shared.set_line_power(false);
        }
    }
}

/// Whether a PropertiesChanged signal of logind's object concerns its block
/// inhibitors.
fn changes_block_inhibitors(message: &zbus::Message) -> bool {
    let Ok((interface, changed, invalidated)) = message.body().deserialize::<(
        String,
        std::collections::HashMap<String, zbus::zvariant::OwnedValue>,
        Vec<String>,
    )>() else {
        return false;
    };
    interface == LOGIND_MANAGER
        && changed
            .keys()
            .map(String::as_str)
            .chain(invalidated.iter().map(String::as_str))
            .any(names_block_inhibitors)
}

fn names_block_inhibitors(property: &str) -> bool {
    matches!(property, "BlockInhibited" | "BlockWeakInhibited")
}

/// Whether a PropertiesChanged signal of logind's object concerns `LidClosed`.
fn changes_lid_closed(message: &zbus::Message) -> bool {
    let Ok((interface, changed, invalidated)) = message.body().deserialize::<(
        String,
        std::collections::HashMap<String, zbus::zvariant::OwnedValue>,
        Vec<String>,
    )>() else {
        return false;
    };
    interface == LOGIND_MANAGER
        && changed
            .keys()
            .map(String::as_str)
            .chain(invalidated.iter().map(String::as_str))
            .any(|property| property == "LidClosed")
}

async fn refresh_lid_closed(properties: &zbus::Proxy<'_>, shared: &SleepMonitorShared) {
    match read_lid_closed(properties).await {
        Ok(closed) => shared.set_logind_lid_closed(Some(closed)),
        Err(error) => warn!(%error, "could not read logind LidClosed"),
    }
}

async fn read_lid_closed(properties: &zbus::Proxy<'_>) -> Result<bool, String> {
    let value: zbus::zvariant::OwnedValue = properties
        .call("Get", &(LOGIND_MANAGER, "LidClosed"))
        .await
        .map_err(|error| error.to_string())?;
    bool::try_from(value).map_err(|error| error.to_string())
}

/// Publishes logind's block inhibitors as they are now. A failed read keeps
/// what was known.
async fn refresh_blocks(properties: &zbus::Proxy<'_>, shared: &SleepMonitorShared) {
    match read_blocks(properties).await {
        Ok(blocks) => shared.set_blocks(blocks),
        Err(error) => warn!(%error, "could not read logind's block inhibitors"),
    }
}

/// Reads logind's block inhibitors afresh. BlockWeakInhibited is newer than
/// BlockInhibited (systemd 257); without it, there are no weak blocks.
async fn read_blocks(properties: &zbus::Proxy<'_>) -> Result<LogindBlocks, String> {
    let strong = read_inhibited(properties, "BlockInhibited")
        .await
        .map_err(|error| format!("could not read logind BlockInhibited: {error}"))?;
    let weak = read_inhibited(properties, "BlockWeakInhibited")
        .await
        .unwrap_or_default();
    Ok(LogindBlocks::parse(&strong).union(LogindBlocks::parse(&weak)))
}

async fn read_inhibited(properties: &zbus::Proxy<'_>, name: &str) -> Result<String, String> {
    let value: zbus::zvariant::OwnedValue = properties
        .call("Get", &(LOGIND_MANAGER, name))
        .await
        .map_err(|error| error.to_string())?;
    String::try_from(value).map_err(|error| error.to_string())
}

async fn acquire_sleep_delay(
    manager: &zbus::Proxy<'_>,
    shared: &SleepMonitorShared,
) -> Result<(), String> {
    let inhibitor: zbus::zvariant::OwnedFd = manager
        .call(
            "Inhibit",
            &(
                "sleep",
                "Denial",
                "Secure the compositor session before system sleep",
                "delay",
            ),
        )
        .await
        .map_err(|error| format!("logind Inhibit failed: {error}"))?;
    shared.install_delay_inhibitor(inhibitor.into());
    Ok(())
}

async fn acquire_shutdown_delay(
    manager: &zbus::Proxy<'_>,
    shared: &SleepMonitorShared,
) -> Result<(), String> {
    let inhibitor: zbus::zvariant::OwnedFd = manager
        .call(
            "Inhibit",
            &(
                "shutdown",
                "Denial",
                "Let apps quit while their display is still there",
                "delay",
            ),
        )
        .await
        .map_err(|error| format!("logind Inhibit failed: {error}"))?;
    shared.install_shutdown_delay_inhibitor(inhibitor.into());
    Ok(())
}

async fn acquire_power_key_inhibitor(
    manager: &zbus::Proxy<'_>,
    shared: &SleepMonitorShared,
) -> Result<(), String> {
    let inhibitor: zbus::zvariant::OwnedFd = manager
        .call(
            "Inhibit",
            &(
                "handle-power-key",
                "Denial",
                "Handle the physical power button through Denial settings",
                "block",
            ),
        )
        .await
        .map_err(|error| format!("logind power-key Inhibit failed: {error}"))?;
    shared.install_power_key_inhibitor(inhibitor.into());
    Ok(())
}

/// Takes logind's lid switch handling if the compositor wants it and it is
/// not held. Letting go needs no logind call and happened already, on the
/// compositor's side. A refused or failed `Inhibit` is tried again on the
/// next change of the setting or the next connection to logind.
async fn synchronize_lid_switch_inhibitor(manager: &zbus::Proxy<'_>, shared: &SleepMonitorShared) {
    if !shared.lid_switch_wanted() || shared.lid_switch_held() {
        return;
    }
    let inhibitor = manager
        .call::<_, _, zbus::zvariant::OwnedFd>("Inhibit", &LID_SWITCH_INHIBITOR)
        .await;
    match inhibitor {
        Ok(inhibitor) => {
            if shared.install_lid_switch_inhibitor(inhibitor.into()) {
                info!("holding logind's lid switch: closing the cover no longer suspends");
            }
        }
        Err(error) => warn!(%error, "logind lid-switch Inhibit failed"),
    }
}

fn synchronize_suspend_mode(mode: crate::idle_policy::SuspendMode) -> Result<(), String> {
    let path = suspend_mode_path()?;
    synchronize_suspend_mode_at(&path, mode)
}

fn remove_suspend_mode_marker() -> Result<(), String> {
    let path = suspend_mode_path()?;
    remove_suspend_mode_marker_at(&path)
}

fn suspend_mode_path() -> Result<PathBuf, String> {
    let runtime = std::env::var_os("XDG_RUNTIME_DIR")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .ok_or_else(|| "XDG_RUNTIME_DIR is required for suspend mode selection".to_owned())?;
    if !runtime.is_absolute() {
        return Err("XDG_RUNTIME_DIR must be absolute for suspend mode selection".to_owned());
    }
    let session = std::env::var("XDG_SESSION_ID")
        .map_err(|_| "XDG_SESSION_ID is required for suspend mode selection".to_owned())?;
    if session.is_empty()
        || !session
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_')
    {
        return Err("XDG_SESSION_ID is invalid for suspend mode selection".to_owned());
    }
    Ok(runtime
        .join(SUSPEND_MODE_DIRECTORY)
        .join(format!("suspend-mode-{session}")))
}

fn synchronize_suspend_mode_at(
    path: &Path,
    mode: crate::idle_policy::SuspendMode,
) -> Result<(), String> {
    let Some(value) = mode.kernel_value() else {
        return remove_suspend_mode_marker_at(path);
    };
    let parent = path
        .parent()
        .ok_or_else(|| "suspend mode marker has no parent directory".to_owned())?;
    match fs::symlink_metadata(parent) {
        Ok(metadata) if metadata.file_type().is_dir() => {}
        Ok(_) => {
            return Err(format!(
                "suspend mode marker parent {} is not a directory",
                parent.display()
            ));
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            fs::create_dir(parent).map_err(|error| {
                format!(
                    "could not create suspend mode marker directory {}: {error}",
                    parent.display()
                )
            })?
        }
        Err(error) => {
            return Err(format!(
                "could not inspect suspend mode marker directory {}: {error}",
                parent.display()
            ));
        }
    }
    fs::set_permissions(parent, fs::Permissions::from_mode(0o700)).map_err(|error| {
        format!(
            "could not secure suspend mode marker directory {}: {error}",
            parent.display()
        )
    })?;
    if fs::symlink_metadata(path).is_ok_and(|metadata| metadata.file_type().is_dir()) {
        return Err(format!(
            "suspend mode marker {} is a directory",
            path.display()
        ));
    }
    let sequence = SUSPEND_MODE_TEMP_SEQUENCE.fetch_add(1, Ordering::Relaxed);
    let temporary = parent.join(format!(
        ".suspend-mode-{}-{sequence}.tmp",
        std::process::id()
    ));
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&temporary)
        .map_err(|error| {
            format!(
                "could not create temporary suspend mode marker {}: {error}",
                temporary.display()
            )
        })?;
    let result = (|| -> io::Result<()> {
        writeln!(file, "{value}")?;
        file.sync_data()?;
        fs::rename(&temporary, path)
    })();
    if let Err(error) = result {
        let _ = fs::remove_file(&temporary);
        return Err(format!(
            "could not commit suspend mode marker {}: {error}",
            path.display()
        ));
    }
    Ok(())
}

fn remove_suspend_mode_marker_at(path: &Path) -> Result<(), String> {
    match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.file_type().is_dir() => Err(format!(
            "suspend mode marker {} is a directory",
            path.display()
        )),
        Ok(_) => fs::remove_file(path).map_err(|error| {
            format!(
                "could not remove suspend mode marker {}: {error}",
                path.display()
            )
        }),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(format!(
            "could not inspect suspend mode marker {}: {error}",
            path.display()
        )),
    }
}

async fn perform_power_action(
    action: crate::idle_policy::PowerButtonAction,
    interactive: bool,
) -> Result<(), String> {
    let method = action
        .logind_method()
        .ok_or_else(|| "DPMS is not a logind power action".to_owned())?;
    let connection = denial_platform::bus::system()
        .await
        .map_err(|error| format!("could not connect to the system bus: {error}"))?;
    if interactive {
        // An interactive logind action may wait for a polkit prompt longer than
        // the shared bus method timeout. Send the call and match its reply
        // serial directly so it still reuses the shared system connection.
        let mut builder = zbus::Message::method_call("/org/freedesktop/login1", method)
            .and_then(|builder| builder.destination("org.freedesktop.login1"))
            .and_then(|builder| builder.interface("org.freedesktop.login1.Manager"))
            .map_err(|error| format!("could not build logind {method} call: {error}"))?;
        if let Some(sender) = connection.unique_name() {
            builder = builder
                .sender(sender)
                .map_err(|error| format!("could not build logind {method} call: {error}"))?;
        }
        let request = builder
            .build(&interactive)
            .map_err(|error| format!("could not build logind {method} call: {error}"))?;
        let serial = request.primary_header().serial_num();
        let mut replies = zbus::MessageStream::from(&connection);
        connection
            .send(&request)
            .await
            .map_err(|error| format!("logind {method} failed: {error}"))?;
        loop {
            let message = replies
                .next()
                .await
                .ok_or_else(|| format!("logind {method} failed: system bus closed"))?
                .map_err(|error| format!("logind {method} failed: {error}"))?;
            if message.header().reply_serial() != Some(serial) {
                continue;
            }
            match message.message_type() {
                zbus::message::Type::MethodReturn => return Ok(()),
                zbus::message::Type::Error => {
                    let error: zbus::Error = message.into();
                    return Err(format!("logind {method} failed: {error}"));
                }
                _ => continue,
            }
        }
    }
    let manager = zbus::proxy::Builder::<zbus::Proxy<'_>>::new(&connection)
        .destination("org.freedesktop.login1")
        .and_then(|builder| builder.path("/org/freedesktop/login1"))
        .and_then(|builder| builder.interface("org.freedesktop.login1.Manager"))
        .map_err(|error| format!("could not open the logind manager: {error}"))?
        .cache_properties(zbus::proxy::CacheProperties::No)
        .build()
        .await
        .map_err(|error| format!("could not open the logind manager: {error}"))?;
    let _: () = manager
        .call(method, &interactive)
        .await
        .map_err(|error| format!("logind {method} failed: {error}"))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_lid_switch_inhibitor_blocks_only_the_lid_handling() {
        let (what, who, _, mode) = LID_SWITCH_INHIBITOR;
        assert_eq!(what, "handle-lid-switch");
        assert_eq!(who, "Denial");
        assert_eq!(mode, "block");
        // A suspend from the power menu or the idle timeout is not held off,
        // and Denial's own idle policy does not count it as a block.
        assert_eq!(LogindBlocks::parse(what), LogindBlocks::default());
    }

    #[test]
    fn only_block_inhibitor_properties_wake_a_reread() {
        assert!(names_block_inhibitors("BlockInhibited"));
        assert!(names_block_inhibitors("BlockWeakInhibited"));
        // Denial's own sleep delay comes and goes with every suspend.
        assert!(!names_block_inhibitors("DelayInhibited"));
        assert!(!names_block_inhibitors("IdleHint"));
    }

    #[test]
    fn explicit_suspend_mode_is_published_and_system_default_removes_it() {
        let root = std::env::temp_dir().join(format!(
            "denial-suspend-mode-{}-{}",
            std::process::id(),
            SUSPEND_MODE_TEMP_SEQUENCE.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir(&root).unwrap();
        let marker = root.join("denial/suspend-mode-test");

        synchronize_suspend_mode_at(&marker, crate::idle_policy::SuspendMode::Deep).unwrap();
        assert_eq!(fs::read_to_string(&marker).unwrap(), "deep\n");
        assert_eq!(
            fs::metadata(marker.parent().unwrap())
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o700
        );

        synchronize_suspend_mode_at(&marker, crate::idle_policy::SuspendMode::SystemDefault)
            .unwrap();
        assert!(!marker.exists());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn block_inhibited_tokens_match_sleep_exactly() {
        let holds_sleep = |inhibited| LogindBlocks::parse(inhibited).sleep;
        assert!(!holds_sleep(""));
        assert!(!holds_sleep("handle-power-key"));
        assert!(!holds_sleep("handle-suspend-key"));
        assert!(!holds_sleep("shutdown:idle:sleep-mode"));
        assert!(holds_sleep("sleep"));
        assert!(holds_sleep("shutdown:sleep:idle"));
        assert!(holds_sleep("handle-power-key:sleep"));
    }
}
