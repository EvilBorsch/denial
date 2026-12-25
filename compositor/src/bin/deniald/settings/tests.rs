use super::*;
use std::os::unix::fs::symlink;

struct TemporaryDirectory(PathBuf);

impl TemporaryDirectory {
    fn new(label: &str) -> Self {
        let sequence = SETTINGS_TEMP_SEQUENCE.fetch_add(1, Ordering::Relaxed);
        let path =
            std::env::temp_dir().join(format!("denial-{label}-{}-{sequence}", std::process::id()));
        fs::create_dir(&path).expect("create temporary directory");
        Self(path)
    }

    fn settings_path(&self) -> PathBuf {
        self.0.join("denial/settings.json")
    }
}

impl Drop for TemporaryDirectory {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn shell_document(value: Value) -> String {
    let mut document = value
        .as_object()
        .cloned()
        .expect("test shell document must be an object");
    if let Some(appearance) = document
        .get_mut("appearance")
        .and_then(Value::as_object_mut)
    {
        appearance
            .entry("allowClientCursorSurfaces")
            .or_insert(Value::Bool(true));
        appearance
            .entry("cursorSize")
            .or_insert(Value::from(DEFAULT_CURSOR_SIZE));
    }
    let layout = document
        .entry("layout")
        .or_insert_with(|| Value::Object(Map::new()))
        .as_object_mut()
        .expect("test shell layout must be an object");
    layout
        .entry("scrollingLayoutPreserveSwapSizes")
        .or_insert(Value::Bool(true));
    layout
        .entry("windowLayout")
        .or_insert_with(|| Value::String("stacking".to_owned()));
    layout
        .entry("scrollingLayoutWheelSpeed")
        .or_insert(Value::from(DEFAULT_SCROLLING_LAYOUT_WHEEL_SPEED));
    layout
        .entry("scrollingLayoutWheelUpDirection")
        .or_insert_with(|| Value::String("left".to_owned()));
    layout
        .entry("workspacesEnabled")
        .or_insert(Value::Bool(false));
    layout
        .entry("workspaceCount")
        .or_insert(Value::from(DEFAULT_WORKSPACE_COUNT));
    layout
        .entry("workspaceSwitchingOrientation")
        .or_insert_with(|| Value::String("horizontal".to_owned()));
    document.insert("version".to_owned(), Value::from(SETTINGS_SCHEMA_VERSION));
    serde_json::to_string(&document).expect("test shell document serializes")
}

#[test]
fn migrates_idle_timeouts_from_minutes_to_seconds() {
    let temporary = TemporaryDirectory::new("settings-idle-seconds");
    let path = temporary.settings_path();
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(
        &path,
        br#"{"version":29,"power":{"idleDpmsEnabled":true,"idleDpmsTimeoutMinutes":2,"idleLockTimeoutMinutes":16}}"#,
    )
    .unwrap();

    let manager = SettingsManager::load_path(path).unwrap();
    let document: Value = serde_json::from_str(&manager.document_json().unwrap()).unwrap();
    let power = document["power"].as_object().unwrap();
    assert_eq!(power["idleDpmsTimeoutSeconds"], 120);
    assert_eq!(power["idleLockTimeoutSeconds"], 960);
    assert_eq!(power["idleDpmsEnabled"], true);
    assert!(!power.contains_key("idleDpmsTimeoutMinutes"));
    assert!(!power.contains_key("idleLockTimeoutMinutes"));
    assert!(!power.contains_key("idleSuspendTimeoutSeconds"));
}

#[test]
fn migrates_existing_shell_document_without_losing_sections() {
    let temporary = TemporaryDirectory::new("settings-migrate");
    let path = temporary.settings_path();
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(&path, br#"{"version":7,"appearance":{"windowRadius":31}}"#).unwrap();

    let manager = SettingsManager::load_path(path.clone()).unwrap();
    assert_eq!(manager.revision(), 1);
    assert_eq!(manager.keyboard(), &KeyboardSettings::default());
    assert_eq!(manager.mouse(), &MouseSettings::default());
    assert_eq!(manager.touchpad(), &TouchpadSettings::default());
    let document: Value = serde_json::from_str(&manager.document_json().unwrap()).unwrap();
    assert_eq!(document["version"], SETTINGS_SCHEMA_VERSION);
    assert_eq!(document["appearance"]["windowRadius"], 31);
    assert_eq!(
        document["appearance"]["colorSchemePreference"],
        "preferDark"
    );
    assert_eq!(document["appearance"]["allowClientCursorSurfaces"], true);
    assert_eq!(document["appearance"]["cursorSize"], DEFAULT_CURSOR_SIZE);
    assert_eq!(document["layout"]["windowLayout"], "stacking");
    assert_eq!(document["layout"]["scrollingLayoutPreserveSwapSizes"], true);
    assert_eq!(
        document["layout"]["scrollingLayoutWheelSpeed"],
        DEFAULT_SCROLLING_LAYOUT_WHEEL_SPEED
    );
    assert_eq!(
        document["layout"]["scrollingLayoutWheelUpDirection"],
        "left"
    );
    assert_eq!(document["layout"]["workspacesEnabled"], true);
    assert_eq!(document["layout"]["workspaceCount"], 4);
    assert_eq!(
        document["layout"]["workspaceSwitchingOrientation"],
        "horizontal"
    );
    assert_eq!(manager.workspace_settings(), WorkspaceSettings::default());
    assert_eq!(manager.window_layout_kind(), WindowLayoutKind::Stacking);
    assert!(manager.allow_client_cursor_surfaces());
    assert_eq!(
        manager.theme_snapshot(),
        DesktopThemeSnapshot::new(manager.revision(), DesktopColorSchemePreference::PreferDark,)
    );
    assert!(document.get("keyboard").is_some());
    assert!(document.get("mouse").is_some());
    assert!(document.get("touchpad").is_some());
    assert_eq!(
        document["applicationEnvironment"],
        serde_json::json!({"default": {}, "applications": {}})
    );
    assert_eq!(
        fs::metadata(path).unwrap().permissions().mode() & 0o777,
        0o600
    );
}

#[test]
fn malformed_document_is_never_overwritten_during_startup() {
    let temporary = TemporaryDirectory::new("settings-malformed");
    let path = temporary.settings_path();
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    let malformed = b"{ this is not settings JSON\n";
    fs::write(&path, malformed).unwrap();

    let manager = SettingsManager::load_path(path.clone()).unwrap();
    assert_eq!(manager.keyboard(), &KeyboardSettings::default());
    assert_eq!(manager.mouse(), &MouseSettings::default());
    assert_eq!(manager.touchpad(), &TouchpadSettings::default());
    assert_eq!(fs::read(path).unwrap(), malformed);
}

#[test]
fn shell_update_preserves_native_keyboard_and_checks_revision() {
    let temporary = TemporaryDirectory::new("settings-shell-update");
    let mut manager = SettingsManager::load_path(temporary.settings_path()).unwrap();
    let configured = KeyboardSettings {
        layouts: vec![KeyboardLayout {
            layout: "de".to_owned(),
            variant: "nodeadkeys".to_owned(),
        }],
        options: vec!["compose:menu".to_owned()],
        repeat_delay_ms: 450,
        repeat_rate_hz: 30,
    };
    let update = manager
        .prepare_keyboard_update(manager.revision(), configured.clone())
        .unwrap();
    manager.commit(update).unwrap();
    let configured_mouse = MouseSettings {
        speed: 0.35,
        acceleration_enabled: false,
        natural_scroll_enabled: true,
    };
    let update = manager
        .prepare_mouse_update(manager.revision(), configured_mouse.clone())
        .unwrap();
    manager.commit(update).unwrap();
    let old_revision = manager.revision();
    let shell_update = shell_document(serde_json::json!({
        "appearance": {
            "colorSchemePreference": "preferLight",
            "allowClientCursorSurfaces": false,
            "cursorSize": 48
        },
        "applicationEnvironment": {
            "default": {"MOZ_ENABLE_WAYLAND": "1", "DISPLAY": null},
            "applications": {
                "org.mozilla.firefox.desktop": {"MOZ_ENABLE_WAYLAND": "0"}
            }
        },
        "revision": 999,
        "keyboard": {"layouts": []},
        "mouse": {"speed": -0.8},
        "touchpad": {"tapToClickEnabled": false},
        "power": {"idleDpmsEnabled": false}
    }));
    let update = manager
        .prepare_shell_update(old_revision, &shell_update)
        .unwrap();
    manager.commit(update).unwrap();
    assert_eq!(manager.keyboard(), &configured);
    assert_eq!(manager.mouse(), &configured_mouse);
    assert_eq!(manager.revision(), old_revision + 1);
    assert_eq!(manager.cursor_size(), 48);
    let document: Value = serde_json::from_str(&manager.document_json().unwrap()).unwrap();
    assert_eq!(
        document["applicationEnvironment"]["default"]["MOZ_ENABLE_WAYLAND"],
        "1"
    );
    assert_eq!(
        document["applicationEnvironment"]["default"]["DISPLAY"],
        Value::Null
    );
    assert_eq!(
        document["applicationEnvironment"]["applications"]["org.mozilla.firefox.desktop"]["MOZ_ENABLE_WAYLAND"],
        "0"
    );
    assert_eq!(
        manager.theme_snapshot().configured_preference,
        DesktopColorSchemePreference::PreferLight
    );
    assert!(!manager.allow_client_cursor_surfaces());
    let stale_update = shell_document(serde_json::json!({
        "appearance": {"colorSchemePreference": "preferDark"}
    }));
    assert!(matches!(
        manager.prepare_shell_update(old_revision, &stale_update),
        Err(SettingsError::Revision { .. })
    ));
}

#[test]
fn apps_scale_defaults_to_the_screen_and_takes_no_new_value() {
    let temporary = TemporaryDirectory::new("settings-apps-scale");
    let mut manager = SettingsManager::load_path(temporary.settings_path()).unwrap();
    assert_eq!(manager.apps_scale(), 1.0);
    let with_scale = |scale: f64| {
        shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "apps": {"scale": scale}
        }))
    };
    // One scale sizes the shell and apps: a client may not set them apart.
    for scale in [0.5, 2.0, 3.5] {
        assert!(matches!(
            manager.prepare_shell_update(manager.revision(), &with_scale(scale)),
            Err(SettingsError::Document(message)) if message.starts_with("apps.scale")
        ));
    }
    let update = manager
        .prepare_shell_update(manager.revision(), &with_scale(1.0))
        .unwrap();
    manager.commit(update).unwrap();
    assert_eq!(manager.apps_scale(), 1.0);
}

#[test]
fn an_apps_scale_left_from_before_may_be_echoed_or_dropped() {
    // A session whose output config could not take the fold keeps its apps
    // scale: clients that echo the document, or drop the key, still save.
    let temporary = TemporaryDirectory::new("settings-apps-scale-kept");
    let path = temporary.settings_path();
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(&path, br#"{"version":30,"apps":{"scale":1.5}}"#).unwrap();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    assert_eq!(manager.apps_scale(), 1.5);
    let echoed = shell_document(serde_json::json!({
        "appearance": {"colorSchemePreference": "preferLight"},
        "apps": {"scale": 1.5}
    }));
    let update = manager
        .prepare_shell_update(manager.revision(), &echoed)
        .unwrap();
    manager.commit(update).unwrap();
    assert_eq!(manager.apps_scale(), 1.5);
    let dropped = shell_document(serde_json::json!({
        "appearance": {"colorSchemePreference": "preferLight"}
    }));
    let update = manager
        .prepare_shell_update(manager.revision(), &dropped)
        .unwrap();
    manager.commit(update).unwrap();
    assert_eq!(manager.apps_scale(), 1.0);

    // An editor's new apps scale is refused like any invalid edit.
    fs::write(
        &path,
        br#"{"version":30,"revision":9,"apps":{"scale":2.0}}"#,
    )
    .unwrap();
    assert!(matches!(
        manager.prepare_external_reload(),
        Err(SettingsError::Document(message)) if message.starts_with("apps.scale")
    ));
}

#[test]
fn set_apps_scale_saves_the_document_with_or_without_it() {
    let temporary = TemporaryDirectory::new("settings-apps-scale-set");
    let path = temporary.settings_path();
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(&path, br#"{"version":30,"apps":{"scale":1.2,"followMode":false}}"#).unwrap();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();

    manager.set_apps_scale(None).unwrap();
    let saved: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert_eq!(saved["apps"], serde_json::json!({"followMode": false}));
    assert_eq!(manager.apps_scale(), 1.0);

    manager.set_apps_scale(Some(1.2)).unwrap();
    let saved: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert_eq!(saved["apps"]["scale"], 1.2);
    assert_eq!(SettingsManager::load_path(path).unwrap().apps_scale(), 1.2);
}

#[test]
fn stay_awake_is_off_until_the_power_section_turns_it_on() {
    let temporary = TemporaryDirectory::new("settings-stay-awake");
    let mut manager = SettingsManager::load_path(temporary.settings_path()).unwrap();
    assert!(!manager.stay_awake());
    let with_power = |power: Value| {
        shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "power": power
        }))
    };
    for (power, expected) in [
        (
            serde_json::json!({"idleSuspendEnabled": true, "stayAwake": true}),
            true,
        ),
        (
            serde_json::json!({"idleSuspendEnabled": true, "stayAwake": false}),
            false,
        ),
        (serde_json::json!({"idleSuspendEnabled": true}), false),
    ] {
        let update = manager
            .prepare_shell_update(manager.revision(), &with_power(power))
            .unwrap();
        manager.commit(update).unwrap();
        assert_eq!(manager.stay_awake(), expected);
    }
}

/// eb20: windows are square unless the user rounds them. A new document,
/// and the owner's from eb19 with his shell roundness and no window key,
/// read square; the key the shell writes turns them rounded and back, and
/// the shell's roundness stays as it was.
#[test]
fn windows_are_square_until_the_appearance_section_rounds_them() {
    let temporary = TemporaryDirectory::new("settings-window-corners");
    let mut manager = SettingsManager::load_path(temporary.settings_path()).unwrap();
    assert!(!manager.rounded_window_frame());
    let with_appearance =
        |appearance: Value| shell_document(serde_json::json!({"appearance": appearance}));
    for (appearance, expected) in [
        (
            serde_json::json!({
                "colorSchemePreference": "preferDark",
                "cornerRadiusScale": 1.6,
                "focusedWindowBorderEnabled": false
            }),
            false,
        ),
        (
            serde_json::json!({
                "colorSchemePreference": "preferDark",
                "cornerRadiusScale": 1.6,
                "roundedWindowFrame": true,
                "windowCornerRadiusScale": 0.5
            }),
            true,
        ),
        (
            serde_json::json!({
                "colorSchemePreference": "preferDark",
                "cornerRadiusScale": 1.6,
                "roundedWindowFrame": false
            }),
            false,
        ),
    ] {
        let update = manager
            .prepare_shell_update(manager.revision(), &with_appearance(appearance))
            .unwrap();
        manager.commit(update).unwrap();
        assert_eq!(manager.rounded_window_frame(), expected);
        let saved: Value =
            serde_json::from_slice(&fs::read(temporary.settings_path()).unwrap()).unwrap();
        assert_eq!(saved["appearance"]["cornerRadiusScale"], 1.6);
    }
}

#[test]
fn shell_update_keeps_a_missing_color_scheme_and_rejects_an_unknown_one() {
    let temporary = TemporaryDirectory::new("settings-color-scheme");
    let mut manager = SettingsManager::load_path(temporary.settings_path()).unwrap();
    for document in [
        shell_document(serde_json::json!({})),
        shell_document(serde_json::json!({"appearance": {}})),
    ] {
        let prepared = manager
            .prepare_shell_update(manager.revision(), &document)
            .unwrap();
        manager.commit(prepared).unwrap();
        assert_eq!(
            manager.theme_snapshot().configured_preference,
            DesktopColorSchemePreference::PreferDark
        );
    }
    let document = shell_document(serde_json::json!({
        "appearance": {"colorSchemePreference": "automatic"}
    }));
    assert!(matches!(
        manager.prepare_shell_update(manager.revision(), &document),
        Err(SettingsError::Document(_))
    ));
}

#[test]
fn window_layout_is_validated_and_persisted() {
    let temporary = TemporaryDirectory::new("settings-window-layout");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    let update = manager
        .prepare_shell_update(
            manager.revision(),
            &shell_document(serde_json::json!({
                "appearance": {"colorSchemePreference": "preferDark"},
                "layout": {"windowLayout": "dwindle"}
            })),
        )
        .unwrap();
    manager.commit(update).unwrap();

    assert_eq!(manager.window_layout_kind(), WindowLayoutKind::Dwindle);
    assert_eq!(
        SettingsManager::load_path(path)
            .unwrap()
            .window_layout_kind(),
        WindowLayoutKind::Dwindle
    );

    let update = manager
        .prepare_shell_update(
            manager.revision(),
            &shell_document(serde_json::json!({
                "appearance": {"colorSchemePreference": "preferDark"},
                "layout": {"windowLayout": "scrolling"}
            })),
        )
        .unwrap();
    manager.commit(update).unwrap();
    assert_eq!(manager.window_layout_kind(), WindowLayoutKind::Scrolling);

    for window_layout in [Value::String("columns".to_owned()), Value::Bool(true)] {
        let document = shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "layout": {"windowLayout": window_layout}
        }));
        assert!(matches!(
            manager.prepare_shell_update(manager.revision(), &document),
            Err(SettingsError::Document(_))
        ));
    }
}

#[test]
fn scrolling_layout_wheel_settings_are_validated_and_persisted() {
    let temporary = TemporaryDirectory::new("settings-scrolling-layout-wheel");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    let update = manager
        .prepare_shell_update(
            manager.revision(),
            &shell_document(serde_json::json!({
                "appearance": {"colorSchemePreference": "preferDark"},
                "layout": {
                    "scrollingLayoutWheelSpeed": 2.25,
                    "scrollingLayoutWheelUpDirection": "right"
                }
            })),
        )
        .unwrap();
    manager.commit(update).unwrap();

    let configured = ScrollingLayoutWheelSettings {
        speed: 2.25,
        up_direction: ScrollingLayoutWheelUpDirection::Right,
    };
    assert_eq!(manager.scrolling_layout_wheel_settings(), configured);
    assert_eq!(
        SettingsManager::load_path(path)
            .unwrap()
            .scrolling_layout_wheel_settings(),
        configured
    );

    for speed in [0.249, 4.001] {
        let document = shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "layout": {"scrollingLayoutWheelSpeed": speed}
        }));
        assert!(matches!(
            manager.prepare_shell_update(manager.revision(), &document),
            Err(SettingsError::Document(_))
        ));
    }
    let invalid_direction = shell_document(serde_json::json!({
        "appearance": {"colorSchemePreference": "preferDark"},
        "layout": {"scrollingLayoutWheelUpDirection": "up"}
    }));
    assert!(matches!(
        manager.prepare_shell_update(manager.revision(), &invalid_direction),
        Err(SettingsError::Document(_))
    ));
}

#[test]
fn touchpad_update_is_persistent_and_revisioned() {
    let temporary = TemporaryDirectory::new("settings-touchpad-update");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    let configured = TouchpadSettings {
        tap_to_click_enabled: false,
        natural_scroll_enabled: true,
        scroll_speed_factor: 2.5,
        scrolling_layout_swipe_speed_factor: 1.75,
        speed: -0.4,
        acceleration_enabled: false,
        click_method: TouchpadClickMethod::ButtonAreas,
    };
    let old_revision = manager.revision();
    let update = manager
        .prepare_touchpad_update(old_revision, configured.clone())
        .unwrap();
    manager.commit(update).unwrap();

    assert_eq!(manager.revision(), old_revision + 1);
    assert_eq!(manager.touchpad(), &configured);
    let reloaded = SettingsManager::load_path(path).unwrap();
    assert_eq!(reloaded.revision(), old_revision + 1);
    assert_eq!(reloaded.touchpad(), &configured);
}

#[test]
fn display_color_is_saved_and_kept_from_shell_updates() {
    use super::super::color_grade::Grade;
    use super::super::output_color::{HdrMode, SignalPrimaries};
    let temporary = TemporaryDirectory::new("settings-color-update");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    assert_eq!(manager.color(), &ColorSettings::default());
    let hdr = HdrMode {
        white: 150.0,
        primaries: SignalPrimaries::Srgb,
    };
    let color = manager
        .color()
        .clone()
        .with(ColorChange::Correction(false))
        .with(ColorChange::DesktopLut(Some("/luts/deep.cube".into())))
        .with(ColorChange::AppLut(
            "chromium".to_owned(),
            Some("/luts/warm.cube".into()),
        ))
        .with(ColorChange::Hdr("DP-4".to_owned(), Some(hdr)))
        .with(ColorChange::DesktopGrade(Some(Grade {
            exposure: 0.5,
            lift: [0.0, 0.0, 0.05],
            ..Grade::default()
        })))
        .with(ColorChange::AppGrade(
            "chromium".to_owned(),
            Some(Grade {
                saturation: 0.3,
                ..Grade::default()
            }),
        ));
    let update = manager
        .prepare_color_update(manager.revision(), color.clone())
        .unwrap();
    manager.commit(update).unwrap();
    let shell_update = shell_document(serde_json::json!({
        "appearance": {"colorSchemePreference": "preferDark"},
        "color": {"correction": true}
    }));
    let update = manager
        .prepare_shell_update(manager.revision(), &shell_update)
        .unwrap();
    manager.commit(update).unwrap();
    assert_eq!(manager.color(), &color);

    let reloaded = SettingsManager::load_path(path).unwrap();
    assert_eq!(reloaded.color(), &color);
    assert_eq!(reloaded.color().hdr["DP-4"], hdr);
    let cleared = color
        .with(ColorChange::DesktopLut(None))
        .with(ColorChange::Hdr("DP-4".to_owned(), None))
        .with(ColorChange::AppGrade("chromium".to_owned(), None));
    assert_eq!(cleared.desktop_lut, None);
    assert!(cleared.app_grades.is_empty());
    assert!(cleared.hdr.is_empty());
}

#[test]
fn rejects_relative_luts_and_out_of_range_color() {
    use super::super::output_color::HdrMode;
    let temporary = TemporaryDirectory::new("settings-color-validate");
    let manager = SettingsManager::load_path(temporary.settings_path()).unwrap();
    let relative = ColorSettings::default().with(ColorChange::DesktopLut(Some("deep.cube".into())));
    assert!(
        manager
            .prepare_color_update(manager.revision(), relative)
            .is_err()
    );
    let bright = ColorSettings::default().with(ColorChange::Hdr(
        "DP-4".to_owned(),
        Some(HdrMode {
            white: 5000.0,
            primaries: Default::default(),
        }),
    ));
    assert!(
        manager
            .prepare_color_update(manager.revision(), bright)
            .is_err()
    );
    let wild = ColorSettings::default().with(ColorChange::DesktopGrade(Some(
        super::super::color_grade::Grade {
            exposure: 40.0,
            ..Default::default()
        },
    )));
    assert!(
        manager
            .prepare_color_update(manager.revision(), wild)
            .is_err()
    );
}

#[test]
fn rejects_touchpad_scroll_speed_outside_supported_range() {
    let temporary = TemporaryDirectory::new("settings-touchpad-scroll-speed");
    let manager = SettingsManager::load_path(temporary.settings_path()).unwrap();
    for scroll_speed_factor in [0.049, 5.001, f64::NAN] {
        let configured = TouchpadSettings {
            scroll_speed_factor,
            ..TouchpadSettings::default()
        };
        assert!(matches!(
            manager.prepare_touchpad_update(manager.revision(), configured),
            Err(SettingsError::Touchpad(_))
        ));
    }
}

#[test]
fn rejects_touchpad_speed_outside_supported_range() {
    let temporary = TemporaryDirectory::new("settings-touchpad-speed");
    let manager = SettingsManager::load_path(temporary.settings_path()).unwrap();
    for speed in [-1.001, 1.001, f64::NAN] {
        let configured = TouchpadSettings {
            speed,
            ..TouchpadSettings::default()
        };
        assert!(matches!(
            manager.prepare_touchpad_update(manager.revision(), configured),
            Err(SettingsError::Touchpad(_))
        ));
    }
}

/// Loads a complete document with `touchpad` as its touchpad section and
/// returns the loaded settings, the saved section, and whether the file was
/// rewritten.
fn migrated_touchpad(touchpad: Value) -> (TouchpadSettings, Value, bool) {
    let temporary = TemporaryDirectory::new("settings-touchpad-fields");
    let path = temporary.settings_path();
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    // deniald completes and writes a bare document once.
    fs::write(&path, format!(r#"{{"version":{SETTINGS_SCHEMA_VERSION}}}"#)).unwrap();
    SettingsManager::load_path(path.clone()).unwrap();
    let mut complete: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    complete["touchpad"] = touchpad;
    let written = serde_json::to_vec(&complete).unwrap();
    fs::write(&path, &written).unwrap();
    let manager = SettingsManager::load_path(path.clone()).unwrap();
    let bytes = fs::read(&path).unwrap();
    let served: Value = serde_json::from_str(&manager.document_json().unwrap()).unwrap();
    (
        manager.touchpad().clone(),
        served["touchpad"].clone(),
        bytes != written,
    )
}

#[test]
fn touchpad_section_from_before_pointer_settings_gets_their_defaults() {
    let (touchpad, served, _rewritten) = migrated_touchpad(serde_json::json!({
        "tapToClickEnabled": false,
        "naturalScrollEnabled": true,
        "scrollSpeedFactor": 2.0,
        "scrollingLayoutSwipeSpeedFactor": 1.5
    }));
    let expected = TouchpadSettings {
        tap_to_click_enabled: false,
        natural_scroll_enabled: true,
        scroll_speed_factor: 2.0,
        scrolling_layout_swipe_speed_factor: 1.5,
        ..TouchpadSettings::default()
    };
    assert_eq!(touchpad, expected);
    assert_eq!(served, serde_json::to_value(&expected).unwrap());
    assert_eq!(served["speed"], 0.0);
    assert_eq!(served["accelerationEnabled"], true);
    assert_eq!(served["clickMethod"], "clickfinger");
}

#[test]
fn touchpad_click_methods_have_document_names() {
    for (name, method) in [
        ("clickfinger", TouchpadClickMethod::Clickfinger),
        ("buttonAreas", TouchpadClickMethod::ButtonAreas),
    ] {
        let touchpad: TouchpadSettings =
            serde_json::from_value(serde_json::json!({ "clickMethod": name })).unwrap();
        assert_eq!(touchpad.click_method, method);
        assert_eq!(serde_json::to_value(method).unwrap(), name);
    }
    assert!(
        serde_json::from_value::<TouchpadSettings>(serde_json::json!({"clickMethod": "corner"}))
            .is_err()
    );
}

#[test]
fn complete_touchpad_section_is_not_rewritten() {
    let configured = TouchpadSettings {
        speed: 0.35,
        acceleration_enabled: false,
        click_method: TouchpadClickMethod::ButtonAreas,
        ..TouchpadSettings::default()
    };
    let (touchpad, _, rewritten) = migrated_touchpad(serde_json::to_value(&configured).unwrap());
    assert_eq!(touchpad, configured);
    assert!(!rewritten);
}

#[test]
fn rejects_touchpad_scrolling_layout_swipe_speed_outside_supported_range() {
    let temporary = TemporaryDirectory::new("settings-touchpad-scrolling-layout-swipe-speed");
    let manager = SettingsManager::load_path(temporary.settings_path()).unwrap();
    for scrolling_layout_swipe_speed_factor in [0.249, 4.001, f64::NAN] {
        let configured = TouchpadSettings {
            scrolling_layout_swipe_speed_factor,
            ..TouchpadSettings::default()
        };
        assert!(matches!(
            manager.prepare_touchpad_update(manager.revision(), configured),
            Err(SettingsError::Touchpad(_))
        ));
    }
}

#[test]
fn mouse_update_is_persistent_and_revisioned() {
    let temporary = TemporaryDirectory::new("settings-mouse-update");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    let configured = MouseSettings {
        speed: 0.55,
        acceleration_enabled: false,
        natural_scroll_enabled: true,
    };
    let old_revision = manager.revision();
    let update = manager
        .prepare_mouse_update(old_revision, configured.clone())
        .unwrap();
    manager.commit(update).unwrap();

    assert_eq!(manager.revision(), old_revision + 1);
    assert_eq!(manager.mouse(), &configured);
    let reloaded = SettingsManager::load_path(path).unwrap();
    assert_eq!(reloaded.revision(), old_revision + 1);
    assert_eq!(reloaded.mouse(), &configured);
}

#[test]
fn rejects_mouse_speed_outside_supported_range() {
    let temporary = TemporaryDirectory::new("settings-mouse-speed");
    let manager = SettingsManager::load_path(temporary.settings_path()).unwrap();
    for speed in [-1.001, 1.001, f64::NAN] {
        assert!(matches!(
            manager.prepare_mouse_update(
                manager.revision(),
                MouseSettings {
                    speed,
                    ..MouseSettings::default()
                }
            ),
            Err(SettingsError::Mouse(_))
        ));
    }
}

#[test]
fn rejects_external_edits_before_commit() {
    let temporary = TemporaryDirectory::new("settings-conflict");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    let shell_update = shell_document(serde_json::json!({
        "appearance": {"colorSchemePreference": "preferDark"}
    }));
    let prepared = manager
        .prepare_shell_update(manager.revision(), &shell_update)
        .unwrap();
    let external_edit = shell_document(serde_json::json!({"revision": 77}));
    fs::write(&path, format!("{external_edit}\n")).unwrap();
    assert!(matches!(
        manager.commit(prepared),
        Err(SettingsError::Conflict)
    ));
}

#[test]
fn reloads_external_edit_with_an_authoritative_revision() {
    let temporary = TemporaryDirectory::new("settings-external-reload");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    let old_revision = manager.revision();
    let external_edit = shell_document(serde_json::json!({
        "revision": 9000,
        "appearance": {
            "colorSchemePreference": "preferLight",
            "cursorSize": 48
        },
        "externalEditorMarker": true
    }));
    fs::write(&path, format!("{external_edit}\n")).unwrap();

    let prepared = manager
        .prepare_external_reload()
        .unwrap()
        .expect("external bytes should produce a transaction");
    manager.commit(prepared).unwrap();

    assert_eq!(manager.revision(), old_revision + 1);
    assert_eq!(manager.cursor_size(), 48);
    let document: Value = serde_json::from_str(&manager.document_json().unwrap()).unwrap();
    assert_eq!(document["revision"], old_revision + 1);
    assert_eq!(
        document["appearance"]["colorSchemePreference"],
        "preferLight"
    );
    assert_eq!(document["externalEditorMarker"], true);
    assert!(manager.prepare_external_reload().unwrap().is_none());

    let update = manager
        .prepare_mouse_update(
            manager.revision(),
            MouseSettings {
                speed: 0.25,
                ..MouseSettings::default()
            },
        )
        .unwrap();
    manager.commit(update).unwrap();
}

#[test]
fn external_removal_restores_and_recreates_defaults() {
    let temporary = TemporaryDirectory::new("settings-external-removal");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    let update = manager
        .prepare_mouse_update(
            manager.revision(),
            MouseSettings {
                speed: 0.75,
                ..MouseSettings::default()
            },
        )
        .unwrap();
    manager.commit(update).unwrap();
    let old_revision = manager.revision();
    fs::remove_file(&path).unwrap();

    let prepared = manager
        .prepare_external_reload()
        .unwrap()
        .expect("removal should produce a default-settings transaction");
    manager.commit(prepared).unwrap();

    assert_eq!(manager.revision(), old_revision + 1);
    assert_eq!(manager.mouse(), &MouseSettings::default());
    assert!(path.is_file());
}

#[test]
fn invalid_external_edit_stays_on_disk_without_changing_live_state() {
    let temporary = TemporaryDirectory::new("settings-invalid-external-reload");
    let path = temporary.settings_path();
    let manager = SettingsManager::load_path(path.clone()).unwrap();
    let old_revision = manager.revision();
    fs::write(&path, b"{ invalid json\n").unwrap();

    assert!(matches!(
        manager.prepare_external_reload(),
        Err(SettingsError::Json(_))
    ));
    assert_eq!(manager.revision(), old_revision);
    assert_eq!(fs::read(&path).unwrap(), b"{ invalid json\n");
}

#[test]
fn rejects_a_second_external_edit_during_reload() {
    let temporary = TemporaryDirectory::new("settings-external-reload-race");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    let first = shell_document(serde_json::json!({
        "appearance": {"colorSchemePreference": "preferLight"}
    }));
    fs::write(&path, format!("{first}\n")).unwrap();
    let prepared = manager
        .prepare_external_reload()
        .unwrap()
        .expect("first external edit should prepare");
    let second = shell_document(serde_json::json!({
        "appearance": {"colorSchemePreference": "noPreference"}
    }));
    fs::write(&path, format!("{second}\n")).unwrap();

    assert!(matches!(
        manager.commit(prepared),
        Err(SettingsError::Conflict)
    ));
}

#[test]
fn rejects_symlink_target() {
    let temporary = TemporaryDirectory::new("settings-symlink");
    let path = temporary.settings_path();
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    let target = temporary.0.join("target");
    fs::write(&target, b"{}\n").unwrap();
    symlink(&target, &path).unwrap();
    assert!(matches!(
        SettingsManager::load_path(path),
        Err(SettingsError::Path(_))
    ));
}

#[test]
fn validates_keyboard_bounds_and_installed_keymaps() {
    let defaults = KeyboardSettings::default();
    assert_eq!(defaults.compiled_layout_names().unwrap().len(), 1);

    let mut invalid = defaults.clone();
    invalid.layouts[0].layout = "not,a,layout".to_owned();
    assert!(matches!(
        invalid.validate(),
        Err(SettingsError::Keyboard(_))
    ));

    let mut missing = defaults;
    missing.layouts[0].layout = "denial_missing_layout".to_owned();
    assert!(matches!(
        missing.compiled_layout_names(),
        Err(SettingsError::Keyboard(_))
    ));
}

#[test]
fn validates_application_environment_before_writing() {
    let temporary = TemporaryDirectory::new("settings-application-environment");
    let manager = SettingsManager::load_path(temporary.settings_path()).unwrap();
    let valid_document = shell_document(serde_json::json!({
        "appearance": {"colorSchemePreference": "preferDark"},
        "applicationEnvironment": {
            "default": {"EMPTY": "", "REMOVE_ME": null},
            "applications": {"org.example.App.desktop": {"APP_ONLY": "1"}}
        }
    }));
    let valid = manager
        .prepare_shell_update(manager.revision(), &valid_document)
        .expect("valid application environment");
    drop(valid);

    for document in [
        shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "applicationEnvironment": []
        })),
        shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "applicationEnvironment": {
                "default": {"invalid-name": "value"}, "applications": {}
            }
        })),
        shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "applicationEnvironment": {
                "default": {"VALID": 3}, "applications": {}
            }
        })),
        shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "applicationEnvironment": {
                "default": {},
                "applications": {"not/a.desktop": {"VALID": "1"}}
            }
        })),
    ] {
        assert!(matches!(
            manager.prepare_shell_update(manager.revision(), &document),
            Err(SettingsError::Document(_))
        ));
    }
}

#[test]
fn gtk_input_method_policy_is_split_by_display_backend() {
    fn environment(value: serde_json::Value) -> ApplicationEnvironment {
        let document = serde_json::json!({"applicationEnvironment": value});
        ApplicationEnvironment::from_document(document.as_object().unwrap()).unwrap()
    }

    assert_eq!(GTK_INPUT_METHOD_BACKEND_FALLBACK, "wayland:xim");
    assert_eq!(x11_gtk_input_method_backend_fallback(), "xim");

    let configured = environment(serde_json::json!({
        "default": {"XMODIFIERS": "@im=fcitx"},
        "applications": {}
    }));
    let mut command = Command::new("true");
    configured.apply(&mut command, None, None);
    let child_environment = command.get_envs().collect::<BTreeMap<_, _>>();
    assert_eq!(
        child_environment.get(OsStr::new("XMODIFIERS")),
        Some(&Some(OsStr::new("@im=fcitx")))
    );
    assert!(!child_environment.contains_key(OsStr::new("GTK_IM_MODULE")));
}

#[test]
fn scrolling_swap_size_setting_is_validated_and_persisted() {
    let temporary = TemporaryDirectory::new("settings-scrolling-swap-size");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    assert!(manager.scrolling_layout_preserve_swap_sizes());
    for enabled in [false, true] {
        let update = manager
            .prepare_shell_update(
                manager.revision(),
                &shell_document(serde_json::json!({
                    "appearance": {"colorSchemePreference": "preferDark"},
                    "layout": {"scrollingLayoutPreserveSwapSizes": enabled}
                })),
            )
            .unwrap();
        manager.commit(update).unwrap();
        assert_eq!(manager.scrolling_layout_preserve_swap_sizes(), enabled);
        assert_eq!(
            SettingsManager::load_path(path.clone())
                .unwrap()
                .scrolling_layout_preserve_swap_sizes(),
            enabled
        );
    }
    for invalid in [Value::Null, Value::from(1), Value::from("false")] {
        let document = shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "layout": {"scrollingLayoutPreserveSwapSizes": invalid}
        }));
        assert!(matches!(
            manager.prepare_shell_update(manager.revision(), &document),
            Err(SettingsError::Document(_))
        ));
    }
}

#[test]
fn the_middle_button_switch_is_on_by_default_validated_and_persisted() {
    let temporary = TemporaryDirectory::new("settings-middle-button");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    assert!(manager.screens_middle_button_gestures());
    let served: Value = serde_json::from_str(&manager.document_json().unwrap()).unwrap();
    assert_eq!(served["layout"]["screensMiddleButtonGestures"], true);
    for enabled in [false, true] {
        let update = manager
            .prepare_shell_update(
                manager.revision(),
                &shell_document(serde_json::json!({
                    "appearance": {"colorSchemePreference": "preferDark"},
                    "layout": {"screensMiddleButtonGestures": enabled}
                })),
            )
            .unwrap();
        manager.commit(update).unwrap();
        assert_eq!(manager.screens_middle_button_gestures(), enabled);
        assert_eq!(
            SettingsManager::load_path(path.clone())
                .unwrap()
                .screens_middle_button_gestures(),
            enabled
        );
    }
    for invalid in [Value::Null, Value::from(1), Value::from("false")] {
        let document = shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "layout": {"screensMiddleButtonGestures": invalid}
        }));
        assert!(matches!(
            manager.prepare_shell_update(manager.revision(), &document),
            Err(SettingsError::Document(_))
        ));
    }
}

#[test]
fn focus_follows_cursor_is_off_until_set_and_persists() {
    let temporary = TemporaryDirectory::new("settings-focus-follows-cursor");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    assert!(!manager.focus_follows_cursor());
    for enabled in [true, false] {
        let update = manager
            .prepare_shell_update(
                manager.revision(),
                &shell_document(serde_json::json!({
                    "appearance": {"colorSchemePreference": "preferDark"},
                    "layout": {"focusFollowsCursor": enabled}
                })),
            )
            .unwrap();
        manager.commit(update).unwrap();
        assert_eq!(manager.focus_follows_cursor(), enabled);
        assert_eq!(
            SettingsManager::load_path(path.clone())
                .unwrap()
                .focus_follows_cursor(),
            enabled
        );
    }
    for invalid in [Value::Null, Value::from(1), Value::from("true")] {
        let document = shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "layout": {"focusFollowsCursor": invalid}
        }));
        assert!(matches!(
            manager.prepare_shell_update(manager.revision(), &document),
            Err(SettingsError::Document(_))
        ));
    }
}

#[test]
fn a_save_that_leaves_out_the_middle_button_switch_keeps_it() {
    let temporary = TemporaryDirectory::new("settings-middle-button-kept");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path).unwrap();
    commit_window_layout(
        &mut manager,
        serde_json::json!({"screensMiddleButtonGestures": false}),
    );
    // A client that does not know the switch writes the layout section
    // without it.
    let document = shell_document(serde_json::json!({
        "appearance": {"colorSchemePreference": "preferDark"},
        "layout": {"windowLayout": "screens"}
    }));
    assert!(!document.contains("screensMiddleButtonGestures"));
    let update = manager
        .prepare_shell_update(manager.revision(), &document)
        .unwrap();
    manager.commit(update).unwrap();
    assert_eq!(manager.window_layout_kind(), WindowLayoutKind::Screens);
    assert!(!manager.screens_middle_button_gestures());
}

/// The fields of the typed sections as eb16.tp1 and eb17 know them: they
/// reject a file whose `mouse` or `touchpad` holds any other field.
const OLDER_MOUSE_FIELDS: &[&str] = &["speed", "accelerationEnabled", "naturalScrollEnabled"];
const OLDER_TOUCHPAD_FIELDS: &[&str] = &[
    "tapToClickEnabled",
    "naturalScrollEnabled",
    "scrollSpeedFactor",
    "scrollingLayoutSwipeSpeedFactor",
    "speed",
    "accelerationEnabled",
    "clickMethod",
];

fn section_fields(file: &Value, section: &str) -> Vec<String> {
    file.get(section)
        .and_then(Value::as_object)
        .map(|fields| fields.keys().cloned().collect())
        .unwrap_or_default()
}

#[test]
fn the_middle_button_switch_is_stored_so_an_older_deniald_still_loads_the_file() {
    let temporary = TemporaryDirectory::new("settings-middle-button-rollback");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    commit_window_layout(
        &mut manager,
        serde_json::json!({"windowLayout": "screens", "screensMiddleButtonGestures": false}),
    );
    let file: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    // eb16.tp1 and eb17 read `layout` key by key and keep what they do not
    // know; the switch is there, and the typed sections hold only fields
    // they know.
    assert_eq!(file["layout"]["screensMiddleButtonGestures"], false);
    assert!(older_deniald_accepts(&file));
    assert!(
        section_fields(&file, "mouse")
            .iter()
            .all(|field| OLDER_MOUSE_FIELDS.contains(&field.as_str()))
    );
    assert!(
        section_fields(&file, "touchpad")
            .iter()
            .all(|field| OLDER_TOUCHPAD_FIELDS.contains(&field.as_str()))
    );
    // A file an older release wrote without the switch reads as on.
    let mut older = file.clone();
    older["layout"]
        .as_object_mut()
        .unwrap()
        .remove("screensMiddleButtonGestures");
    fs::write(&path, serde_json::to_vec(&older).unwrap()).unwrap();
    assert!(
        SettingsManager::load_path(path)
            .unwrap()
            .screens_middle_button_gestures()
    );
}

#[test]
fn resize_apps_above_keyboard_is_off_until_set_and_persists() {
    let temporary = TemporaryDirectory::new("settings-resize-apps-above-keyboard");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    assert!(!manager.resize_apps_above_keyboard());
    for enabled in [true, false] {
        let update = manager
            .prepare_shell_update(
                manager.revision(),
                &shell_document(serde_json::json!({
                    "appearance": {"colorSchemePreference": "preferDark"},
                    "osk": {"resizeApps": enabled}
                })),
            )
            .unwrap();
        manager.commit(update).unwrap();
        assert_eq!(manager.resize_apps_above_keyboard(), enabled);
        assert_eq!(
            SettingsManager::load_path(path.clone())
                .unwrap()
                .resize_apps_above_keyboard(),
            enabled
        );
    }
    for invalid in [Value::Null, Value::from(1), Value::from("true")] {
        let document = shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "osk": {"resizeApps": invalid}
        }));
        assert!(matches!(
            manager.prepare_shell_update(manager.revision(), &document),
            Err(SettingsError::Document(_))
        ));
    }
}

#[test]
fn the_phone_screen_stays_on_beside_a_monitor_until_set_off() {
    let temporary = TemporaryDirectory::new("settings-phone-screen-with-monitor");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    assert!(manager.phone_screen_with_monitor());
    for kept_on in [false, true] {
        let update = manager
            .prepare_shell_update(
                manager.revision(),
                &shell_document(serde_json::json!({
                    "appearance": {"colorSchemePreference": "preferDark"},
                    "power": {"phoneScreenWithMonitor": kept_on}
                })),
            )
            .unwrap();
        manager.commit(update).unwrap();
        assert_eq!(manager.phone_screen_with_monitor(), kept_on);
        assert_eq!(
            SettingsManager::load_path(path.clone())
                .unwrap()
                .phone_screen_with_monitor(),
            kept_on
        );
    }
    for invalid in [Value::Null, Value::from(0), Value::from("false")] {
        let document = shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "power": {"phoneScreenWithMonitor": invalid}
        }));
        assert!(matches!(
            manager.prepare_shell_update(manager.revision(), &document),
            Err(SettingsError::Document(_))
        ));
    }
}

#[test]
fn automation_protocols_are_off_until_set_and_persist() {
    let temporary = TemporaryDirectory::new("settings-automation-protocols");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    assert!(!manager.automation_protocols());
    for enabled in [true, false] {
        let update = manager
            .prepare_shell_update(
                manager.revision(),
                &shell_document(serde_json::json!({
                    "appearance": {"colorSchemePreference": "preferDark"},
                    "automation": {"protocols": enabled}
                })),
            )
            .unwrap();
        manager.commit(update).unwrap();
        assert_eq!(manager.automation_protocols(), enabled);
        assert_eq!(
            SettingsManager::load_path(path.clone())
                .unwrap()
                .automation_protocols(),
            enabled
        );
    }
    for invalid in [Value::Null, Value::from(1), Value::from("true")] {
        let document = shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "automation": {"protocols": invalid}
        }));
        assert!(matches!(
            manager.prepare_shell_update(manager.revision(), &document),
            Err(SettingsError::Document(_))
        ));
    }
}

#[test]
fn keyboard_resize_step_defaults_and_validates_on_load_and_update() {
    use super::super::keyboard_resize::ResizeStep;
    let temporary = TemporaryDirectory::new("keyboard-resize-step");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    assert_eq!(manager.keyboard_resize_step(), ResizeStep::Percent(2.0));
    for (value, expected) in [
        ("32px", ResizeStep::Pixels(32.0)),
        ("5%", ResizeStep::Percent(5.0)),
    ] {
        let document = shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "layout": {"keyboardResizeStep": value}
        }));
        let update = manager
            .prepare_shell_update(manager.revision(), &document)
            .unwrap();
        manager.commit(update).unwrap();
        assert_eq!(manager.keyboard_resize_step(), expected);
        assert_eq!(
            SettingsManager::load_path(path.clone())
                .unwrap()
                .keyboard_resize_step(),
            expected
        );
    }
    for value in [
        serde_json::json!(0),
        serde_json::json!("-10%"),
        serde_json::json!("101%"),
        Value::Null,
    ] {
        let document = shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "layout": {"keyboardResizeStep": value}
        }));
        assert!(
            manager
                .prepare_shell_update(manager.revision(), &document)
                .is_err()
        );
    }
    let mut invalid = manager.document.clone();
    invalid["layout"]["keyboardResizeStep"] = Value::String("0px".into());
    let bytes = serde_json::to_vec(&invalid).unwrap();
    assert!(parse_document(&bytes).is_err());
    fs::write(&path, &bytes).unwrap();
    assert_eq!(
        SettingsManager::load_path(path.clone())
            .unwrap()
            .keyboard_resize_step(),
        ResizeStep::default()
    );
    assert_eq!(fs::read(&path).unwrap(), bytes);
}

#[test]
fn scrolling_column_width_defaults_and_validates_on_load_and_update() {
    let temporary = TemporaryDirectory::new("scrolling-column-width");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    assert_eq!(manager.scrolling_layout_default_column_width(), 0.6);
    let document = shell_document(serde_json::json!({
        "appearance": {"colorSchemePreference": "preferDark"},
        "layout": {"scrollingLayoutDefaultColumnWidth": 0.5}
    }));
    let update = manager
        .prepare_shell_update(manager.revision(), &document)
        .unwrap();
    manager.commit(update).unwrap();
    assert_eq!(manager.scrolling_layout_default_column_width(), 0.5);
    assert_eq!(
        SettingsManager::load_path(path.clone())
            .unwrap()
            .scrolling_layout_default_column_width(),
        0.5
    );
    for value in [
        serde_json::json!(0.2),
        serde_json::json!(1.5),
        serde_json::json!("50%"),
        Value::Null,
    ] {
        let document = shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "layout": {"scrollingLayoutDefaultColumnWidth": value}
        }));
        assert!(
            manager
                .prepare_shell_update(manager.revision(), &document)
                .is_err()
        );
    }
}

/// A manager whose user turned automatic rotation on: rotation starts locked.
fn unlocked_rotation_manager(path: std::path::PathBuf) -> SettingsManager {
    let mut manager = SettingsManager::load_path(path).unwrap();
    let mut document: Value = serde_json::from_str(&manager.document_json().unwrap()).unwrap();
    document["rotationLock"] = serde_json::json!({"enabled": false});
    let prepared = manager
        .prepare_shell_update(manager.revision(), &document.to_string())
        .unwrap();
    manager.commit(prepared).unwrap();
    assert_eq!(manager.locked_sensor_rotation(), None);
    manager
}

#[test]
fn rotation_lock_captures_applied_orientation_and_survives_restart() {
    let directory = TemporaryDirectory::new("rotation-lock");
    let path = directory.settings_path();
    let mut manager = unlocked_rotation_manager(path.clone());
    manager.rotation_lock_supported = true;
    manager.current_sensor_rotation = OutputTransform::Rotate270;
    let document: Value = serde_json::from_str(&manager.document_json().unwrap()).unwrap();
    let mut request = document.clone();
    request["rotationLock"] = serde_json::json!({"enabled": true, "orientation": 90});
    let prepared = manager
        .prepare_shell_update(manager.revision(), &request.to_string())
        .unwrap();
    manager.commit(prepared).unwrap();
    assert_eq!(
        manager.locked_sensor_rotation(),
        Some(OutputTransform::Rotate270)
    );
    assert_eq!(
        SettingsManager::load_path(path.clone())
            .unwrap()
            .locked_sensor_rotation(),
        Some(OutputTransform::Rotate270)
    );
    // Native-only snapshot metadata is not persisted or trusted from the shell.
    let saved: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert!(saved.get("rotationLockSupported").is_none());
    let mut legacy_request = request.clone();
    legacy_request
        .as_object_mut()
        .unwrap()
        .remove("rotationLock");
    let prepared = manager
        .prepare_shell_update(manager.revision(), &legacy_request.to_string())
        .unwrap();
    manager.commit(prepared).unwrap();
    assert_eq!(
        manager.locked_sensor_rotation(),
        Some(OutputTransform::Rotate270)
    );
    manager.current_sensor_rotation = OutputTransform::Rotate90;
    request["rotationLock"] = serde_json::json!({"enabled": true, "orientation": 180});
    let prepared = manager
        .prepare_shell_update(manager.revision(), &request.to_string())
        .unwrap();
    manager.commit(prepared).unwrap();
    assert_eq!(
        manager.locked_sensor_rotation(),
        Some(OutputTransform::Rotate270)
    );
    request["rotationLock"] = serde_json::json!({"enabled": false});
    let prepared = manager
        .prepare_shell_update(manager.revision(), &request.to_string())
        .unwrap();
    manager.commit(prepared).unwrap();
    assert_eq!(manager.locked_sensor_rotation(), None);
    request["rotationLock"] = serde_json::json!({"enabled": true});
    let prepared = manager
        .prepare_shell_update(manager.revision(), &request.to_string())
        .unwrap();
    manager.commit(prepared).unwrap();
    assert_eq!(
        manager.locked_sensor_rotation(),
        Some(OutputTransform::Rotate90)
    );
}

#[test]
fn a_locked_rotation_moves_without_unlocking() {
    let directory = TemporaryDirectory::new("rotation-lock-moves");
    let path = directory.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    assert_eq!(
        manager.locked_sensor_rotation(),
        Some(OutputTransform::Normal)
    );
    let prepared = manager
        .prepare_locked_rotation(OutputTransform::Rotate90)
        .unwrap();
    manager.commit(prepared).unwrap();
    assert_eq!(
        manager.locked_sensor_rotation(),
        Some(OutputTransform::Rotate90)
    );
    assert_eq!(
        SettingsManager::load_path(path)
            .unwrap()
            .locked_sensor_rotation(),
        Some(OutputTransform::Rotate90)
    );
}

#[test]
fn rotation_lock_invalid_settings_and_revision_conflicts_are_safe() {
    let directory = TemporaryDirectory::new("rotation-lock-invalid");
    let mut manager = SettingsManager::load_path(directory.settings_path()).unwrap();
    assert_eq!(
        manager.locked_sensor_rotation(),
        Some(OutputTransform::Normal)
    );
    let mut document: Value = serde_json::from_str(&manager.document_json().unwrap()).unwrap();
    document["rotationLock"] = serde_json::json!({"enabled": "yes"});
    assert!(
        manager
            .prepare_shell_update(manager.revision(), &document.to_string())
            .is_err()
    );
    document["rotationLock"] = serde_json::json!({"enabled": true});
    assert!(
        manager
            .prepare_shell_update(manager.revision() + 1, &document.to_string())
            .is_err()
    );
    assert_eq!(
        manager.locked_sensor_rotation(),
        Some(OutputTransform::Normal)
    );
    for invalid in [
        serde_json::json!(45),
        serde_json::json!(-90),
        serde_json::json!("90"),
    ] {
        document["rotationLock"] = serde_json::json!({"enabled": true, "orientation": invalid});
        assert!(parse_document(document.to_string().as_bytes()).is_err());
    }
    let bytes = document.to_string().into_bytes();
    fs::write(manager.path(), &bytes).unwrap();
    manager = SettingsManager::load_path(manager.path().to_path_buf()).unwrap();
    // An unreadable file leaves the defaults in force, untouched on disk.
    assert_eq!(
        manager.locked_sensor_rotation(),
        Some(OutputTransform::Normal)
    );
    assert_eq!(fs::read(manager.path()).unwrap(), bytes);
}

#[test]
fn rotation_lock_external_enable_captures_current_not_editor_orientation() {
    let directory = TemporaryDirectory::new("rotation-lock-editor");
    let mut manager = unlocked_rotation_manager(directory.settings_path());
    manager.current_sensor_rotation = OutputTransform::Rotate180;
    let mut document: Value = serde_json::from_str(&manager.document_json().unwrap()).unwrap();
    document["rotationLock"] = serde_json::json!({"enabled": true, "orientation": 0});
    fs::write(manager.path(), document.to_string()).unwrap();
    let prepared = manager.prepare_external_reload().unwrap().unwrap();
    manager.commit(prepared).unwrap();
    assert_eq!(
        manager.locked_sensor_rotation(),
        Some(OutputTransform::Rotate180)
    );
    document["rotationLock"] = serde_json::json!({"enabled": false, "orientation": 0});
    fs::write(manager.path(), document.to_string()).unwrap();
    let prepared = manager.prepare_external_reload().unwrap().unwrap();
    manager.commit(prepared).unwrap();
    assert_eq!(manager.locked_sensor_rotation(), None);
}

#[test]
fn mobile_default_document_seeds_the_mobile_appearance() {
    let (desktop, _, _) = default_document(false);
    assert!(desktop["appearance"].get("glass").is_none());
    assert_eq!(desktop["appearance"]["transparencyMode"], "glass");

    let (mobile, _, _) = default_document(true);
    let appearance = &mobile["appearance"];
    assert_eq!(appearance["customAccentColor"], 0xFFD0_BCFF_u32);
    // The roundness defaults stand on a phone too.
    assert!(appearance.get("windowCornerRadiusScale").is_none());
    assert!(appearance.get("interfaceCornerRadiusScale").is_none());
    assert_eq!(appearance["glass"]["opacity"], 0.2);
    assert_eq!(appearance["glass"]["windowOpacity"], 0.5);
    assert_eq!(appearance["glass"]["appPanelOpacity"], 0.4);
    assert_eq!(appearance["glass"]["blurSigma"], 15.9);
    assert_eq!(appearance["colorSchemePreference"], "preferDark");
    assert_eq!(appearance["transparencyMode"], "glass");
    assert_eq!(mobile["power"]["idleDpmsTimeoutSeconds"], 30);
    assert!(desktop.get("power").is_none());
    assert!(mobile.get("apps").is_none());
    assert!(desktop.get("apps").is_none());
    parse_document(serde_json::to_string(&mobile).unwrap().as_bytes()).unwrap();
}

#[test]
fn apps_follow_the_shell_by_default_and_validate_their_text_scales() {
    let temporary = TemporaryDirectory::new("settings-apps-follow");
    let mut manager = SettingsManager::load_path(temporary.settings_path()).unwrap();
    assert_eq!(manager.apps_follow(), AppsFollow::default());
    assert!(manager.apps_follow().enabled);
    let with_apps = |apps: Value| {
        shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "apps": apps
        }))
    };
    for (apps, key) in [
        (serde_json::json!({"followMode": "yes"}), "apps.followMode"),
        (
            serde_json::json!({"tabletTextScale": 0.4}),
            "apps.tabletTextScale",
        ),
        (
            serde_json::json!({"desktopTextScale": 3.5}),
            "apps.desktopTextScale",
        ),
        (
            serde_json::json!({"tabletTextScale": "big"}),
            "apps.tabletTextScale",
        ),
    ] {
        assert!(matches!(
            manager.prepare_shell_update(manager.revision(), &with_apps(apps)),
            Err(SettingsError::Document(message)) if message.starts_with(key)
        ));
    }
    let document = with_apps(serde_json::json!({
        "followMode": false,
        "tabletTextScale": 1.15,
        "desktopTextScale": null
    }));
    let update = manager
        .prepare_shell_update(manager.revision(), &document)
        .unwrap();
    manager.commit(update).unwrap();
    assert_eq!(
        manager.apps_follow(),
        AppsFollow {
            enabled: false,
            tablet_text_scaling_milli: Some(1150),
            desktop_text_scaling_milli: None,
        }
    );
    assert_eq!(manager.apps_scale(), 1.0);
}

fn with_presentation(presentation: Value) -> String {
    shell_document(serde_json::json!({
        "appearance": {"colorSchemePreference": "preferDark"},
        "presentation": presentation
    }))
}

#[test]
fn the_shells_presentation_section_is_validated() {
    let temporary = TemporaryDirectory::new("settings-presentation");
    let mut manager = SettingsManager::load_path(temporary.settings_path()).unwrap();
    for (presentation, key) in [
        (
            serde_json::json!("desktop"),
            "presentation must be an object",
        ),
        (
            serde_json::json!({"followKeyboard": "yes"}),
            "presentation.followKeyboard",
        ),
        (serde_json::json!({"mode": "phone"}), "presentation.mode"),
        (serde_json::json!({"mode": true}), "presentation.mode"),
        (
            serde_json::json!({"modeKeyboard": 1}),
            "presentation.modeKeyboard",
        ),
    ] {
        assert!(
            matches!(
                manager.prepare_shell_update(manager.revision(), &with_presentation(presentation.clone())),
                Err(SettingsError::Document(message)) if message.starts_with(key)
            ),
            "{presentation}"
        );
    }
    // What the shell and erhai-denial-setting write: following switched
    // off, and the presentation chosen last with the keyboard state it was
    // chosen with. Null stands for none chosen yet.
    for presentation in [
        serde_json::json!({"followKeyboard": false, "mode": "desktop", "modeKeyboard": true}),
        serde_json::json!({"followKeyboard": true, "mode": "tablet", "modeKeyboard": false}),
        serde_json::json!({"mode": null, "modeKeyboard": null}),
        serde_json::json!({}),
    ] {
        let update = manager
            .prepare_shell_update(manager.revision(), &with_presentation(presentation.clone()))
            .unwrap();
        manager.commit(update).unwrap();
        let served: Value = serde_json::from_str(&manager.document_json().unwrap()).unwrap();
        assert_eq!(served["presentation"], presentation);
    }
}

/// The top-level sections `deniald` of `eb17` (`dc537e1`) and `eb16.tp1`
/// (`ccadf12`) reads from the file, the same in both. Any other section it
/// keeps as it is and writes back unchanged, and their shells keep it too
/// (`SettingsDocumentProjection`).
const SECTIONS_AN_OLDER_DENIALD_READS: &[&str] = &[
    "version",
    "revision",
    "keyboard",
    "mouse",
    "touchpad",
    "color",
    "applicationEnvironment",
    "appearance",
    "apps",
    "layout",
    "power",
    "lockScreen",
    "rotationLock",
    "rotationLockSupported",
];

#[test]
fn the_presentation_is_stored_where_an_older_deniald_leaves_it_alone() {
    let temporary = TemporaryDirectory::new("settings-presentation-rollback");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    let presentation =
        serde_json::json!({"followKeyboard": true, "mode": "desktop", "modeKeyboard": true});
    let update = manager
        .prepare_shell_update(manager.revision(), &with_presentation(presentation.clone()))
        .unwrap();
    manager.commit(update).unwrap();

    // On disk: a section of its own, which no older release reads, and
    // nothing new in the sections they do.
    assert!(!SECTIONS_AN_OLDER_DENIALD_READS.contains(&"presentation"));
    let file: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert_eq!(file["presentation"], presentation);
    assert!(file["layout"].get("presentation").is_none());
    assert!(file["apps"].get("followKeyboard").is_none());
    assert_eq!(file["version"], SETTINGS_SCHEMA_VERSION);

    // This release reads it back as written.
    let reloaded = SettingsManager::load_path(path).unwrap();
    let served: Value = serde_json::from_str(&reloaded.document_json().unwrap()).unwrap();
    assert_eq!(served["presentation"], presentation);
}

#[test]
fn apps_follow_only_a_tablets_shell_and_only_while_switched_on() {
    let follow = AppsFollow {
        enabled: true,
        tablet_text_scaling_milli: Some(1150),
        desktop_text_scaling_milli: None,
    };
    assert_eq!(
        follow.shell_state(DesktopPresentation::Tablet, false),
        DesktopShellState {
            presentation: DesktopPresentation::Tablet,
            keyboard_attached: false,
            tablet_mode: true,
            text_scaling_milli: Some(1150),
        }
    );
    // Desktop presentation: no touch layouts, and with no desktop text
    // scale set the desktop's own setting stands.
    assert_eq!(
        follow.shell_state(DesktopPresentation::Desktop, true),
        DesktopShellState {
            presentation: DesktopPresentation::Desktop,
            keyboard_attached: true,
            tablet_mode: false,
            text_scaling_milli: None,
        }
    );
    // Switched off: the presentation and keyboard are still published, but
    // apps are told nothing to follow.
    let off = AppsFollow {
        enabled: false,
        ..follow
    };
    assert_eq!(
        off.shell_state(DesktopPresentation::Tablet, true),
        DesktopShellState {
            presentation: DesktopPresentation::Tablet,
            keyboard_attached: true,
            tablet_mode: false,
            text_scaling_milli: None,
        }
    );
}

/// Loads a complete document with `power` as its power section and returns
/// the migrated section, and whether the file was rewritten.
fn migrated_power(power: Value) -> (serde_json::Map<String, Value>, bool) {
    let temporary = TemporaryDirectory::new("settings-suspend-after");
    let path = temporary.settings_path();
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    // deniald completes and writes a bare document once.
    fs::write(&path, format!(r#"{{"version":{SETTINGS_SCHEMA_VERSION}}}"#)).unwrap();
    SettingsManager::load_path(path.clone()).unwrap();
    let mut complete: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    complete["power"] = power;
    let written = serde_json::to_vec(&complete).unwrap();
    fs::write(&path, &written).unwrap();
    let manager = SettingsManager::load_path(path.clone()).unwrap();
    let document: Value = serde_json::from_str(&manager.document_json().unwrap()).unwrap();
    let rewritten = fs::read(&path).unwrap() != written;
    (document["power"].as_object().unwrap().clone(), rewritten)
}

#[test]
fn a_suspend_timeout_no_longer_than_the_display_timeout_carries_over() {
    // The tablet's owner: the screen off after 30 min, sleep after 5 min,
    // which the shell had stretched to 30 min after the last touch.
    let (power, rewritten) = migrated_power(serde_json::json!({
        "idleDpmsTimeoutSeconds": 1800,
        "idleSuspendEnabled": true,
        "idleSuspendTimeoutSeconds": 300,
        "stayAwake": false,
        "powerButtonAction": "dpms",
    }));
    assert_eq!(power["idleSuspendAfterScreenOffSeconds"], 300);
    assert_eq!(power["idleSuspendEnabled"], true);
    assert_eq!(power["idleDpmsTimeoutSeconds"], 1800);
    // Kept for an older Denial.
    assert_eq!(power["idleSuspendTimeoutSeconds"], 300);
    assert!(rewritten);
    // Equal timeouts carry over too.
    let (power, _) = migrated_power(serde_json::json!({
        "idleDpmsTimeoutSeconds": 900,
        "idleSuspendTimeoutSeconds": 900,
    }));
    assert_eq!(power["idleSuspendAfterScreenOffSeconds"], 900);
}

#[test]
fn a_longer_suspend_timeout_keeps_what_was_left_after_the_screen_went_dark() {
    let (power, _) = migrated_power(serde_json::json!({
        "idleDpmsTimeoutSeconds": 900,
        "idleSuspendTimeoutSeconds": 1800,
    }));
    assert_eq!(power["idleSuspendAfterScreenOffSeconds"], 900);
    // A display timeout the document leaves out was the shell's 15 min.
    let (power, _) = migrated_power(serde_json::json!({"idleSuspendTimeoutSeconds": 2700}));
    assert_eq!(power["idleSuspendAfterScreenOffSeconds"], 1800);
    // Never shorter than half a minute.
    let (power, _) = migrated_power(serde_json::json!({
        "idleDpmsTimeoutSeconds": 900,
        "idleSuspendTimeoutSeconds": 910,
    }));
    assert_eq!(power["idleSuspendAfterScreenOffSeconds"], 30);
}

#[test]
fn suspend_migration_keeps_it_disabled_and_runs_once() {
    let (power, rewritten) = migrated_power(serde_json::json!({
        "idleDpmsTimeoutSeconds": 600,
        "idleSuspendEnabled": false,
        "idleSuspendTimeoutSeconds": 1200,
    }));
    assert_eq!(power["idleSuspendEnabled"], false);
    assert_eq!(power["idleSuspendAfterScreenOffSeconds"], 600);
    assert!(rewritten);

    // Already there: left as it is, the file untouched.
    let (power, rewritten) = migrated_power(serde_json::json!({
        "idleDpmsTimeoutSeconds": 1800,
        "idleSuspendTimeoutSeconds": 300,
        "idleSuspendAfterScreenOffSeconds": 120,
    }));
    assert_eq!(power["idleSuspendAfterScreenOffSeconds"], 120);
    assert!(!rewritten);

    // Nothing stored: the shell's default applies, nothing is written.
    let (power, rewritten) = migrated_power(serde_json::json!({"idleDpmsTimeoutSeconds": 30}));
    assert!(!power.contains_key("idleSuspendAfterScreenOffSeconds"));
    assert!(!rewritten);
}

#[test]
fn suspend_migration_follows_the_minutes_migration() {
    let temporary = TemporaryDirectory::new("settings-suspend-minutes");
    let path = temporary.settings_path();
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(
        &path,
        br#"{"version":29,"power":{"idleDpmsTimeoutMinutes":15,"idleSuspendTimeoutMinutes":45}}"#,
    )
    .unwrap();
    let manager = SettingsManager::load_path(path).unwrap();
    let document: Value = serde_json::from_str(&manager.document_json().unwrap()).unwrap();
    assert_eq!(document["power"]["idleSuspendTimeoutSeconds"], 2700);
    assert_eq!(document["power"]["idleSuspendAfterScreenOffSeconds"], 1800);
}

/// What `deniald` up to `eb16.tp1` accepts in `layout.windowLayout`: any
/// other value makes it reject the whole file and run on defaults.
fn older_deniald_accepts(file: &Value) -> bool {
    matches!(
        file["layout"]["windowLayout"].as_str(),
        Some("stacking" | "dwindle" | "scrolling")
    )
}

fn commit_window_layout(manager: &mut SettingsManager, layout: Value) {
    let update = manager
        .prepare_shell_update(
            manager.revision(),
            &shell_document(serde_json::json!({
                "appearance": {"colorSchemePreference": "preferDark"},
                "layout": layout
            })),
        )
        .unwrap();
    manager.commit(update).unwrap();
}

#[test]
fn screens_layout_is_stored_so_an_older_deniald_still_loads_the_file() {
    let temporary = TemporaryDirectory::new("settings-screens-layout");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    commit_window_layout(&mut manager, serde_json::json!({"windowLayout": "screens"}));
    assert_eq!(manager.window_layout_kind(), WindowLayoutKind::Screens);

    // On disk: a layout every release knows, the real one beside it.
    let file: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert!(older_deniald_accepts(&file));
    assert_eq!(file["layout"]["windowLayout"], "scrolling");
    assert_eq!(file["layout"]["windowLayoutVariant"], "screens");

    // Served to the shell and Settings as itself.
    let served: Value = serde_json::from_str(&manager.document_json().unwrap()).unwrap();
    assert_eq!(served["layout"]["windowLayout"], "screens");
    assert!(served["layout"].get("windowLayoutVariant").is_none());

    // This release reads it back, and an external edit of the file is no
    // change at all.
    let reloaded = SettingsManager::load_path(path.clone()).unwrap();
    assert_eq!(reloaded.window_layout_kind(), WindowLayoutKind::Screens);
    assert!(manager.prepare_external_reload().unwrap().is_none());

    // Leaving the layout leaves no variant behind.
    commit_window_layout(&mut manager, serde_json::json!({"windowLayout": "dwindle"}));
    let file: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert_eq!(file["layout"]["windowLayout"], "dwindle");
    assert!(file["layout"].get("windowLayoutVariant").is_none());
}

#[test]
fn a_stale_or_unknown_layout_variant_keeps_the_stored_layout() {
    let temporary = TemporaryDirectory::new("settings-layout-variant");
    let path = temporary.settings_path();
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    for (stored, variant, expected) in [
        // An older release changed the layout since: its choice stands.
        ("dwindle", "screens", WindowLayoutKind::Dwindle),
        // A layout from a newer release: its fallback stands.
        ("scrolling", "tiles", WindowLayoutKind::Scrolling),
        ("scrolling", "screens", WindowLayoutKind::Screens),
    ] {
        fs::write(
            &path,
            serde_json::to_vec(&serde_json::json!({
                "version": SETTINGS_SCHEMA_VERSION,
                "revision": 3,
                "layout": {"windowLayout": stored, "windowLayoutVariant": variant}
            }))
            .unwrap(),
        )
        .unwrap();
        let manager = SettingsManager::load_path(path.clone()).unwrap();
        assert_eq!(manager.window_layout_kind(), expected, "{stored} {variant}");
        let served: Value = serde_json::from_str(&manager.document_json().unwrap()).unwrap();
        assert!(served["layout"].get("windowLayoutVariant").is_none());
    }
}

#[test]
fn screens_layout_turns_workspaces_off_but_keeps_the_users_choice() {
    let temporary = TemporaryDirectory::new("settings-screens-workspaces");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path).unwrap();
    commit_window_layout(
        &mut manager,
        serde_json::json!({"windowLayout": "dwindle", "workspacesEnabled": true, "workspaceCount": 5}),
    );
    assert!(manager.workspace_settings().enabled);

    commit_window_layout(
        &mut manager,
        serde_json::json!({"windowLayout": "screens", "workspacesEnabled": true, "workspaceCount": 5}),
    );
    let workspaces = manager.workspace_settings();
    assert!(!workspaces.enabled);
    assert_eq!(workspaces.count, 5);
    let served: Value = serde_json::from_str(&manager.document_json().unwrap()).unwrap();
    assert_eq!(served["layout"]["workspacesEnabled"], true);

    commit_window_layout(
        &mut manager,
        serde_json::json!({"windowLayout": "dwindle", "workspacesEnabled": true, "workspaceCount": 5}),
    );
    assert!(manager.workspace_settings().enabled);
}

#[test]
fn the_shortcut_preset_is_its_own_section_older_releases_skip() {
    use crate::native_shortcut::ShortcutPreset;

    let temporary = TemporaryDirectory::new("settings-shortcut-preset");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    assert_eq!(manager.shortcut_preset(), ShortcutPreset::Standard);
    let before: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();

    // Settings writes it through the shell document, as any other key.
    let update = manager
        .prepare_shell_update(
            manager.revision(),
            &shell_document(serde_json::json!({
                "appearance": {"colorSchemePreference": "preferDark"},
                "shortcuts": {"preset": "mac"}
            })),
        )
        .unwrap();
    manager.commit(update).unwrap();
    assert_eq!(manager.shortcut_preset(), ShortcutPreset::Mac);

    // On disk it is one new top-level section. Releases up to eb17 read only
    // the sections they know (and keep the rest), and none of the sections
    // they parse strictly (keyboard, mouse, touchpad, color) changed.
    let file: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert_eq!(file["shortcuts"], serde_json::json!({"preset": "mac"}));
    for section in ["keyboard", "mouse", "touchpad", "color"] {
        assert_eq!(file.get(section), before.get(section), "{section}");
    }
    if let Some(value) = file.get("keyboard") {
        serde_json::from_value::<KeyboardSettings>(value.clone()).unwrap();
    }
    if let Some(value) = file.get("mouse") {
        serde_json::from_value::<MouseSettings>(value.clone()).unwrap();
    }
    if let Some(value) = file.get("touchpad") {
        serde_json::from_value::<TouchpadSettings>(value.clone()).unwrap();
    }
    if let Some(value) = file.get("color") {
        serde_json::from_value::<ColorSettings>(value.clone()).unwrap();
    }

    // This release reads it back.
    let reloaded = SettingsManager::load_path(path.clone()).unwrap();
    assert_eq!(reloaded.shortcut_preset(), ShortcutPreset::Mac);
}

#[test]
fn an_unknown_shortcut_preset_reads_as_the_standard_keys() {
    use crate::native_shortcut::ShortcutPreset;

    let temporary = TemporaryDirectory::new("settings-shortcut-preset-unknown");
    let path = temporary.settings_path();
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    for preset in [
        serde_json::json!("windows"),
        serde_json::json!(true),
        serde_json::json!(null),
    ] {
        fs::write(
            &path,
            serde_json::to_vec(&serde_json::json!({
                "version": SETTINGS_SCHEMA_VERSION,
                "revision": 3,
                "shortcuts": {"preset": preset}
            }))
            .unwrap(),
        )
        .unwrap();
        // The file loads: a value from a newer release rejects nothing.
        let manager = SettingsManager::load_path(path.clone()).unwrap();
        assert_eq!(manager.revision(), 3);
        assert_eq!(manager.shortcut_preset(), ShortcutPreset::Standard);
    }
}

#[test]
fn new_documents_seed_mobile_quick_tiles_without_changing_existing_users() {
    for mobile in [false, true] {
        let (document, _, _) = default_document(mobile);
        let raw = document["plugins"]["denial_desktop.mobile_quick_tiles"]
            .as_str()
            .expect("seeded mobile quick tiles JSON string");
        let parsed: Value = serde_json::from_str(raw).unwrap();
        assert_eq!(
            parsed,
            serde_json::json!({
                "visible": [
                    "builtin:wifi",
                    "builtin:bluetooth",
                    "builtin:mobile_data",
                    "builtin:desktop_mode",
                    "builtin:media",
                    "builtin:brightness",
                    "builtin:volume",
                    "builtin:dnd",
                    "builtin:auto_rotate",
                    "builtin:screen_recording",
                    "builtin:airplane_mode",
                    "builtin:power_profile",
                    "builtin:flashlight",
                    "builtin:trigger_points",
                ],
                "hidden": [
                    "builtin:saturation",
                ],
            })
        );
        parse_document(serde_json::to_string(&document).unwrap().as_bytes()).unwrap();
    }

    // A document without a saved quick-tile layout has Denial's: the
    // user's file holds only what the user changed.
    let temporary = TemporaryDirectory::new("settings-existing-quick-tiles");
    let path = temporary.settings_path();
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(&path, br#"{"version":30,"plugins":{}}"#).unwrap();
    let manager = SettingsManager::load_path(path.clone()).unwrap();
    let loaded: Value = serde_json::from_str(&manager.document_json().unwrap()).unwrap();
    assert!(loaded["plugins"]["denial_desktop.mobile_quick_tiles"].is_string());

    // Existing users with a customized layout keep it verbatim.
    let custom = r#"{"visible":["builtin:wifi"],"hidden":["builtin:bluetooth"]}"#;
    let custom_doc = serde_json::json!({
        "version": 30,
        "plugins": {
            "denial_desktop.mobile_quick_tiles": custom,
        },
    });
    fs::write(&path, custom_doc.to_string()).unwrap();
    let manager = SettingsManager::load_path(path).unwrap();
    let loaded: Value = serde_json::from_str(&manager.document_json().unwrap()).unwrap();
    assert_eq!(
        loaded["plugins"]["denial_desktop.mobile_quick_tiles"],
        custom
    );
}

#[test]
fn always_on_display_settings_default_on_and_follow_the_document() {
    let temporary = TemporaryDirectory::new("settings-always-on");
    let path = temporary.settings_path();
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(&path, br#"{"version":29}"#).unwrap();
    let manager = SettingsManager::load_path(path.clone()).unwrap();
    assert!(manager.always_on_display());
    assert!(manager.fingerprint_while_dark());

    fs::write(
        &path,
        br#"{"version":29,"lockScreen":{"alwaysOnDisplay":false,"fingerprintWhileDark":false}}"#,
    )
    .unwrap();
    let manager = SettingsManager::load_path(path).unwrap();
    assert!(!manager.always_on_display());
    assert!(!manager.fingerprint_while_dark());
}

#[test]
fn always_on_picture_follows_the_document_and_only_lets_its_app_through() {
    let temporary = TemporaryDirectory::new("settings-always-on-picture");
    let path = temporary.settings_path();
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    let read = |lock_screen: &str| {
        fs::write(
            &path,
            format!(r#"{{"version":30,"lockScreen":{lock_screen}}}"#),
        )
        .unwrap();
        SettingsManager::load_path(path.clone())
            .unwrap()
            .always_on_picture()
    };

    // Not chosen, or a value from a later version: any app, as before the
    // choice existed.
    assert_eq!(read("{}"), AlwaysOnPicture::Newest);
    assert_eq!(
        read(r#"{"alwaysOnApp":"org.example.Pet"}"#),
        AlwaysOnPicture::Newest
    );
    assert_eq!(
        read(r#"{"alwaysOnContent":"hologram"}"#),
        AlwaysOnPicture::Newest
    );
    assert!(AlwaysOnPicture::Newest.allows("anything"));

    for content in ["wallpaper", "clock"] {
        let chosen = read(&format!(
            r#"{{"alwaysOnContent":"{content}","alwaysOnApp":"org.example.Pet"}}"#
        ));
        assert_eq!(chosen, AlwaysOnPicture::Shell);
        assert!(!chosen.allows("org.example.Pet"));
    }

    let chosen = read(r#"{"alwaysOnContent":"app","alwaysOnApp":"org.example.Pet"}"#);
    assert!(chosen.allows("org.example.Pet"));
    assert!(!chosen.allows("org.example.Other"));
    assert!(!chosen.allows(""));

    // An app content without an app names nobody, a nameless surface included.
    let nobody = read(r#"{"alwaysOnContent":"app"}"#);
    assert!(!nobody.allows(""));
    assert!(!nobody.allows("org.example.Pet"));
}

#[test]
fn background_persist_coalesces_rapid_commits_and_flushes_on_drop() {
    let temporary = TemporaryDirectory::new("settings-bg-persist");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    // Long debounce ensures all three rapid commits coalesce into a single
    // disk write flushed synchronously when the manager drops.
    manager.enable_background_persist(Duration::from_secs(10));

    for size in [24, 32, 48] {
        let update = shell_document(serde_json::json!({
            "appearance": {
                "colorSchemePreference": "preferDark",
                "cursorSize": size
            }
        }));
        let prepared = manager
            .prepare_shell_update(manager.revision(), &update)
            .unwrap();
        manager.commit(prepared).unwrap();
    }

    assert_eq!(manager.cursor_size(), 48);
    // While debounced writes are pending, external reload ignores our stale disk image.
    assert!(manager.prepare_external_reload().unwrap().is_none());
    let worker_writes_before_drop = manager.persist_worker.as_ref().unwrap().write_count();
    assert_eq!(worker_writes_before_drop, 0);

    drop(manager);

    let reloaded = SettingsManager::load_path(path).unwrap();
    assert_eq!(reloaded.cursor_size(), 48);
}

#[test]
fn background_persist_keeps_writing_after_an_external_edit() {
    let temporary = TemporaryDirectory::new("settings-bg-external");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    manager.enable_background_persist(Duration::ZERO);
    let wait_for_writes = |manager: &SettingsManager, count: usize| {
        let worker = manager.persist_worker.as_ref().unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while worker.write_count() < count || worker.has_pending_or_in_flight() {
            assert!(
                Instant::now() < deadline,
                "the settings write never finished"
            );
            thread::sleep(Duration::from_millis(5));
        }
    };
    let set_cursor = |manager: &mut SettingsManager, size: u64| {
        let update = shell_document(serde_json::json!({
            "appearance": {
                "colorSchemePreference": "preferDark",
                "cursorSize": size
            }
        }));
        let prepared = manager
            .prepare_shell_update(manager.revision(), &update)
            .unwrap();
        manager.commit(prepared).unwrap();
    };

    set_cursor(&mut manager, 32);
    wait_for_writes(&manager, 1);

    let mut edited: serde_json::Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    edited["appearance"]["cursorSize"] = serde_json::json!(24);
    fs::write(&path, serde_json::to_vec_pretty(&edited).unwrap()).unwrap();
    let prepared = manager.prepare_external_reload().unwrap().unwrap();
    manager.commit(prepared).unwrap();
    assert_eq!(manager.cursor_size(), 24);
    wait_for_writes(&manager, 2);

    set_cursor(&mut manager, 48);
    wait_for_writes(&manager, 3);
    assert_eq!(SettingsManager::load_path(path).unwrap().cursor_size(), 48);
}

#[test]
fn prediction_languages_default_normalize_and_validate() {
    let temporary = TemporaryDirectory::new("settings-prediction-languages");
    let path = temporary.settings_path();
    let mut manager = SettingsManager::load_path(path.clone()).unwrap();
    assert_eq!(manager.prediction_languages(), &["en".to_owned()]);

    for (input, expected) in [
        (
            serde_json::json!(["en", "it", "de"]),
            vec!["en".to_owned(), "it".to_owned(), "de".to_owned()],
        ),
        (
            serde_json::json!(["IT", "en", "it"]),
            vec!["it".to_owned(), "en".to_owned()],
        ),
        (serde_json::json!([]), Vec::<String>::new()),
    ] {
        let document = shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "osk": {"predictionLanguages": input}
        }));
        let prepared = manager
            .prepare_shell_update(manager.revision(), &document)
            .unwrap();
        manager.commit(prepared).unwrap();
        assert_eq!(manager.prediction_languages(), expected.as_slice());
        assert_eq!(
            SettingsManager::load_path(path.clone())
                .unwrap()
                .prediction_languages(),
            expected.as_slice()
        );
    }

    for invalid in [
        serde_json::json!("en"),
        serde_json::json!([1]),
        serde_json::json!([""]),
        serde_json::json!(["en/us"]),
        serde_json::json!(["aaaaaaaaaaaaaaaaa"]),
        serde_json::json!(["en", "de", "es", "fr", "it", "nl", "pt", "pl", "sv"]),
    ] {
        let document = shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "osk": {"predictionLanguages": invalid}
        }));
        assert!(matches!(
            manager.prepare_shell_update(manager.revision(), &document),
            Err(SettingsError::Document(_))
        ));
    }

    // Active prediction language narrows multi-language predictions and
    // falls back to all enabled languages when null or no longer enabled.
    for (languages, active, expected) in [
        (
            serde_json::json!(["it", "en"]),
            serde_json::json!(null),
            vec!["it".to_owned(), "en".to_owned()],
        ),
        (
            serde_json::json!(["it", "en"]),
            serde_json::json!("IT"),
            vec!["it".to_owned()],
        ),
        (
            serde_json::json!(["it", "en"]),
            serde_json::json!("en"),
            vec!["en".to_owned()],
        ),
        (
            serde_json::json!(["it", "en"]),
            serde_json::json!("de"),
            vec!["it".to_owned(), "en".to_owned()],
        ),
        (
            serde_json::json!(["it"]),
            serde_json::json!("it"),
            vec!["it".to_owned()],
        ),
    ] {
        let document = shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "osk": {
                "predictionLanguages": languages,
                "activePredictionLanguage": active,
            }
        }));
        let prepared = manager
            .prepare_shell_update(manager.revision(), &document)
            .unwrap();
        manager.commit(prepared).unwrap();
        assert_eq!(manager.active_prediction_languages(), expected);
    }

    for invalid_active in [serde_json::json!(42), serde_json::json!("bad/code")] {
        let document = shell_document(serde_json::json!({
            "appearance": {"colorSchemePreference": "preferDark"},
            "osk": {
                "predictionLanguages": ["en", "it"],
                "activePredictionLanguage": invalid_active,
            }
        }));
        assert!(matches!(
            manager.prepare_shell_update(manager.revision(), &document),
            Err(SettingsError::Document(_))
        ));
    }
}

fn defaults_manager(
    temporary: &TemporaryDirectory,
    defaults: Value,
    user: Option<Value>,
) -> (SettingsManager, PathBuf) {
    let path = temporary.settings_path();
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    let defaults_path = temporary.0.join("xdg/denial/settings.json");
    fs::create_dir_all(defaults_path.parent().unwrap()).unwrap();
    fs::write(&defaults_path, defaults.to_string()).unwrap();
    if let Some(user) = user {
        fs::write(&path, user.to_string()).unwrap();
    }
    let missing = temporary.0.join("missing/denial/settings.json");
    let manager = SettingsManager::load_paths(StorePaths {
        settings: path,
        defaults_candidates: vec![missing, defaults_path.clone()],
        runtime: Some(temporary.0.join("runtime/denial/settings.json")),
        shell_defaults: Some(
            temporary
                .0
                .join("state/denial/shell-settings-defaults.json"),
        ),
    })
    .unwrap();
    (manager, defaults_path)
}

fn on_disk(manager: &SettingsManager) -> Value {
    serde_json::from_slice(&fs::read(manager.path()).unwrap()).unwrap()
}

fn effective(manager: &SettingsManager) -> Value {
    serde_json::from_str(&manager.document_json().unwrap()).unwrap()
}

#[test]
fn a_new_session_starts_from_the_system_defaults_and_writes_no_copy() {
    let temporary = TemporaryDirectory::new("settings-defaults-new");
    let (manager, _) = defaults_manager(
        &temporary,
        serde_json::json!({
            "version": SETTINGS_SCHEMA_VERSION,
            "revision": 77,
            "rotationLockSupported": true,
            "apps": {"scale": 1.25},
            "appearance": {"cursorSize": 40},
            "layout": {"workspacesEnabled": true},
            "power": {"suspendMode": "systemDefault"},
        }),
        None,
    );
    assert_eq!(manager.cursor_size(), 40);
    assert!(manager.workspace_settings().enabled);
    let document = effective(&manager);
    assert_eq!(document["apps"]["scale"], 1.25);
    assert_eq!(document["power"]["suspendMode"], "systemDefault");
    // The session owns the revision; the system's defaults lie over
    // Denial's own, which give what they leave out.
    assert_eq!(document["revision"], 1);
    assert!(document["plugins"]["denial_desktop.mobile_quick_tiles"].is_string());
    assert_eq!(
        on_disk(&manager),
        serde_json::json!({"version": SETTINGS_SCHEMA_VERSION, "revision": 1})
    );
}

#[test]
fn the_user_file_holds_only_what_differs_from_the_defaults() {
    let temporary = TemporaryDirectory::new("settings-defaults-changes");
    let (mut manager, _) = defaults_manager(
        &temporary,
        serde_json::json!({
            "version": SETTINGS_SCHEMA_VERSION,
            "apps": {"scale": 1.25},
            "layout": {"clipboardTrayExtent": 160.0},
            "applicationEnvironment": {"default": {"QT_QPA_PLATFORM": "wayland", "KEEP": "1"}},
        }),
        Some(serde_json::json!({
            "version": SETTINGS_SCHEMA_VERSION,
            "revision": 5,
            "keyboard": {"repeatRateHz": 30},
            "applicationEnvironment": {"default": {"QT_QPA_PLATFORM": null}},
        })),
    );
    // Validation ran on the merged document: the partial keyboard is valid.
    assert_eq!(manager.keyboard().repeat_rate_hz, 30);
    let document = effective(&manager);
    assert_eq!(
        document["applicationEnvironment"]["default"],
        serde_json::json!({"QT_QPA_PLATFORM": null, "KEEP": "1"})
    );

    // The shell sends the whole document. A value equal to the default by
    // value is dropped, one set back to it follows the system again, and a
    // change is kept.
    let mut whole = document.as_object().unwrap().clone();
    whole.remove("rotationLockSupported");
    whole["apps"]["scale"] = serde_json::json!(1.25);
    whole["layout"]["clipboardTrayExtent"] = serde_json::json!(160);
    whole.insert(
        "lockScreen".to_owned(),
        serde_json::json!({"callsApp": "org.example.Calls"}),
    );
    let prepared = manager
        .prepare_shell_update(manager.revision(), &serde_json::to_string(&whole).unwrap())
        .unwrap();
    manager.commit(prepared).unwrap();
    let saved = on_disk(&manager);
    assert_eq!(saved["revision"], manager.revision());
    assert_eq!(saved["lockScreen"]["callsApp"], "org.example.Calls");
    assert_eq!(saved["keyboard"], serde_json::json!({"repeatRateHz": 30}));
    assert_eq!(
        saved["applicationEnvironment"],
        serde_json::json!({"default": {"QT_QPA_PLATFORM": null}})
    );
    for key in [
        "apps",
        "layout",
        "rotationLock",
        "mouse",
        "touchpad",
        "color",
        "appearance",
    ] {
        assert!(saved.get(key).is_none(), "{key} was written: {saved}");
    }
}

#[test]
fn the_lock_screens_camera_app_is_the_setting_or_ours() {
    for (value, app) in [
        (serde_json::json!({}), "org.denialwm.Camera"),
        (serde_json::json!({"cameraApp": ""}), "org.denialwm.Camera"),
        (serde_json::json!({"cameraApp": 3}), "org.denialwm.Camera"),
        (
            serde_json::json!({"cameraApp": "org.example.Cam"}),
            "org.example.Cam",
        ),
        (
            serde_json::json!({"cameraApp": "org.example.Cam.desktop"}),
            "org.example.Cam",
        ),
    ] {
        let temporary = TemporaryDirectory::new("settings-lock-camera");
        let (manager, _) = defaults_manager(
            &temporary,
            serde_json::json!({"version": SETTINGS_SCHEMA_VERSION}),
            Some(serde_json::json!({"version": SETTINGS_SCHEMA_VERSION, "lockScreen": value})),
        );
        assert_eq!(manager.camera_app(), app);
    }
}

#[test]
fn defaults_and_the_user_file_reload_live() {
    let temporary = TemporaryDirectory::new("settings-defaults-reload");
    let (mut manager, defaults_path) = defaults_manager(
        &temporary,
        serde_json::json!({"version": SETTINGS_SCHEMA_VERSION, "appearance": {"cursorSize": 40}}),
        Some(serde_json::json!({
            "version": SETTINGS_SCHEMA_VERSION,
            "appearance": {"cursorSize": 48},
        })),
    );
    assert_eq!(manager.cursor_size(), 48);

    // Removing the key from the user's file returns it to the default.
    fs::write(
        manager.path(),
        serde_json::json!({"version": SETTINGS_SCHEMA_VERSION}).to_string(),
    )
    .unwrap();
    let prepared = manager.prepare_external_reload().unwrap().unwrap();
    manager.commit(prepared).unwrap();
    assert_eq!(manager.cursor_size(), 40);

    // A new default reaches the user.
    fs::write(
        &defaults_path,
        serde_json::json!({"version": SETTINGS_SCHEMA_VERSION, "appearance": {"cursorSize": 56}})
            .to_string(),
    )
    .unwrap();
    let prepared = manager.prepare_external_reload().unwrap().unwrap();
    manager.commit(prepared).unwrap();
    assert_eq!(manager.cursor_size(), 56);
    assert!(manager.prepare_external_reload().unwrap().is_none());

    // An invalid change keeps the last valid defaults.
    fs::write(
        &defaults_path,
        b"{\"version\": 30, \"apps\": {\"scale\": 9}}",
    )
    .unwrap();
    assert!(manager.prepare_external_reload().is_err());
    assert_eq!(manager.cursor_size(), 56);

    // Without defaults, the user's file is the whole document again.
    fs::remove_file(&defaults_path).unwrap();
    let prepared = manager.prepare_external_reload().unwrap().unwrap();
    manager.commit(prepared).unwrap();
    assert_eq!(manager.cursor_size(), DEFAULT_CURSOR_SIZE);
}

#[test]
fn invalid_defaults_at_startup_are_ignored() {
    let temporary = TemporaryDirectory::new("settings-defaults-invalid");
    let (manager, _) = defaults_manager(
        &temporary,
        serde_json::json!({"version": SETTINGS_SCHEMA_VERSION, "apps": {"scale": 9}}),
        Some(serde_json::json!({
            "version": SETTINGS_SCHEMA_VERSION,
            "appearance": {"cursorSize": 48},
        })),
    );
    assert_eq!(manager.cursor_size(), 48);
    assert!(manager.layers.system().is_none());
}

#[test]
fn a_layout_group_set_in_part_keeps_what_it_sets() {
    let parsed = parse_document(
        serde_json::json!({
            "version": SETTINGS_SCHEMA_VERSION,
            "layout": {"workspacesEnabled": true, "scrollingLayoutWheelSpeed": 2.0},
        })
        .to_string()
        .as_bytes(),
    )
    .unwrap();
    assert!(parsed.typed.workspace_settings.enabled);
    assert_eq!(
        parsed.typed.workspace_settings.count,
        DEFAULT_WORKSPACE_COUNT
    );
    assert_eq!(parsed.document["layout"]["scrollingLayoutWheelSpeed"], 2.0);
    assert!(parsed.migrated);
}

fn store_paths(temporary: &TemporaryDirectory) -> StorePaths {
    let settings = temporary.settings_path();
    fs::create_dir_all(settings.parent().unwrap()).unwrap();
    StorePaths {
        settings,
        defaults_candidates: Vec::new(),
        runtime: Some(temporary.0.join("runtime/denial/settings.json")),
        shell_defaults: Some(
            temporary
                .0
                .join("state/denial/shell-settings-defaults.json"),
        ),
    }
}

fn runtime_copy(temporary: &TemporaryDirectory) -> Value {
    serde_json::from_slice(&fs::read(temporary.0.join("runtime/denial/settings.json")).unwrap())
        .unwrap()
}

#[test]
fn the_shell_declares_its_defaults_and_the_user_file_keeps_only_changes() {
    let temporary = TemporaryDirectory::new("settings-shell-defaults");
    let mut manager = SettingsManager::load_paths(store_paths(&temporary)).unwrap();
    let declared = serde_json::json!({
        "lockScreen": {"callsApp": "org.example.Calls", "fingerprintUnlock": true},
        "power": {"suspendMode": "systemDefault", "idleDpmsTimeoutSeconds": 900},
        "keyboard": {"repeatRateHz": 99},
    });
    let mut whole = effective(&manager).as_object().unwrap().clone();
    whole.remove("rotationLockSupported");
    // The shell's whole projection: its defaults, and one change of its user.
    whole.insert(
        "lockScreen".to_owned(),
        serde_json::json!({"callsApp": "org.example.Calls", "fingerprintUnlock": false}),
    );
    whole.insert(
        "power".to_owned(),
        serde_json::json!({"suspendMode": "systemDefault", "idleDpmsTimeoutSeconds": 900}),
    );
    whole.insert("shellDefaults".to_owned(), declared);
    let request = serde_json::to_string(&whole).unwrap();
    let prepared = manager
        .prepare_shell_update(manager.revision(), &request)
        .unwrap();
    manager.commit(prepared).unwrap();

    let saved = on_disk(&manager);
    assert_eq!(
        saved["lockScreen"],
        serde_json::json!({"fingerprintUnlock": false})
    );
    assert!(saved.get("shellDefaults").is_none());
    // Denial's own default for the profile lies over the shell's.
    let mobile = denial_core::environment::mobile_shell_profile();
    assert_eq!(saved.get("power").is_some(), mobile, "{saved}");
    let document = effective(&manager);
    assert!(document.get("shellDefaults").is_none());
    assert_eq!(document["lockScreen"]["callsApp"], "org.example.Calls");
    // Input devices are never the shell's to default.
    assert_ne!(document["keyboard"]["repeatRateHz"], 99);
    assert_eq!(
        runtime_copy(&temporary)["lockScreen"]["fingerprintUnlock"],
        false
    );

    // The same document again changes nothing: no revision, no write.
    let revision = manager.revision();
    let bytes = fs::read(manager.path()).unwrap();
    let prepared = manager.prepare_shell_update(revision, &request).unwrap();
    manager.commit(prepared).unwrap();
    assert_eq!(manager.revision(), revision);
    assert_eq!(fs::read(manager.path()).unwrap(), bytes);

    // The next session has the shell's defaults before the shell starts.
    drop(manager);
    let mut manager = SettingsManager::load_paths(store_paths(&temporary)).unwrap();
    let document = effective(&manager);
    assert_eq!(document["lockScreen"]["callsApp"], "org.example.Calls");
    assert_eq!(document["lockScreen"]["fingerprintUnlock"], false);
    assert_eq!(
        runtime_copy(&temporary)["lockScreen"]["callsApp"],
        "org.example.Calls"
    );

    // A newer shell changes a default. Its first write still carries the
    // old value it read; the user never set it, so the new default applies.
    let mut whole = document.as_object().unwrap().clone();
    whole.remove("rotationLockSupported");
    whole.insert(
        "shellDefaults".to_owned(),
        serde_json::json!({
            "lockScreen": {"callsApp": "org.example.NewCalls", "fingerprintUnlock": true},
            "power": {"suspendMode": "systemDefault", "idleDpmsTimeoutSeconds": 900},
        }),
    );
    let prepared = manager
        .prepare_shell_update(manager.revision(), &serde_json::to_string(&whole).unwrap())
        .unwrap();
    manager.commit(prepared).unwrap();
    let document = effective(&manager);
    assert_eq!(document["lockScreen"]["callsApp"], "org.example.NewCalls");
    assert_eq!(document["lockScreen"]["fingerprintUnlock"], false);
    assert_eq!(
        on_disk(&manager)["lockScreen"],
        serde_json::json!({"fingerprintUnlock": false})
    );
}

#[test]
fn an_old_spelling_in_the_user_file_wins_over_a_default() {
    let temporary = TemporaryDirectory::new("settings-defaults-old-spelling");
    let (manager, _) = defaults_manager(
        &temporary,
        serde_json::json!({
            "version": SETTINGS_SCHEMA_VERSION,
            "power": {"idleLockTimeoutSeconds": 60},
        }),
        Some(serde_json::json!({
            "version": 29,
            "power": {"idleLockTimeoutMinutes": 5},
        })),
    );
    let document = effective(&manager);
    assert_eq!(document["power"]["idleLockTimeoutSeconds"], 300);
    assert!(document["power"].get("idleLockTimeoutMinutes").is_none());
}

#[test]
fn tones_survive_shell_updates_native_saves_and_a_restart() {
    let temporary = TemporaryDirectory::new("settings-tones");
    let (mut manager, _) = defaults_manager(&temporary, serde_json::json!({}), None);
    assert_eq!(manager.notification_tone(), "");
    assert!((manager.notification_volume() - 0.6).abs() < 1e-6);
    assert!(!manager.do_not_disturb());

    let tones = serde_json::json!({
        "ringtone": "/tones/Aurora.wav",
        "messageTone": "none",
        "notificationTone": "/tones/Bloom.wav",
        "alarmTone": "/tones/Horizon.wav",
        "notificationVolume": 0.25,
        "vibrateForCalls": false
    });
    let document = shell_document(serde_json::json!({
        "appearance": {"colorSchemePreference": "preferDark"},
        "notifications": {"doNotDisturb": true},
        "sound": tones
    }));
    let update = manager
        .prepare_shell_update(manager.revision(), &document)
        .unwrap();
    manager.commit(update).unwrap();
    // The volume keys write the same section on their own.
    manager.set_ringing_volume(Ringing::Call, 0.5).unwrap();
    drop(manager);

    let manager = SettingsManager::load_path(temporary.settings_path()).unwrap();
    assert_eq!(manager.notification_tone(), "/tones/Bloom.wav");
    assert!((manager.notification_volume() - 0.25).abs() < 1e-6);
    assert!(manager.do_not_disturb());
    assert!((manager.ringing_volume(Ringing::Call) - 0.5).abs() < 1e-6);
    for source in [
        serde_json::from_str::<Value>(&manager.document_json().unwrap()).unwrap(),
        runtime_copy(&temporary),
    ] {
        for (key, value) in tones.as_object().unwrap() {
            assert_eq!(&source["sound"][key], value, "{key}");
        }
    }
}

#[test]
fn ring_volume_defaults_clamps_and_publishes_runtime_immediately() {
    let temporary = TemporaryDirectory::new("settings-ring-volume");
    let (mut manager, _) = defaults_manager(&temporary, serde_json::json!({}), None);
    manager.enable_background_persist(Duration::from_secs(10));
    assert!((manager.ringing_volume(Ringing::Call) - 0.8).abs() < 1e-6);

    let (prev, next) = manager.set_ringing_volume(Ringing::Call, 0.354).unwrap();
    assert!((prev - 0.8).abs() < 1e-6);
    assert!((next - 0.35).abs() < 1e-6);
    assert!((manager.ringing_volume(Ringing::Call) - 0.35).abs() < 1e-6);

    // The runtime copy must reflect the new ring volume before the 10 s disk
    // debounce elapses so live ringtone adjustments react immediately.
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        if runtime_copy(&temporary)["sound"]["ringVolume"] == serde_json::json!(0.35) {
            break;
        }
        assert!(Instant::now() < deadline, "runtime settings did not update");
        thread::sleep(Duration::from_millis(5));
    }

    let (_, clamped_low) = manager.set_ringing_volume(Ringing::Call, -0.2).unwrap();
    assert_eq!(clamped_low, 0.0);
    let (_, clamped_high) = manager.set_ringing_volume(Ringing::Call, 1.5).unwrap();
    assert_eq!(clamped_high, 1.0);

    // An alarm has its own, and is never silent.
    assert_eq!(manager.ringing_volume(Ringing::Alarm), 0.8);
    let (_, lowest) = manager.set_ringing_volume(Ringing::Alarm, 0.0).unwrap();
    assert_eq!(lowest, 0.15);
    assert_eq!(manager.ringing_volume(Ringing::Alarm), 0.15);
    assert_eq!(manager.ringing_volume(Ringing::Call), 1.0);
}
