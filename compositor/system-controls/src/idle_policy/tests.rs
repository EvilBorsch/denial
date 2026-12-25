use super::*;

fn output(id: u64) -> OutputId {
    OutputId(id)
}

fn configuration(
    lock_timeout: Option<Duration>,
    dpms_timeout: Option<Duration>,
    suspend_timeout: Option<Duration>,
) -> IdlePolicyConfiguration {
    IdlePolicyConfiguration {
        lock_timeout,
        dpms_timeout,
        suspend_timeout,
        suspend_mode: SuspendMode::SystemDefault,
        idle_sleep: IdleSleep::Suspend,
        power_button_action: PowerButtonAction::Dpms,
        power_button_long_press: PowerButtonLongPress::Nothing,
        lock_after_screen_off: None,
    }
}

fn packet(flags: u8, lock_ms: u64, dpms_ms: u64, suspend_ms: u64) -> [u8; PACKET_BYTES] {
    let mut packet = [0; PACKET_BYTES];
    packet[0] = PACKET_VERSION;
    packet[1] = flags;
    packet[8..16].copy_from_slice(&lock_ms.to_le_bytes());
    packet[16..24].copy_from_slice(&dpms_ms.to_le_bytes());
    packet[24..32].copy_from_slice(&suspend_ms.to_le_bytes());
    packet
}

#[test]
fn packet_is_versioned_bounded_ordered_and_preserves_optional_actions() {
    assert_eq!(
        decode_configuration(&packet(
            LOCK_ENABLED | DPMS_ENABLED,
            60_000,
            120_000,
            180_000
        ))
        .unwrap(),
        configuration(
            Some(Duration::from_secs(60)),
            Some(Duration::from_secs(120)),
            None,
        )
    );
    assert_eq!(
        decode_configuration(&0u64.to_le_bytes()).unwrap(),
        IdlePolicyConfiguration::default()
    );
    assert_eq!(
        decode_configuration(&60_000u64.to_le_bytes()).unwrap(),
        configuration(None, Some(Duration::from_secs(60)), None)
    );
    assert!(matches!(
        decode_configuration(&[0; 7]),
        Err(IdlePolicyPacketError::InvalidSize(7))
    ));
    assert!(matches!(
        decode_configuration(&packet(0x80, 1, 1, 1)),
        Err(IdlePolicyPacketError::InvalidFlags(0x80))
    ));
    let mut selected_mode = packet(0, 1, 1, 1);
    selected_mode[2] = SuspendMode::Deep as u8;
    assert_eq!(
        decode_configuration(&selected_mode).unwrap().suspend_mode,
        SuspendMode::Deep
    );
    selected_mode[3] = PowerButtonAction::Hibernate as u8;
    assert_eq!(
        decode_configuration(&selected_mode)
            .unwrap()
            .power_button_action,
        PowerButtonAction::Hibernate
    );
    let mut suspend_mode_configuration = selected_mode;
    suspend_mode_configuration[0] = SUSPEND_MODE_CONFIGURATION_PACKET_VERSION;
    suspend_mode_configuration[3] = 0;
    assert_eq!(
        decode_configuration(&suspend_mode_configuration)
            .unwrap()
            .power_button_action,
        PowerButtonAction::Dpms
    );
    let mut legacy_configuration = selected_mode;
    legacy_configuration[0] = LEGACY_CONFIGURATION_PACKET_VERSION;
    legacy_configuration[2] = 0;
    legacy_configuration[3] = 0;
    assert_eq!(
        decode_configuration(&legacy_configuration)
            .unwrap()
            .suspend_mode,
        SuspendMode::SystemDefault
    );
    selected_mode[2] = 9;
    assert!(matches!(
        decode_configuration(&selected_mode),
        Err(IdlePolicyPacketError::InvalidSuspendMode(9))
    ));
    selected_mode[2] = 0x63;
    assert!(matches!(
        decode_configuration(&selected_mode),
        Err(IdlePolicyPacketError::InvalidIdleSleep(6))
    ));
    selected_mode[2] = SuspendMode::SystemDefault as u8;
    selected_mode[3] = 9;
    assert!(matches!(
        decode_configuration(&selected_mode),
        Err(IdlePolicyPacketError::InvalidPowerButtonAction(9))
    ));
    assert!(matches!(
        decode_configuration(&packet(0, 0, 1, 1)),
        Err(IdlePolicyPacketError::ZeroTimeout("lock"))
    ));
    // The suspend counts from the screen going dark: it may be shorter than
    // the lock and display timeouts.
    assert_eq!(
        decode_configuration(&packet(
            LOCK_ENABLED | DPMS_ENABLED | SUSPEND_ENABLED,
            2_000,
            3_000,
            1_000
        ))
        .unwrap(),
        configuration(
            Some(Duration::from_secs(2)),
            Some(Duration::from_secs(3)),
            Some(Duration::from_secs(1)),
        )
    );
    let too_large = u64::try_from(MAX_TIMEOUT.as_millis()).unwrap() + 1;
    assert!(matches!(
        decode_configuration(&packet(0, 1, 1, too_large)),
        Err(IdlePolicyPacketError::TimeoutTooLarge {
            action: "suspend",
            milliseconds,
        }) if milliseconds == too_large
    ));
}

#[test]
fn version_five_packs_the_long_press_over_the_power_button_action() {
    let mut packet = packet(0, 1, 1, 1);
    packet[3] = (PowerButtonLongPress::PowerMenu as u8) << 4 | PowerButtonAction::Suspend as u8;
    let configuration = decode_configuration(&packet).unwrap();
    assert_eq!(
        configuration.power_button_action,
        PowerButtonAction::Suspend
    );
    assert_eq!(
        configuration.power_button_long_press,
        PowerButtonLongPress::PowerMenu
    );
    packet[3] = 5 << 4;
    assert!(matches!(
        decode_configuration(&packet),
        Err(IdlePolicyPacketError::InvalidPowerButtonLongPress(5))
    ));
    // Version 4 has no long press: its high nibble is the action's.
    packet[0] = SCREEN_OFF_LOCK_PACKET_VERSION;
    packet[3] = 1 << 4;
    assert!(matches!(
        decode_configuration(&packet),
        Err(IdlePolicyPacketError::InvalidPowerButtonAction(0x10))
    ));
    packet[3] = PowerButtonAction::PowerOff as u8;
    assert_eq!(
        decode_configuration(&packet)
            .unwrap()
            .power_button_long_press,
        PowerButtonLongPress::Nothing
    );
}

#[test]
fn held_power_button_is_a_long_press_only_while_its_toggle_waits() {
    let start = Instant::now();
    let mut button = PowerButton::default();
    button.note_key("pmic", true, true, start);
    assert!(!button.take_toggle(true));
    assert!(!button.take_long_press(start + LONG_PRESS / 2));
    assert_eq!(
        button.limit_dispatch_timeout(start, Duration::from_secs(1)),
        LONG_PRESS
    );
    assert!(button.take_long_press(start + LONG_PRESS));
    button.note_key("pmic", false, true, start + LONG_PRESS * 2);
    assert!(!button.take_toggle(true), "the long press took the release");

    // A short press still toggles on release.
    button.note_key("pmic", true, true, start);
    button.note_key("pmic", false, true, start + LONG_PRESS / 2);
    assert!(!button.take_long_press(start + LONG_PRESS));
    assert!(button.take_toggle(true));

    // A press that acted at once, as on a dark screen, holds no long press.
    button.note_key("pmic", true, false, start);
    assert!(button.take_toggle(false));
    assert!(!button.take_long_press(start + LONG_PRESS));
    assert_eq!(
        button.limit_dispatch_timeout(start, Duration::from_secs(1)),
        Duration::from_secs(1)
    );

    // Volume Down makes it a screenshot, never a long press.
    button.note_key("pmic", false, false, start);
    button.note_key("pmic", true, true, start);
    assert_eq!(button.note_volume_down(true, true), VolumeDownRoute::Take);
    assert!(!button.take_long_press(start + LONG_PRESS));
}

#[test]
fn media_playback_packet_is_one_known_byte() {
    assert_eq!(decode_media_playback(&[0]), Some(false));
    assert_eq!(decode_media_playback(&[1]), Some(true));
    for packet in [&[][..], &[2], &[1, 0]] {
        assert_eq!(decode_media_playback(packet), None);
    }
}

#[test]
fn display_power_packet_is_one_known_byte() {
    assert_eq!(decode_display_power(&[1]), Ok(DisplayPowerRequest::Off));
    assert_eq!(decode_display_power(&[2]), Ok(DisplayPowerRequest::On));
    for packet in [&[][..], &[0], &[3], &[1, 0]] {
        assert_eq!(
            decode_display_power(packet),
            Err(DisplayPowerPacketError::InvalidPacket)
        );
    }
}

#[test]
fn power_button_system_actions_map_to_logind_methods() {
    assert_eq!(PowerButtonAction::Dpms.logind_method(), None);
    assert_eq!(PowerButtonAction::Suspend.logind_method(), Some("Suspend"));
    assert_eq!(
        PowerButtonAction::Hibernate.logind_method(),
        Some("Hibernate")
    );
    assert_eq!(
        PowerButtonAction::PowerOff.logind_method(),
        Some("PowerOff")
    );
}

#[test]
fn power_button_toggles_once_per_press_and_consumes_release() {
    let mut button = PowerButton::default();
    button.note_key("pmic", true, false, Instant::now());
    assert!(button.take_toggle(false));
    button.note_key("pmic", true, false, Instant::now());
    button.note_key("pmic", false, false, Instant::now());
    assert!(!button.take_toggle(false));
    button.note_key("pmic", true, false, Instant::now());
    assert!(button.take_toggle(false));
    button.remove_device("pmic");
    button.note_key("pmic", true, false, Instant::now());
    assert!(button.take_toggle(false));
}

#[test]
fn two_power_presses_in_one_dispatch_leave_power_unchanged() {
    let mut button = PowerButton::default();
    for _ in 0..2 {
        button.note_key("pmic", true, false, Instant::now());
        button.note_key("pmic", false, false, Instant::now());
    }
    assert!(!button.take_toggle(false));
}

#[test]
fn two_power_presses_in_one_dispatch_still_wake_a_dark_screen() {
    let mut button = PowerButton::default();
    for _ in 0..2 {
        button.note_key("pmic", true, false, Instant::now());
        button.note_key("pmic", false, false, Instant::now());
    }
    assert!(button.take_wake());
    assert!(!button.take_wake());
    assert!(!button.take_toggle(false));
}

#[test]
fn power_then_volume_down_takes_a_screenshot_instead_of_the_toggle() {
    let mut button = PowerButton::default();
    button.note_key("pmic", true, true, Instant::now());
    assert!(!button.take_toggle(true), "waits for the release");
    assert_eq!(button.note_volume_down(true, true), VolumeDownRoute::Take);
    assert!(button.take_screenshot());
    button.note_key("pmic", false, true, Instant::now());
    assert!(!button.take_toggle(true));
    assert_eq!(button.note_volume_down(false, true), VolumeDownRoute::Take);
    assert!(!button.take_screenshot());
}

#[test]
fn volume_down_then_power_takes_a_screenshot_and_no_volume_step() {
    let mut button = PowerButton::default();
    assert_eq!(
        button.note_volume_down(true, true),
        VolumeDownRoute::HoldBack
    );
    button.note_key("pmic", true, true, Instant::now());
    assert!(button.take_screenshot());
    assert!(
        !button.take_held_volume_down(),
        "the press never reaches the seat"
    );
    button.note_key("pmic", false, true, Instant::now());
    assert!(!button.take_toggle(true));
    assert_eq!(button.note_volume_down(false, true), VolumeDownRoute::Take);
}

#[test]
fn held_back_volume_down_is_delivered_when_power_does_not_follow() {
    let mut button = PowerButton::default();
    assert_eq!(
        button.note_volume_down(true, true),
        VolumeDownRoute::HoldBack
    );
    assert!(button.take_held_volume_down());
    assert_eq!(
        button.note_volume_down(false, true),
        VolumeDownRoute::Deliver
    );

    // A quick tap releases before the wait ends.
    assert_eq!(
        button.note_volume_down(true, true),
        VolumeDownRoute::HoldBack
    );
    assert_eq!(
        button.note_volume_down(false, true),
        VolumeDownRoute::DeliverHeldPress
    );
    assert!(!button.take_held_volume_down());

    // Power after the press went through: a screenshot, the keys stay volume.
    assert_eq!(
        button.note_volume_down(true, true),
        VolumeDownRoute::HoldBack
    );
    assert!(button.take_held_volume_down());
    button.note_key("pmic", true, true, Instant::now());
    assert!(button.take_screenshot());
    button.note_key("pmic", false, true, Instant::now());
    assert_eq!(
        button.note_volume_down(false, true),
        VolumeDownRoute::Deliver
    );
}

#[test]
fn power_alone_toggles_on_release_with_chords_and_volume_stays_volume() {
    let mut button = PowerButton::default();
    button.note_key("pmic", true, true, Instant::now());
    button.note_key("pmic", false, true, Instant::now());
    assert!(button.take_toggle(true));
    assert!(!button.take_screenshot());

    // Without chords, Volume Down never waits or joins Power.
    button.note_key("pmic", true, false, Instant::now());
    assert_eq!(
        button.note_volume_down(true, false),
        VolumeDownRoute::Deliver
    );
    assert!(button.take_toggle(false));
    assert!(!button.take_screenshot());
    assert_eq!(
        button.note_volume_down(false, false),
        VolumeDownRoute::Deliver
    );
}

#[test]
fn volume_down_double_press_requests_t3_voice_toggle_when_enabled() {
    let mut button = PowerButton::default();
    let t0 = Instant::now();
    assert_eq!(
        button.note_volume_down_with_double_press(true, false, true, t0),
        VolumeDownRoute::Deliver
    );
    assert_eq!(
        button.note_volume_down_with_double_press(
            false,
            false,
            true,
            t0 + Duration::from_millis(60),
        ),
        VolumeDownRoute::Deliver
    );
    assert!(!button.take_t3_voice_toggle());

    // Second press within 380 ms is absorbed and triggers voice toggle.
    assert_eq!(
        button.note_volume_down_with_double_press(
            true,
            false,
            true,
            t0 + Duration::from_millis(200),
        ),
        VolumeDownRoute::Take
    );
    assert!(button.take_t3_voice_toggle());
    assert!(!button.take_t3_voice_toggle());
    assert_eq!(
        button.note_volume_down_with_double_press(
            false,
            false,
            true,
            t0 + Duration::from_millis(240),
        ),
        VolumeDownRoute::Take
    );

    // Slow repeat outside the 380 ms window does not trigger voice toggle.
    let t1 = t0 + Duration::from_secs(2);
    assert_eq!(
        button.note_volume_down_with_double_press(true, false, true, t1),
        VolumeDownRoute::Deliver
    );
    assert_eq!(
        button.note_volume_down_with_double_press(
            false,
            false,
            true,
            t1 + Duration::from_millis(50),
        ),
        VolumeDownRoute::Deliver
    );
    assert_eq!(
        button.note_volume_down_with_double_press(
            true,
            false,
            true,
            t1 + Duration::from_millis(500),
        ),
        VolumeDownRoute::Deliver
    );
    assert!(!button.take_t3_voice_toggle());
}

#[test]
fn power_button_wakes_double_tap_and_external_blank_and_resets_idle() {
    let now = Instant::now();
    let mut policy = IdlePolicy::default();
    policy.blank_now([(output(1), true)], now);
    assert_eq!(
        policy.toggle_now([(output(1), false)], now).power_requests,
        [IdlePowerRequest {
            output: output(1),
            powered: true,
        }]
    );
    assert!(policy.note_activity(now).is_empty());
    assert_eq!(
        policy.toggle_now([(output(1), true)], now).power_requests,
        [IdlePowerRequest {
            output: output(1),
            powered: false,
        }]
    );
    policy.note_external_power_request(output(1), false);
    assert_eq!(
        policy.toggle_now([(output(1), false)], now).power_requests,
        [IdlePowerRequest {
            output: output(1),
            powered: true,
        }]
    );
    assert_eq!(policy.last_activity, now);
}

#[test]
fn idle_inhibitor_cannot_undo_a_power_button_blank() {
    let now = Instant::now();
    let mut policy = IdlePolicy::default();
    policy.toggle_now([(output(1), true)], now);
    assert!(
        policy
            .evaluate(now, true, [(output(1), false)])
            .power_requests
            .is_empty()
    );
    assert_eq!(
        policy.toggle_now([(output(1), false)], now).power_requests,
        [IdlePowerRequest {
            output: output(1),
            powered: true,
        }]
    );
}

#[test]
fn power_button_locks_when_blanking_but_does_not_relock_on_wake() {
    let now = Instant::now();
    let mut policy = IdlePolicy::default();
    policy.configure(
        configuration(Some(Duration::from_secs(300)), None, None),
        now,
    );
    let sleep = policy.toggle_now([(output(1), true)], now);
    assert!(sleep.lock);
    assert!(!sleep.suspend);
    assert!(!sleep.power_requests[0].powered);

    let wake = policy.toggle_now([(output(1), false)], now);
    assert!(!wake.lock);
    assert!(!wake.suspend);
    assert!(wake.power_requests[0].powered);
    assert!(!policy.toggle_now([], now).lock);
}

#[test]
fn power_button_does_not_lock_when_locking_is_off() {
    let now = Instant::now();
    let mut policy = IdlePolicy::default();
    policy.configure(configuration(None, None, None), now);
    let sleep = policy.toggle_now([(output(1), true)], now);
    assert!(!sleep.lock);
    assert!(!sleep.power_requests[0].powered);
}

#[test]
fn explicit_blank_uses_native_input_to_wake_without_an_idle_timeout() {
    let started = Instant::now();
    let mut policy = IdlePolicy::default();
    assert_eq!(
        policy.blank_now([(output(1), true), (output(2), false)], started),
        [IdlePowerRequest {
            output: output(1),
            powered: false,
        }]
    );
    assert_eq!(
        policy.note_activity(started),
        [IdlePowerRequest {
            output: output(1),
            powered: true,
        }]
    );
}

#[test]
fn inactivity_triggers_lock_dpms_and_suspend_once_in_threshold_order() {
    let started = Instant::now();
    let mut policy = IdlePolicy::default();
    policy.configure(
        configuration(
            Some(Duration::from_secs(5)),
            Some(Duration::from_secs(10)),
            Some(Duration::from_secs(5)),
        ),
        started,
    );

    let lock = policy.evaluate(
        started + Duration::from_secs(5),
        false,
        [(output(1), true), (output(2), false)],
    );
    assert!(lock.lock);
    assert!(!lock.suspend);
    assert!(lock.power_requests.is_empty());

    let dpms = policy.evaluate(
        started + Duration::from_secs(10),
        false,
        [(output(1), true), (output(2), false)],
    );
    assert!(!dpms.lock);
    assert!(!dpms.suspend);
    assert_eq!(
        dpms.power_requests,
        [IdlePowerRequest {
            output: output(1),
            powered: false,
        }]
    );
    // The compositor commits the power-off: the suspend counts from there.
    policy.note_outputs_dark(true, started + Duration::from_secs(10));
    assert_eq!(
        policy.next_deadline(),
        Some(started + Duration::from_secs(15))
    );
    assert!(
        !policy
            .evaluate(
                started + Duration::from_secs(14),
                false,
                [(output(1), false), (output(2), false)],
            )
            .suspend
    );

    let suspend = policy.evaluate(
        started + Duration::from_secs(15),
        false,
        [(output(1), false), (output(2), false)],
    );
    assert!(!suspend.lock);
    assert!(suspend.suspend);
    assert!(suspend.power_requests.is_empty());
    assert!(
        policy
            .evaluate(
                started + Duration::from_secs(20),
                false,
                [(output(1), false)],
            )
            .eq(&IdlePolicyActions::default())
    );

    assert_eq!(
        policy.note_activity(started + Duration::from_secs(21)),
        [IdlePowerRequest {
            output: output(1),
            powered: true,
        }]
    );
    assert!(
        policy
            .evaluate(
                started + Duration::from_secs(26),
                false,
                [(output(1), true)],
            )
            .lock
    );
}

#[test]
fn cover_sleep_cannot_requeue_idle_suspend_before_logind_reports_resume() {
    let started = Instant::now();
    let mut policy = IdlePolicy::default();
    policy.configure(
        configuration(None, None, Some(Duration::from_secs(5))),
        started,
    );
    let panel = [(output(1), false)];
    policy.evaluate(started, false, panel);
    policy.note_sleep_preparing();

    let waking = started + Duration::from_secs(6);
    assert_eq!(policy.next_deadline(), None);
    assert!(!policy.evaluate(waking, false, panel).suspend);

    policy.note_resume(true, waking);
    assert!(!policy.evaluate(waking, false, panel).suspend);
    assert!(
        policy
            .evaluate(waking + Duration::from_secs(5), false, panel)
            .suspend
    );
}

#[test]
fn resume_without_input_suspends_again_after_a_fresh_interval() {
    let started = Instant::now();
    let mut policy = IdlePolicy::default();
    policy.configure(
        configuration(
            Some(Duration::from_secs(5)),
            Some(Duration::from_secs(10)),
            Some(Duration::from_secs(5)),
        ),
        started,
    );
    policy.evaluate(started + Duration::from_secs(5), false, [(output(1), true)]);
    policy.evaluate(
        started + Duration::from_secs(10),
        false,
        [(output(1), true)],
    );
    policy.note_outputs_dark(true, started + Duration::from_secs(10));
    assert!(
        policy
            .evaluate(
                started + Duration::from_secs(15),
                false,
                [(output(1), false)]
            )
            .suspend
    );
    assert_eq!(policy.next_deadline(), None);

    // An alarm wakes the system; `Instant` did not advance during sleep. The
    // screen stays dark, and the suspend counts again from the resume.
    let resumed = started + Duration::from_secs(16);
    policy.note_resume(true, resumed);
    assert_eq!(
        policy.next_deadline(),
        Some(resumed + Duration::from_secs(5))
    );
    let early = policy.evaluate(
        resumed + Duration::from_secs(1),
        false,
        [(output(1), false)],
    );
    assert!(!early.suspend);
    assert!(early.power_requests.is_empty());

    let again = policy.evaluate(
        resumed + Duration::from_secs(5),
        false,
        [(output(1), false)],
    );
    assert!(again.suspend);
    assert!(again.power_requests.is_empty());

    // A touch still lights the screen the idle policy blanked.
    assert_eq!(
        policy.note_activity(resumed + Duration::from_secs(20)),
        [IdlePowerRequest {
            output: output(1),
            powered: true,
        }]
    );
}

#[test]
fn the_suspend_counts_from_the_committed_display_power_off() {
    let started = Instant::now();
    let mut policy = IdlePolicy::default();
    policy.configure(
        configuration(
            None,
            Some(Duration::from_secs(10)),
            Some(Duration::from_secs(5)),
        ),
        started,
    );

    let first = policy.evaluate(
        started + Duration::from_secs(10),
        false,
        [(output(1), true)],
    );
    assert!(!first.suspend);
    assert_eq!(first.power_requests.len(), 1);
    // Not dark yet: nothing to count from.
    assert_eq!(policy.next_deadline(), None);
    assert!(
        !policy
            .evaluate(
                started + Duration::from_secs(10),
                false,
                [(output(1), true)],
            )
            .suspend
    );

    let committed = started + Duration::from_millis(10_200);
    policy.note_outputs_dark(true, committed);
    assert_eq!(
        policy.next_deadline(),
        Some(committed + Duration::from_secs(5))
    );
    assert!(
        !policy
            .evaluate(
                started + Duration::from_secs(15),
                false,
                [(output(1), false)],
            )
            .suspend
    );
    assert!(
        policy
            .evaluate(
                committed + Duration::from_secs(5),
                false,
                [(output(1), false)]
            )
            .suspend
    );
}

#[test]
fn equal_lock_and_dpms_thresholds_delay_lock_until_after_display_off() {
    let started = Instant::now();
    let mut policy = IdlePolicy::default();
    policy.configure(
        configuration(
            Some(Duration::from_secs(10)),
            Some(Duration::from_secs(10)),
            None,
        ),
        started,
    );

    let display_off = policy.evaluate(
        started + Duration::from_secs(10),
        false,
        [(output(1), true)],
    );
    assert!(!display_off.lock);
    assert_eq!(
        display_off.power_requests,
        [IdlePowerRequest {
            output: output(1),
            powered: false,
        }]
    );
    assert_eq!(
        policy.next_deadline(),
        Some(started + Duration::from_secs(15))
    );
    assert!(
        policy
            .evaluate(
                started + Duration::from_secs(14),
                false,
                [(output(1), false)],
            )
            .eq(&IdlePolicyActions::default())
    );

    let lock = policy.evaluate(
        started + Duration::from_secs(15),
        false,
        [(output(1), false)],
    );
    assert!(lock.lock);
    assert!(lock.power_requests.is_empty());
}

#[test]
fn the_suspend_does_not_wait_for_a_later_idle_lock() {
    // The sleep transition locks the session before the system sleeps.
    let started = Instant::now();
    let mut policy = IdlePolicy::default();
    policy.configure(
        configuration(
            Some(Duration::from_secs(60)),
            Some(Duration::from_secs(10)),
            Some(Duration::from_secs(5)),
        ),
        started,
    );
    let display_off = policy.evaluate(
        started + Duration::from_secs(10),
        false,
        [(output(1), true)],
    );
    assert_eq!(display_off.power_requests.len(), 1);
    policy.note_outputs_dark(true, started + Duration::from_secs(10));
    let suspend = policy.evaluate(
        started + Duration::from_secs(15),
        false,
        [(output(1), false)],
    );
    assert!(suspend.suspend);
    assert!(!suspend.lock);
}

#[test]
fn disabled_dpms_does_not_delay_an_equal_configured_lock_timeout() {
    let started = Instant::now();
    let mut policy = IdlePolicy::default();
    policy.configure(
        configuration(Some(Duration::from_secs(10)), None, None),
        started,
    );

    assert!(
        policy
            .evaluate(
                started + Duration::from_secs(10),
                false,
                [(output(1), true)],
            )
            .lock
    );
}

#[test]
fn inhibition_resets_every_action_and_can_wake_a_blanked_output() {
    let started = Instant::now();
    let mut policy = IdlePolicy::default();
    policy.configure(
        configuration(
            Some(Duration::from_secs(5)),
            Some(Duration::from_secs(10)),
            Some(Duration::from_secs(15)),
        ),
        started,
    );
    assert!(
        !policy
            .evaluate(
                started + Duration::from_secs(10),
                false,
                [(output(7), true)],
            )
            .power_requests[0]
            .powered
    );
    assert_eq!(
        policy
            .evaluate(
                started + Duration::from_secs(11),
                true,
                [(output(7), false)],
            )
            .power_requests,
        [IdlePowerRequest {
            output: output(7),
            powered: true,
        }]
    );
    assert!(
        policy
            .evaluate(started + Duration::from_secs(50), true, [(output(7), true)],)
            .eq(&IdlePolicyActions::default())
    );
    assert!(
        policy
            .evaluate(
                started + Duration::from_secs(51),
                false,
                [(output(7), true)],
            )
            .eq(&IdlePolicyActions::default())
    );
    assert!(
        policy
            .evaluate(
                started + Duration::from_secs(56),
                false,
                [(output(7), true)],
            )
            .lock
    );
}

#[test]
fn manual_power_request_is_not_undone_by_activity() {
    let started = Instant::now();
    let mut policy = IdlePolicy::default();
    policy.configure(
        configuration(None, Some(Duration::from_secs(1)), None),
        started,
    );
    policy.evaluate(started + Duration::from_secs(1), false, [(output(3), true)]);
    policy.note_external_power_request(output(3), false);
    assert!(
        policy
            .note_activity(started + Duration::from_secs(2))
            .is_empty()
    );
}

#[test]
fn hardware_wake_is_one_way_targets_one_output_and_resets_idle() {
    let now = Instant::now();
    let mut policy = IdlePolicy::default();
    policy.configure(configuration(None, Some(Duration::from_secs(1)), None), now);
    policy.blank_now([(output(1), true), (output(2), true)], now);
    policy.note_external_power_request(output(1), false);
    let request = policy.wake_output_now(output(1), now + Duration::from_secs(2));
    assert_eq!(
        request,
        IdlePowerRequest {
            output: output(1),
            powered: true
        }
    );
    assert!(policy.blanked_outputs.contains(&output(2)));
    assert_eq!(
        policy.wake_output_now(output(1), now + Duration::from_secs(2)),
        request
    );
    assert!(
        policy
            .evaluate(
                now + Duration::from_millis(2500),
                false,
                [(output(1), true), (output(2), false)]
            )
            .power_requests
            .is_empty()
    );
}

#[test]
fn screen_off_lock_delay_is_a_version_four_flag() {
    let mut delayed = packet(
        DPMS_ENABLED | SCREEN_OFF_LOCK_ENABLED,
        60_000,
        30_000,
        60_000,
    );
    delayed[4..8].copy_from_slice(&5_000u32.to_le_bytes());
    assert_eq!(
        decode_configuration(&delayed)
            .unwrap()
            .lock_after_screen_off,
        Some(Duration::from_secs(5))
    );
    let mut at_once = delayed;
    at_once[4..8].fill(0);
    assert_eq!(
        decode_configuration(&at_once)
            .unwrap()
            .lock_after_screen_off,
        Some(Duration::ZERO)
    );
    let mut stray = delayed;
    stray[1] = DPMS_ENABLED;
    assert_eq!(
        decode_configuration(&stray),
        Err(IdlePolicyPacketError::NonZeroReservedBytes)
    );
    let mut older = at_once;
    older[0] = POWER_BUTTON_CONFIGURATION_PACKET_VERSION;
    assert_eq!(
        decode_configuration(&older),
        Err(IdlePolicyPacketError::InvalidFlags(
            DPMS_ENABLED | SCREEN_OFF_LOCK_ENABLED
        ))
    );
}

#[test]
fn power_button_locks_after_the_screen_off_delay_unless_woken() {
    let now = Instant::now();
    let mut policy = IdlePolicy::default();
    policy.configure(
        IdlePolicyConfiguration {
            lock_after_screen_off: Some(Duration::from_secs(5)),
            ..configuration(None, None, None)
        },
        now,
    );
    let sleep = policy.toggle_now([(output(1), true)], now);
    assert!(!sleep.lock);
    assert_eq!(policy.next_deadline(), Some(now + Duration::from_secs(5)));
    // Playback holds idling off, not the lock of a screen turned off.
    assert!(
        !policy
            .evaluate(now + Duration::from_secs(4), true, [(output(1), false)])
            .lock
    );
    assert!(
        policy
            .evaluate(now + Duration::from_secs(5), true, [(output(1), false)])
            .lock
    );
    assert_eq!(policy.next_deadline(), None);

    policy.toggle_now([(output(1), false)], now);
    policy.toggle_now([(output(1), true)], now);
    policy.toggle_now([(output(1), false)], now + Duration::from_secs(1));
    assert_eq!(policy.next_deadline(), None);
    assert!(
        !policy
            .evaluate(now + Duration::from_secs(9), false, [(output(1), true)])
            .lock
    );
}

#[test]
fn idle_screen_off_starts_the_lock_delay_and_zero_locks_with_it() {
    let now = Instant::now();
    let dpms = Duration::from_secs(30);
    let mut policy = IdlePolicy::default();
    policy.configure(
        IdlePolicyConfiguration {
            lock_after_screen_off: Some(Duration::from_secs(10)),
            ..configuration(None, Some(dpms), None)
        },
        now,
    );
    let off = policy.evaluate(now + dpms, false, [(output(1), true)]);
    assert!(!off.power_requests[0].powered);
    assert!(!off.lock);
    assert_eq!(
        policy.next_deadline(),
        Some(now + dpms + Duration::from_secs(10))
    );
    assert!(
        policy
            .evaluate(
                now + dpms + Duration::from_secs(10),
                false,
                [(output(1), false)]
            )
            .lock
    );

    let mut policy = IdlePolicy::default();
    policy.configure(
        IdlePolicyConfiguration {
            lock_after_screen_off: Some(Duration::ZERO),
            ..configuration(None, Some(dpms), None)
        },
        now,
    );
    assert!(policy.evaluate(now + dpms, false, [(output(1), true)]).lock);
    let mut policy = IdlePolicy::default();
    policy.configure(
        IdlePolicyConfiguration {
            lock_after_screen_off: Some(Duration::ZERO),
            ..configuration(None, None, None)
        },
        now,
    );
    assert!(policy.toggle_now([(output(1), true)], now).lock);
}

fn phone_beside_desk(now: Instant) -> IdlePolicy {
    let mut policy = IdlePolicy::default();
    policy.configure(
        configuration(
            Some(Duration::from_secs(300)),
            Some(Duration::from_secs(30)),
            Some(Duration::from_secs(600)),
        ),
        now,
    );
    assert!(!policy.set_phone_with_desk(Some(output(1)), now));
    policy
}

#[test]
fn power_button_beside_a_desk_toggles_only_the_phone_and_never_locks() {
    let now = Instant::now();
    let mut policy = phone_beside_desk(now);
    let off = policy.toggle_now([(output(1), true), (output(2), true)], now);
    assert_eq!(
        off.power_requests,
        vec![IdlePowerRequest {
            output: output(1),
            powered: false,
        }]
    );
    assert!(!off.lock);
    // Typing at the desk does not light the phone again.
    assert!(
        policy
            .note_activity(now + Duration::from_secs(1))
            .is_empty()
    );
    let on = policy.toggle_now([(output(1), false), (output(2), true)], now);
    assert_eq!(
        on.power_requests,
        vec![IdlePowerRequest {
            output: output(1),
            powered: true,
        }]
    );
}

#[test]
fn phone_panel_idles_on_its_own_clock_beside_a_desk() {
    let now = Instant::now();
    let mut policy = phone_beside_desk(now);
    let later = now + Duration::from_secs(31);
    // The desk was in use the whole time; the phone was not touched.
    policy.note_activity(later - Duration::from_secs(1));
    assert_eq!(
        policy.evaluate_phone(later, false, true),
        Some(IdlePowerRequest {
            output: output(1),
            powered: false,
        })
    );
    let actions = policy.evaluate(later, false, [(output(1), true), (output(2), true)]);
    assert!(actions.power_requests.is_empty());
    assert!(!actions.lock && !actions.suspend);
    // A phone video holds its panel lit.
    let mut policy = phone_beside_desk(now);
    assert_eq!(policy.evaluate_phone(later, true, true), None);
}

#[test]
fn desk_idle_leaves_the_phone_to_its_own_clock_and_never_suspends_while_lit() {
    let now = Instant::now();
    let mut policy = phone_beside_desk(now);
    policy.note_phone_touch(now + Duration::from_secs(29));
    let actions = policy.evaluate(
        now + Duration::from_secs(31),
        false,
        [(output(1), true), (output(2), true)],
    );
    assert_eq!(
        actions.power_requests,
        vec![IdlePowerRequest {
            output: output(2),
            powered: false,
        }]
    );
    let actions = policy.evaluate(
        now + Duration::from_secs(700),
        false,
        [(output(1), true), (output(2), false)],
    );
    assert!(!actions.suspend);
}

#[test]
fn desk_leaving_a_dark_phone_locks_it() {
    let now = Instant::now();
    let mut policy = phone_beside_desk(now);
    policy.toggle_now([(output(1), true), (output(2), true)], now);
    assert!(policy.set_phone_with_desk(None, now));
    let mut policy = phone_beside_desk(now);
    assert!(!policy.set_phone_with_desk(None, now));
}

fn sleep_test_policy(started: Instant) -> IdlePolicy {
    let mut policy = IdlePolicy::default();
    policy.configure(
        configuration(
            Some(Duration::from_secs(5)),
            Some(Duration::from_secs(10)),
            Some(Duration::from_secs(5)),
        ),
        started,
    );
    policy
}

/// The display timeout as the compositor carries it out: the power-off is
/// asked for and committed at `at`.
fn idle_screen_off(policy: &mut IdlePolicy, at: Instant) {
    let dpms = policy.evaluate(at, false, [(output(1), true)]);
    assert_eq!(
        dpms.power_requests,
        [IdlePowerRequest {
            output: output(1),
            powered: false,
        }]
    );
    policy.note_outputs_dark(true, at);
}

#[test]
fn sleep_inhibitor_lets_the_screen_lock_and_go_dark_but_holds_suspend_off() {
    let started = Instant::now();
    let mut policy = sleep_test_policy(started);
    policy.set_sleep_inhibited(true, started + Duration::from_secs(1));

    let lock = policy.evaluate(started + Duration::from_secs(5), false, [(output(1), true)]);
    assert!(lock.lock);
    idle_screen_off(&mut policy, started + Duration::from_secs(10));

    let held = policy.evaluate(
        started + Duration::from_secs(15),
        false,
        [(output(1), false)],
    );
    assert!(!held.suspend);
    assert!(held.suspend_withheld);
    // Reported once; nothing more to wait for, so the loop sleeps until the
    // inhibitor's end wakes it.
    assert!(
        policy
            .evaluate(
                started + Duration::from_secs(60),
                false,
                [(output(1), false)],
            )
            .eq(&IdlePolicyActions::default())
    );
    assert_eq!(policy.next_deadline(), None);

    // The inhibitor ends: a full suspend timeout counts from there, and the
    // dark, locked screen stays as it is.
    let released = started + Duration::from_secs(100);
    policy.set_sleep_inhibited(false, released);
    assert_eq!(
        policy.next_deadline(),
        Some(released + Duration::from_secs(5))
    );
    let early = policy.evaluate(
        released + Duration::from_secs(4),
        false,
        [(output(1), false)],
    );
    assert!(early.eq(&IdlePolicyActions::default()));
    let suspend = policy.evaluate(
        released + Duration::from_secs(5),
        false,
        [(output(1), false)],
    );
    assert!(suspend.suspend);
    assert!(!suspend.suspend_withheld);
    assert!(suspend.power_requests.is_empty());
    assert!(!suspend.lock);
}

#[test]
fn a_sleep_inhibitor_that_ended_while_the_screen_was_lit_moves_nothing() {
    let started = Instant::now();
    let mut policy = sleep_test_policy(started);
    policy.set_sleep_inhibited(true, started + Duration::from_secs(1));
    // Repeating the same state is no edge.
    policy.set_sleep_inhibited(true, started + Duration::from_secs(2));
    policy.set_sleep_inhibited(false, started + Duration::from_secs(3));
    // Repeated releases do not move the deadline again.
    policy.set_sleep_inhibited(false, started + Duration::from_secs(4));

    policy.evaluate(started + Duration::from_secs(5), false, [(output(1), true)]);
    idle_screen_off(&mut policy, started + Duration::from_secs(10));
    assert_eq!(
        policy.next_deadline(),
        Some(started + Duration::from_secs(15))
    );
    assert!(
        !policy
            .evaluate(
                started + Duration::from_secs(14),
                false,
                [(output(1), false)],
            )
            .suspend
    );
    assert!(
        policy
            .evaluate(
                started + Duration::from_secs(15),
                false,
                [(output(1), false)],
            )
            .suspend
    );
}

#[test]
fn the_idle_sleep_rides_in_the_high_nibble_of_the_suspend_mode_byte() {
    let mut sleep = packet(SUSPEND_ENABLED, 60_000, 60_000, 60_000);
    sleep[2] = (IdleSleep::SuspendThenHibernate as u8) << 4 | SuspendMode::Deep as u8;
    let decoded = decode_configuration(&sleep).unwrap();
    assert_eq!(decoded.idle_sleep, IdleSleep::SuspendThenHibernate);
    assert_eq!(decoded.suspend_mode, SuspendMode::Deep);
    assert_eq!(
        decoded.idle_sleep.power_action().logind_method(),
        Some("SuspendThenHibernate")
    );

    sleep[2] = 3 << 4;
    assert_eq!(
        decode_configuration(&sleep),
        Err(IdlePolicyPacketError::InvalidIdleSleep(3))
    );
}

#[test]
fn a_version_5_packet_still_suspends() {
    let mut older = packet(SUSPEND_ENABLED, 60_000, 60_000, 60_000);
    older[0] = LONG_PRESS_PACKET_VERSION;
    older[2] = SuspendMode::S2Idle as u8;
    let decoded = decode_configuration(&older).unwrap();
    assert_eq!(decoded.idle_sleep, IdleSleep::Suspend);
    assert_eq!(decoded.suspend_mode, SuspendMode::S2Idle);

    // Before version 6 the high nibble was never sent: it is no sleep.
    older[2] = 1 << 4;
    assert_eq!(
        decode_configuration(&older),
        Err(IdlePolicyPacketError::InvalidSuspendMode(1 << 4))
    );
}

#[test]
fn activity_under_a_sleep_inhibitor_restarts_the_interval_and_the_report() {
    let started = Instant::now();
    let mut policy = sleep_test_policy(started);
    policy.set_sleep_inhibited(true, started);
    policy.evaluate(started + Duration::from_secs(5), false, [(output(1), true)]);
    idle_screen_off(&mut policy, started + Duration::from_secs(10));
    assert!(
        policy
            .evaluate(
                started + Duration::from_secs(15),
                false,
                [(output(1), false)],
            )
            .suspend_withheld
    );

    let touched = started + Duration::from_secs(20);
    assert_eq!(
        policy.note_activity(touched),
        [IdlePowerRequest {
            output: output(1),
            powered: true,
        }]
    );
    policy.note_outputs_dark(false, touched);
    assert!(
        policy
            .evaluate(touched + Duration::from_secs(5), false, [(output(1), true)])
            .lock
    );
    idle_screen_off(&mut policy, touched + Duration::from_secs(10));
    let held = policy.evaluate(
        touched + Duration::from_secs(15),
        false,
        [(output(1), false)],
    );
    assert!(held.suspend_withheld);
    assert!(!held.suspend);
}

#[test]
fn end_of_a_sleep_inhibitor_asks_again_for_a_refused_suspend() {
    let started = Instant::now();
    let mut policy = sleep_test_policy(started);
    policy.evaluate(started + Duration::from_secs(5), false, [(output(1), true)]);
    idle_screen_off(&mut policy, started + Duration::from_secs(10));
    // logind refused this one: an inhibitor appeared just before it.
    assert!(
        policy
            .evaluate(
                started + Duration::from_secs(15),
                false,
                [(output(1), false)],
            )
            .suspend
    );
    policy.set_sleep_inhibited(true, started + Duration::from_secs(16));
    assert_eq!(policy.next_deadline(), None);
    policy.set_sleep_inhibited(false, started + Duration::from_secs(30));
    assert!(
        !policy
            .evaluate(
                started + Duration::from_secs(34),
                false,
                [(output(1), false)],
            )
            .suspend
    );
    assert!(
        policy
            .evaluate(
                started + Duration::from_secs(35),
                false,
                [(output(1), false)],
            )
            .suspend
    );
}

/// The idle policy on the charger asks for suspend 5 s after the screen went
/// dark at 10 s; logind prepares the sleep and reports back at 16 s whether
/// the system slept.
fn suspend_on_line_power(started: Instant, slept: bool) -> (IdlePolicy, Instant, bool) {
    let mut policy = sleep_test_policy(started);
    policy.set_line_power(true, started);
    policy.evaluate(started + Duration::from_secs(5), false, [(output(1), true)]);
    idle_screen_off(&mut policy, started + Duration::from_secs(10));
    assert!(
        policy
            .evaluate(
                started + Duration::from_secs(15),
                false,
                [(output(1), false)],
            )
            .suspend
    );
    policy.note_sleep_preparing();
    let resumed = started + Duration::from_secs(16);
    let waits = policy.note_resume(slept, resumed);
    (policy, resumed, waits)
}

#[test]
fn on_the_charger_a_refused_suspend_waits_for_the_user() {
    let started = Instant::now();
    // The kernel keeps the system awake while a wall charger charges it.
    let (mut policy, resumed, waits) = suspend_on_line_power(started, false);
    assert!(waits);

    // The screen stays dark and the lock and display timeouts run as after
    // any resume, but nothing asks for suspend again: not after the suspend
    // timeout, not an hour later, not when a sleep inhibitor comes and goes.
    let dark = [(output(1), false)];
    for after in [5, 30, 3600] {
        let actions = policy.evaluate(resumed + Duration::from_secs(after), false, dark);
        assert!(!actions.suspend);
        assert!(!actions.suspend_rearmed);
        assert!(actions.power_requests.is_empty());
    }
    assert_eq!(policy.next_deadline(), None);
    policy.set_sleep_inhibited(true, resumed + Duration::from_secs(3700));
    policy.set_sleep_inhibited(false, resumed + Duration::from_secs(3800));
    assert!(
        !policy
            .evaluate(resumed + Duration::from_secs(3900), false, dark)
            .suspend
    );
    assert_eq!(policy.next_deadline(), None);

    // The user touches the tablet: the screen lights, the wait ends, and it
    // is reported once.
    let touched = resumed + Duration::from_secs(7200);
    assert_eq!(
        policy.note_activity(touched),
        [IdlePowerRequest {
            output: output(1),
            powered: true,
        }]
    );
    policy.note_outputs_dark(false, touched);
    assert!(
        policy
            .evaluate(touched, false, [(output(1), true)])
            .suspend_rearmed
    );
    assert!(
        !policy
            .evaluate(touched, false, [(output(1), true)])
            .suspend_rearmed
    );

    // Once the screen goes dark again, the suspend is tried once more after
    // its timeout; refused again, it waits again.
    idle_screen_off(&mut policy, touched + Duration::from_secs(10));
    assert!(
        policy
            .evaluate(touched + Duration::from_secs(15), false, dark)
            .suspend
    );
    policy.note_sleep_preparing();
    assert!(policy.note_resume(false, touched + Duration::from_secs(16)));
    assert!(
        !policy
            .evaluate(touched + Duration::from_secs(60), false, dark)
            .suspend
    );
}

#[test]
fn unplugging_the_charger_lets_a_refused_suspend_try_again() {
    let started = Instant::now();
    let (mut policy, resumed, waits) = suspend_on_line_power(started, false);
    assert!(waits);
    let dark = [(output(1), false)];
    assert!(
        !policy
            .evaluate(resumed + Duration::from_secs(30), false, dark)
            .suspend
    );
    // Still on line power: nothing changes.
    policy.set_line_power(true, resumed + Duration::from_secs(60));
    assert_eq!(policy.next_deadline(), None);

    // The charger is unplugged and nobody touches the tablet: a full suspend
    // timeout counts from there, and the dark screen stays dark.
    let unplugged = resumed + Duration::from_secs(120);
    policy.set_line_power(false, unplugged);
    assert_eq!(
        policy.next_deadline(),
        Some(unplugged + Duration::from_secs(5))
    );
    let early = policy.evaluate(unplugged + Duration::from_secs(4), false, dark);
    assert!(early.suspend_rearmed);
    assert!(!early.suspend);
    assert!(early.power_requests.is_empty());
    let suspend = policy.evaluate(unplugged + Duration::from_secs(5), false, dark);
    assert!(suspend.suspend);
    assert!(!suspend.suspend_rearmed);
    assert!(suspend.power_requests.is_empty());

    // On battery a sleep that did not happen either is tried again after
    // the timeout, as before: something brief may have stopped it.
    policy.note_sleep_preparing();
    let resumed = unplugged + Duration::from_secs(6);
    assert!(!policy.note_resume(false, resumed));
    assert!(
        policy
            .evaluate(resumed + Duration::from_secs(5), false, dark)
            .suspend
    );
}

#[test]
fn a_sleep_that_happened_or_failed_on_battery_suspends_again_as_before() {
    for (line_power, slept) in [(true, true), (false, true), (false, false)] {
        let started = Instant::now();
        let (mut policy, resumed, _) = suspend_on_line_power(started, true);
        policy.set_line_power(line_power, resumed);
        // A second round, now with the given power and outcome.
        let dark = [(output(1), false)];
        assert!(
            policy
                .evaluate(resumed + Duration::from_secs(5), false, dark)
                .suspend
        );
        policy.note_sleep_preparing();
        let resumed = resumed + Duration::from_secs(6);
        assert!(!policy.note_resume(slept, resumed));
        assert_eq!(
            policy.next_deadline(),
            Some(resumed + Duration::from_secs(5))
        );
        let again = policy.evaluate(resumed + Duration::from_secs(5), false, dark);
        assert!(again.suspend, "line power {line_power}, slept {slept}");
        assert!(!again.suspend_rearmed);
    }
}

#[test]
fn idle_inhibitor_over_a_sleep_inhibitor_holds_everything_until_both_end() {
    let started = Instant::now();
    let mut policy = sleep_test_policy(started);
    policy.set_sleep_inhibited(true, started);
    // logind's block on idle reaches the policy as an inhibition, as a
    // visible Wayland inhibitor does.
    for second in [5, 10, 15, 100] {
        assert!(
            policy
                .evaluate(
                    started + Duration::from_secs(second),
                    true,
                    [(output(1), true)],
                )
                .eq(&IdlePolicyActions::default())
        );
    }
    assert_eq!(policy.next_deadline(), None);

    // The idle block ends first: lock and display power-off count again, a
    // suspend still waits for the sleep block.
    let idle_released = started + Duration::from_secs(200);
    policy.evaluate(idle_released, false, [(output(1), true)]);
    assert_eq!(
        policy.next_deadline(),
        Some(idle_released + Duration::from_secs(5))
    );
    policy.evaluate(
        idle_released + Duration::from_secs(5),
        false,
        [(output(1), true)],
    );
    idle_screen_off(&mut policy, idle_released + Duration::from_secs(10));
    let held = policy.evaluate(
        idle_released + Duration::from_secs(15),
        false,
        [(output(1), false)],
    );
    assert!(!held.suspend);
    assert!(held.suspend_withheld);

    let sleep_released = idle_released + Duration::from_secs(20);
    policy.set_sleep_inhibited(false, sleep_released);
    assert!(
        policy
            .evaluate(
                sleep_released + Duration::from_secs(5),
                false,
                [(output(1), false)],
            )
            .suspend
    );
}

/// The phone's policy as the mobile shell configures it on the tablet: the
/// screen goes dark after 30 s and locks with it, and the system suspends
/// after 5 min.
fn phone_policy(now: Instant) -> IdlePolicy {
    let mut policy = IdlePolicy::default();
    policy.configure(
        IdlePolicyConfiguration {
            lock_after_screen_off: Some(Duration::ZERO),
            ..configuration(
                None,
                Some(Duration::from_secs(30)),
                Some(Duration::from_secs(300)),
            )
        },
        now,
    );
    policy
}

#[test]
fn stay_awake_keeps_the_screen_on_and_unlocked_through_inactivity() {
    let now = Instant::now();
    let mut policy = phone_policy(now);
    assert!(policy.set_stay_awake(true, now).is_empty());
    assert!(policy.stay_awake());
    // Nothing is due: the compositor sleeps until input or a setting.
    assert_eq!(policy.next_deadline(), None);
    for idle in [30, 31, 300, 3600] {
        let actions = policy.evaluate(now + Duration::from_secs(idle), false, [(output(1), true)]);
        assert_eq!(actions, IdlePolicyActions::default(), "after {idle} s");
    }

    // Off again: a full interval counts from that moment.
    let off = now + Duration::from_secs(3600);
    assert!(policy.set_stay_awake(false, off).is_empty());
    assert_eq!(policy.next_deadline(), Some(off + Duration::from_secs(30)));
    let dark = policy.evaluate(off + Duration::from_secs(30), false, [(output(1), true)]);
    assert!(!dark.power_requests[0].powered);
    assert!(dark.lock);
}

#[test]
fn stay_awake_lights_a_screen_that_went_dark_and_drops_its_pending_lock() {
    let now = Instant::now();
    let mut policy = IdlePolicy::default();
    policy.configure(
        IdlePolicyConfiguration {
            lock_after_screen_off: Some(Duration::from_secs(10)),
            ..configuration(None, Some(Duration::from_secs(30)), None)
        },
        now,
    );
    let dark = policy.evaluate(now + Duration::from_secs(30), false, [(output(1), true)]);
    assert!(!dark.power_requests[0].powered);
    assert!(!dark.lock);

    let on = now + Duration::from_secs(31);
    assert_eq!(
        policy.set_stay_awake(true, on),
        [IdlePowerRequest {
            output: output(1),
            powered: true,
        }]
    );
    // The screen-off delay passes: nothing locks.
    assert!(
        !policy
            .evaluate(now + Duration::from_secs(45), false, [(output(1), true)])
            .lock
    );
    // Repeating the setting changes nothing.
    assert!(policy.set_stay_awake(true, on).is_empty());
}

#[test]
fn the_power_button_turns_the_screen_off_and_locks_without_stay_awake() {
    let now = Instant::now();
    let mut policy = phone_policy(now);
    let press = policy.toggle_now([(output(1), true)], now);
    assert!(press.lock);
    assert!(!press.suspend);
    assert_eq!(
        press.power_requests,
        [IdlePowerRequest {
            output: output(1),
            powered: false,
        }]
    );
}

#[test]
fn under_stay_awake_the_power_button_leaves_a_lit_screen_on() {
    let now = Instant::now();
    let mut policy = phone_policy(now);
    policy.set_stay_awake(true, now);
    let press = policy.toggle_now([(output(1), true)], now);
    assert_eq!(press, IdlePolicyActions::default());
    // Beside a desk too, for the phone's lit panel.
    let mut policy = phone_beside_desk(now);
    policy.set_stay_awake(true, now);
    assert_eq!(
        policy.toggle_now([(output(1), true), (output(2), true)], now),
        IdlePolicyActions::default()
    );
}

#[test]
fn the_screen_off_request_turns_the_screen_off_and_locks_without_stay_awake() {
    let now = Instant::now();
    let mut policy = phone_policy(now);
    let request = policy.screen_off_now([(output(1), true)], now);
    assert!(request.lock);
    assert!(!request.suspend);
    assert!(!request.power_requests[0].powered);

    // With a screen-off delay it locks after the delay, as the button does.
    let mut policy = IdlePolicy::default();
    policy.configure(
        IdlePolicyConfiguration {
            lock_after_screen_off: Some(Duration::from_secs(5)),
            ..configuration(None, None, None)
        },
        now,
    );
    assert!(!policy.screen_off_now([(output(1), true)], now).lock);
    assert!(
        policy
            .evaluate(now + Duration::from_secs(5), false, [(output(1), false)])
            .lock
    );
}

#[test]
fn under_stay_awake_the_screen_off_request_darkens_without_locking() {
    let now = Instant::now();
    let mut policy = IdlePolicy::default();
    policy.configure(
        IdlePolicyConfiguration {
            lock_after_screen_off: Some(Duration::from_secs(5)),
            ..configuration(
                Some(Duration::from_secs(60)),
                Some(Duration::from_secs(30)),
                Some(Duration::from_secs(300)),
            )
        },
        now,
    );
    policy.set_stay_awake(true, now);
    let request = policy.screen_off_now([(output(1), true)], now);
    assert!(!request.lock);
    assert!(!request.suspend);
    assert_eq!(
        request.power_requests,
        [IdlePowerRequest {
            output: output(1),
            powered: false,
        }]
    );
    // No screen-off lock, idle lock or suspend follows, and playback does
    // not light the screen the user turned off.
    assert_eq!(policy.next_deadline(), None);
    for idle in [5, 60, 300, 3600] {
        let later = now + Duration::from_secs(idle);
        assert_eq!(
            policy.evaluate(later, false, [(output(1), false)]),
            IdlePolicyActions::default()
        );
        assert_eq!(
            policy.evaluate(later, true, [(output(1), false)]),
            IdlePolicyActions::default()
        );
    }
    // The power button lights it again, without the lock screen.
    let wake = policy.toggle_now([(output(1), false)], now + Duration::from_secs(3600));
    assert!(!wake.lock);
    assert!(wake.power_requests[0].powered);
}

#[test]
fn under_stay_awake_input_lights_the_screen_the_shell_turned_off() {
    let now = Instant::now();
    let mut policy = phone_policy(now);
    policy.set_stay_awake(true, now);
    policy.screen_off_now([(output(1), true)], now);
    assert_eq!(
        policy.note_activity(now + Duration::from_secs(1)),
        [IdlePowerRequest {
            output: output(1),
            powered: true,
        }]
    );
}

#[test]
fn the_screen_off_request_leaves_a_dark_screen_dark() {
    let now = Instant::now();
    for stay_awake in [false, true] {
        let mut policy = phone_policy(now);
        policy.set_stay_awake(stay_awake, now);
        assert_eq!(
            policy.screen_off_now([(output(1), false)], now),
            IdlePolicyActions::default()
        );
        assert_eq!(policy.screen_off_now([], now), IdlePolicyActions::default());
    }
}

#[test]
fn the_screen_off_request_beside_a_desk_darkens_only_the_phone() {
    let now = Instant::now();
    for stay_awake in [false, true] {
        let mut policy = phone_beside_desk(now);
        policy.set_stay_awake(stay_awake, now);
        let off = policy.screen_off_now([(output(1), true), (output(2), true)], now);
        assert_eq!(
            off.power_requests,
            [IdlePowerRequest {
                output: output(1),
                powered: false,
            }]
        );
        assert!(!off.lock);
        // The phone is dark already: the lit desk does not count.
        assert_eq!(
            policy.screen_off_now([(output(1), false), (output(2), true)], now),
            IdlePolicyActions::default()
        );
    }
}
#[test]
fn every_way_the_screen_goes_dark_starts_the_suspend_timeout() {
    let now = Instant::now();
    // The display timeout: 30 s, then 5 min.
    let mut policy = phone_policy(now);
    let idle = policy.evaluate(now + Duration::from_secs(30), false, [(output(1), true)]);
    assert!(!idle.power_requests[0].powered);
    policy.note_outputs_dark(true, now + Duration::from_secs(30));
    assert_eq!(policy.next_deadline(), Some(now + Duration::from_secs(330)));
    assert!(
        policy
            .evaluate(now + Duration::from_secs(330), false, [(output(1), false)])
            .suspend
    );

    // Ten seconds after the last touch: the power button, the shell's Screen
    // off, the cover (blank_now), a client such as wlopm.
    let dark = now + Duration::from_secs(10);
    for path in ["power button", "Screen off", "cover", "client"] {
        let mut policy = phone_policy(now);
        let requests = match path {
            "power button" => policy.toggle_now([(output(1), true)], dark).power_requests,
            "Screen off" => {
                policy
                    .screen_off_now([(output(1), true)], dark)
                    .power_requests
            }
            "cover" => policy.blank_now([(output(1), true)], dark),
            _ => Vec::new(),
        };
        assert!(requests.iter().all(|request| !request.powered), "{path}");
        policy.note_outputs_dark(true, dark);
        assert!(
            !policy
                .evaluate(dark + Duration::from_secs(299), false, [(output(1), false)])
                .suspend,
            "{path}"
        );
        assert!(
            policy
                .evaluate(dark + Duration::from_secs(300), false, [(output(1), false)])
                .suspend,
            "{path}"
        );
    }
}

/// Сон наступает ровно через 300 с после `dark`, не раньше.
fn suspends_300_s_after(policy: &mut IdlePolicy, dark: Instant) -> bool {
    policy.note_outputs_dark(true, dark);
    !policy
        .evaluate(dark + Duration::from_secs(299), false, [(output(1), false)])
        .suspend
        && policy
            .evaluate(dark + Duration::from_secs(300), false, [(output(1), false)])
            .suspend
}

#[test]
fn playback_keeps_the_system_awake_under_a_dark_screen_until_it_ends() {
    let now = Instant::now();
    let ended = now + Duration::from_secs(3600);

    // Видео в Zen, плитка «Погасить экран»: экран гаснет и блокируется, звук
    // идёт, пока видео не кончится; сон — через полный срок после конца.
    // Так же после таймера экрана.
    for path in ["Screen off", "display timeout"] {
        let mut policy = phone_policy(now);
        policy.set_media_playing(true, now);
        let dark = match path {
            "Screen off" => {
                assert!(policy.screen_off_now([(output(1), true)], now).lock);
                now
            }
            _ => {
                idle_screen_off(&mut policy, now + Duration::from_secs(30));
                now + Duration::from_secs(30)
            }
        };
        policy.note_outputs_dark(true, dark);
        for elapsed in [300, 1800, 3599] {
            assert!(
                !policy
                    .evaluate(
                        now + Duration::from_secs(elapsed),
                        false,
                        [(output(1), false)]
                    )
                    .suspend,
                "{path}"
            );
        }
        policy.set_media_playing(false, ended);
        assert!(suspends_300_s_after(&mut policy, ended), "{path}");
    }

    // Ничего не играет: плитка усыпляет через срок, как кнопка.
    let mut policy = phone_policy(now);
    policy.screen_off_now([(output(1), true)], now);
    assert!(suspends_300_s_after(&mut policy, now));

    // Кнопка питания усыпляет и под музыку, и конец музыки сон не отодвигает.
    let mut policy = phone_policy(now);
    policy.set_media_playing(true, now);
    policy.toggle_now([(output(1), true)], now);
    policy.note_outputs_dark(true, now);
    policy.set_media_playing(false, now + Duration::from_secs(100));
    assert!(suspends_300_s_after(&mut policy, now));

    // Чехол, закрытый через час после плитки под музыку, усыпляет через
    // полный срок от закрытия.
    let mut policy = phone_policy(now);
    policy.set_media_playing(true, now);
    policy.screen_off_now([(output(1), true)], now);
    policy.note_outputs_dark(true, now);
    assert!(policy.blank_now([(output(1), false)], ended).is_empty());
    assert!(suspends_300_s_after(&mut policy, ended));

    // Кнопка под видео, сон, пробуждение без касания (будильник): видео всё
    // ещё играет, а планшет снова засыпает, через паузу после пробуждения.
    let mut policy = phone_policy(now);
    policy.set_media_playing(true, now);
    policy.toggle_now([(output(1), true)], now);
    assert!(suspends_300_s_after(&mut policy, now));
    policy.note_sleep_preparing();
    let resumed = now + Duration::from_secs(1000);
    assert!(!policy.note_resume(true, resumed));
    assert!(dark_suspends_after(
        &mut policy,
        resumed,
        UNATTENDED_WAKE_SUSPEND
    ));

    // На зарядке система отказалась спать; кабель вынули — сон через срок,
    // хотя видео играет.
    let mut policy = phone_policy(now);
    policy.set_line_power(true, now);
    policy.set_media_playing(true, now);
    policy.toggle_now([(output(1), true)], now);
    assert!(suspends_300_s_after(&mut policy, now));
    policy.note_sleep_preparing();
    assert!(policy.note_resume(false, resumed));
    let unplugged = now + Duration::from_secs(2000);
    policy.set_line_power(false, unplugged);
    assert!(suspends_300_s_after(&mut policy, unplugged));

    // Чехол закрыли под «Не засыпать» (экран не гаснет), потом её выключили:
    // таймер экрана гасит его, и сон идёт через срок, хотя видео играет.
    let mut policy = phone_policy(now);
    policy.set_stay_awake(true, now);
    policy.set_media_playing(true, now);
    assert!(policy.blank_now([], now).is_empty());
    let released = now + Duration::from_secs(100);
    policy.set_stay_awake(false, released);
    idle_screen_off(&mut policy, released + Duration::from_secs(30));
    assert!(suspends_300_s_after(
        &mut policy,
        released + Duration::from_secs(30)
    ));

    // После кнопки касание зажигает экран, а плитка снова гасит его без сна.
    let mut policy = phone_policy(now);
    policy.set_media_playing(true, now);
    policy.toggle_now([(output(1), true)], now);
    policy.note_outputs_dark(true, now);
    let touched = now + Duration::from_secs(100);
    policy.note_activity(touched);
    policy.note_outputs_dark(false, touched);
    policy.screen_off_now([(output(1), true)], touched);
    policy.note_outputs_dark(true, touched);
    assert!(!policy.evaluate(ended, false, [(output(1), false)]).suspend);
    assert_eq!(policy.next_deadline(), None);
}

#[test]
fn lighting_the_screen_stops_the_suspend_timeout_and_input_restarts_it() {
    let now = Instant::now();
    let mut policy = phone_policy(now);
    policy.toggle_now([(output(1), true)], now);
    policy.note_outputs_dark(true, now);

    // A touch lights the screen: nothing counts while it is lit.
    let touched = now + Duration::from_secs(100);
    assert_eq!(
        policy.note_activity(touched),
        [IdlePowerRequest {
            output: output(1),
            powered: true,
        }]
    );
    policy.note_outputs_dark(false, touched);
    assert!(
        !policy
            .evaluate(now + Duration::from_secs(300), false, [(output(1), true)])
            .suspend
    );

    // The button turns it off again: a full timeout from then.
    let pressed = now + Duration::from_secs(400);
    policy.toggle_now([(output(1), true)], pressed);
    policy.note_outputs_dark(true, pressed);
    assert!(
        !policy
            .evaluate(
                pressed + Duration::from_secs(199),
                false,
                [(output(1), false)]
            )
            .suspend
    );
    // Input that leaves the screen dark (a client keeps it off) starts the
    // timeout again.
    policy.note_external_power_request(output(1), false);
    let typed = pressed + Duration::from_secs(200);
    assert!(policy.note_activity(typed).is_empty());
    assert!(
        !policy
            .evaluate(
                pressed + Duration::from_secs(300),
                false,
                [(output(1), false)]
            )
            .suspend
    );
    assert!(
        policy
            .evaluate(
                typed + Duration::from_secs(300),
                false,
                [(output(1), false)]
            )
            .suspend
    );
}

#[test]
fn the_suspend_timeout_is_independent_of_the_display_timeout() {
    // The tablet's owner: the screen off after 30 min, sleep 5 min after it.
    let now = Instant::now();
    let owner = || {
        let mut policy = IdlePolicy::default();
        policy.configure(
            IdlePolicyConfiguration {
                lock_after_screen_off: Some(Duration::ZERO),
                ..configuration(
                    None,
                    Some(Duration::from_secs(1800)),
                    Some(Duration::from_secs(300)),
                )
            },
            now,
        );
        policy
    };
    let mut policy = owner();
    let off = policy.evaluate(now + Duration::from_secs(1800), false, [(output(1), true)]);
    assert!(!off.power_requests[0].powered);
    assert!(off.lock);
    assert!(!off.suspend);
    policy.note_outputs_dark(true, now + Duration::from_secs(1800));
    assert_eq!(
        policy.next_deadline(),
        Some(now + Duration::from_secs(2100))
    );
    assert!(
        policy
            .evaluate(now + Duration::from_secs(2100), false, [(output(1), false)])
            .suspend
    );

    // After the power button: 5 min, not 30.
    let mut policy = owner();
    let pressed = now + Duration::from_secs(60);
    assert!(policy.toggle_now([(output(1), true)], pressed).lock);
    policy.note_outputs_dark(true, pressed);
    assert!(
        policy
            .evaluate(
                pressed + Duration::from_secs(300),
                false,
                [(output(1), false)]
            )
            .suspend
    );
}

#[test]
fn nothing_suspends_under_stay_awake_or_with_suspend_off() {
    let now = Instant::now();
    let mut policy = phone_policy(now);
    policy.set_stay_awake(true, now);
    // The Screen off tile still darkens the screen.
    assert!(
        !policy
            .screen_off_now([(output(1), true)], now)
            .power_requests
            .is_empty()
    );
    policy.note_outputs_dark(true, now);
    assert_eq!(policy.next_deadline(), None);
    assert!(
        !policy
            .evaluate(now + Duration::from_secs(3600), false, [(output(1), false)])
            .suspend
    );

    let mut policy = IdlePolicy::default();
    policy.configure(
        configuration(None, Some(Duration::from_secs(30)), None),
        now,
    );
    policy.toggle_now([(output(1), true)], now);
    policy.note_outputs_dark(true, now);
    assert!(
        !policy
            .evaluate(now + Duration::from_secs(7200), false, [(output(1), false)])
            .suspend
    );
    assert_eq!(policy.next_deadline(), None);
}

#[test]
fn a_visible_idle_inhibitor_holds_the_suspend_off_and_its_end_starts_it_again() {
    let now = Instant::now();
    let mut policy = phone_policy(now);
    // The power button during playback: the screen stays dark.
    policy.toggle_now([(output(1), true)], now);
    policy.note_outputs_dark(true, now);
    for second in [100, 300, 600] {
        assert_eq!(
            policy.evaluate(
                now + Duration::from_secs(second),
                true,
                [(output(1), false)]
            ),
            IdlePolicyActions::default()
        );
    }
    assert_eq!(policy.next_deadline(), None);

    // Playback ends: a full timeout from then.
    let ended = now + Duration::from_secs(600);
    assert!(!policy.evaluate(ended, false, [(output(1), false)]).suspend);
    assert!(
        !policy
            .evaluate(
                ended + Duration::from_secs(299),
                false,
                [(output(1), false)]
            )
            .suspend
    );
    assert!(
        policy
            .evaluate(
                ended + Duration::from_secs(300),
                false,
                [(output(1), false)]
            )
            .suspend
    );
}

/// Как у владельца: экран гаснет через 30 с, сон — через 30 с после этого.
fn owner_policy(now: Instant) -> IdlePolicy {
    let mut policy = IdlePolicy::default();
    policy.configure(
        IdlePolicyConfiguration {
            lock_after_screen_off: Some(Duration::ZERO),
            ..configuration(
                None,
                Some(Duration::from_secs(30)),
                Some(Duration::from_secs(30)),
            )
        },
        now,
    );
    policy
}

/// Кнопка питания гасит экран в `now`, через срок система засыпает. Возвращает
/// момент, когда ядро начало сон: `Instant` во сне стоит, так что выход из сна
/// приходится на него же.
fn power_button_sleep(policy: &mut IdlePolicy, now: Instant) -> Instant {
    policy.toggle_now([(output(1), true)], now);
    policy.note_outputs_dark(true, now);
    let asleep = now + Duration::from_secs(30);
    assert!(policy.evaluate(asleep, false, [(output(1), false)]).suspend);
    policy.note_sleep_preparing();
    asleep
}

/// Под тёмным экраном система просит сон ровно через `after` от `from`.
fn dark_suspends_after(policy: &mut IdlePolicy, from: Instant, after: Duration) -> bool {
    let dark = [(output(1), false)];
    !policy
        .evaluate(from + after - Duration::from_millis(1), false, dark)
        .suspend
        && policy.evaluate(from + after, false, dark).suspend
}

/// Зажжённый экран снова гаснет через 30 с после `lit`, а сон — через полные
/// 30 с после этого.
fn lit_then_full_interval(policy: &mut IdlePolicy, lit: Instant) -> bool {
    policy.note_outputs_dark(false, lit);
    let screen_on = [(output(1), true)];
    let early = policy.evaluate(lit + UNATTENDED_WAKE_SUSPEND, false, screen_on);
    if early.suspend || !early.power_requests.is_empty() {
        return false;
    }
    let off = lit + Duration::from_secs(30);
    let dpms = policy.evaluate(off, false, screen_on);
    policy.note_outputs_dark(true, off);
    dpms.power_requests
        == [IdlePowerRequest {
            output: output(1),
            powered: false,
        }]
        && dark_suspends_after(policy, off, Duration::from_secs(30))
}

#[test]
fn a_wake_nobody_saw_sleeps_again_after_a_short_pause() {
    let now = Instant::now();
    let mut policy = owner_policy(now);
    // Будильник Android будит планшет каждый час: экран тёмный, никто его не
    // трогал. Сон — через короткую паузу от выхода из сна, а не через 30 с.
    let resumed = power_button_sleep(&mut policy, now);
    assert!(!policy.note_resume(true, resumed));
    assert_eq!(
        policy.next_deadline(),
        Some(resumed + UNATTENDED_WAKE_SUSPEND)
    );
    assert!(dark_suspends_after(
        &mut policy,
        resumed,
        UNATTENDED_WAKE_SUSPEND
    ));

    // И при каждом следующем таком пробуждении.
    policy.note_sleep_preparing();
    let again = resumed + UNATTENDED_WAKE_SUSPEND;
    assert!(!policy.note_resume(true, again));
    assert!(dark_suspends_after(
        &mut policy,
        again,
        UNATTENDED_WAKE_SUSPEND
    ));

    // Срок сна короче паузы: засыпает по сроку.
    let mut policy = IdlePolicy::default();
    policy.configure(configuration(None, None, Some(Duration::from_secs(5))), now);
    policy.note_outputs_dark(true, now);
    assert!(
        policy
            .evaluate(now + Duration::from_secs(5), false, [(output(1), false)])
            .suspend
    );
    policy.note_sleep_preparing();
    let resumed = now + Duration::from_secs(5);
    policy.note_resume(true, resumed);
    assert!(dark_suspends_after(
        &mut policy,
        resumed,
        Duration::from_secs(5)
    ));

    // Сна не было (на батарее его прервало что-то короткое): полный срок, как
    // раньше, а не пауза.
    let mut policy = owner_policy(now);
    let resumed = power_button_sleep(&mut policy, now);
    assert!(!policy.note_resume(false, resumed));
    assert!(dark_suspends_after(
        &mut policy,
        resumed,
        Duration::from_secs(30)
    ));
}

#[test]
fn a_wake_by_the_user_keeps_the_full_interval() {
    let now = Instant::now();
    let lit = [IdlePowerRequest {
        output: output(1),
        powered: true,
    }];

    // Кнопка питания будит планшет и зажигает экран.
    let mut policy = owner_policy(now);
    let resumed = power_button_sleep(&mut policy, now);
    policy.note_resume(true, resumed);
    let pressed = resumed + Duration::from_millis(200);
    assert_eq!(
        policy
            .toggle_now([(output(1), false)], pressed)
            .power_requests,
        lit
    );
    assert!(lit_then_full_interval(&mut policy, pressed));

    // Нажатие пришло раньше, чем logind сообщил о выходе из сна.
    let mut policy = owner_policy(now);
    let resumed = power_button_sleep(&mut policy, now);
    assert_eq!(
        policy
            .toggle_now([(output(1), false)], resumed)
            .power_requests,
        lit
    );
    policy.note_resume(true, resumed);
    assert!(lit_then_full_interval(&mut policy, resumed));

    // Касание, клавиша или открытый чехол во время паузы: всё это ввод.
    let mut policy = owner_policy(now);
    let resumed = power_button_sleep(&mut policy, now);
    policy.note_resume(true, resumed);
    let touched = resumed + Duration::from_secs(10);
    assert_eq!(policy.note_activity(touched), lit);
    assert!(lit_then_full_interval(&mut policy, touched));

    // Система уснула с зажжённым экраном (плитка «Сон») и после сна вернула
    // его: полный срок.
    let mut policy = owner_policy(now);
    policy.note_sleep_preparing();
    let resumed = now + Duration::from_secs(1);
    policy.note_resume(true, resumed);
    assert!(lit_then_full_interval(&mut policy, resumed));

    // Ввод, после которого экран остался тёмным (его погасил клиент вроде
    // wlopm): сон через полный срок от ввода.
    let mut policy = owner_policy(now);
    policy.note_external_power_request(output(1), false);
    policy.note_outputs_dark(true, now);
    assert!(
        policy
            .evaluate(now + Duration::from_secs(30), false, [(output(1), false)])
            .suspend
    );
    policy.note_sleep_preparing();
    let resumed = now + Duration::from_secs(30);
    policy.note_resume(true, resumed);
    let typed = resumed + Duration::from_secs(2);
    assert!(policy.note_activity(typed).is_empty());
    assert!(dark_suspends_after(
        &mut policy,
        typed,
        Duration::from_secs(30)
    ));
}

#[test]
fn stay_awake_holds_off_the_sleep_after_a_wake_nobody_saw() {
    let now = Instant::now();
    let mut policy = owner_policy(now);
    policy.set_stay_awake(true, now);
    // «Погасить экран» под «Не засыпать», система уснула по явной просьбе.
    policy.screen_off_now([(output(1), true)], now);
    policy.note_outputs_dark(true, now);
    policy.note_sleep_preparing();
    let resumed = now + Duration::from_secs(60);
    policy.note_resume(true, resumed);
    assert_eq!(policy.next_deadline(), None);
    for after in [UNATTENDED_WAKE_SUSPEND, Duration::from_secs(3600)] {
        assert!(
            !policy
                .evaluate(resumed + after, false, [(output(1), false)])
                .suspend
        );
    }

    // «Не засыпать» выключили: полный срок от этого, экран остался тёмным.
    let released = resumed + Duration::from_secs(4000);
    assert!(policy.set_stay_awake(false, released).is_empty());
    assert!(dark_suspends_after(
        &mut policy,
        released,
        Duration::from_secs(30)
    ));
}

#[test]
fn a_wake_nobody_saw_under_playback() {
    let now = Instant::now();
    let dark = [(output(1), false)];

    // Видео под плиткой «Погасить экран», система уснула по явной просьбе и
    // проснулась сама: пока видео играет, сна нет, после конца — полный срок.
    let mut policy = owner_policy(now);
    policy.set_media_playing(true, now);
    policy.screen_off_now([(output(1), true)], now);
    policy.note_outputs_dark(true, now);
    policy.note_sleep_preparing();
    let resumed = now + Duration::from_secs(10);
    policy.note_resume(true, resumed);
    for after in [UNATTENDED_WAKE_SUSPEND, Duration::from_secs(600)] {
        assert!(!policy.evaluate(resumed + after, false, dark).suspend);
    }
    let ended = resumed + Duration::from_secs(600);
    policy.set_media_playing(false, ended);
    assert!(dark_suspends_after(
        &mut policy,
        ended,
        Duration::from_secs(30)
    ));

    // Кнопка питания под музыку усыпляет, и после пробуждения без касания
    // сон снова через паузу.
    let mut policy = owner_policy(now);
    policy.set_media_playing(true, now);
    let resumed = power_button_sleep(&mut policy, now);
    policy.note_resume(true, resumed);
    assert!(dark_suspends_after(
        &mut policy,
        resumed,
        UNATTENDED_WAKE_SUSPEND
    ));

    // Музыка под плиткой кончилась во время паузы: полный срок от конца.
    let mut policy = owner_policy(now);
    policy.set_media_playing(true, now);
    policy.screen_off_now([(output(1), true)], now);
    policy.note_outputs_dark(true, now);
    policy.note_sleep_preparing();
    policy.note_resume(true, resumed);
    let ended = resumed + Duration::from_secs(5);
    policy.set_media_playing(false, ended);
    assert!(dark_suspends_after(
        &mut policy,
        ended,
        Duration::from_secs(30)
    ));
}

#[test]
fn after_a_wake_nobody_saw_a_refused_suspend_on_the_charger_is_not_repeated() {
    let now = Instant::now();
    let dark = [(output(1), false)];
    let mut policy = owner_policy(now);
    policy.set_line_power(true, now);
    let resumed = power_button_sleep(&mut policy, now);
    policy.note_resume(true, resumed);
    assert!(dark_suspends_after(
        &mut policy,
        resumed,
        UNATTENDED_WAKE_SUSPEND
    ));
    // Ядро на зарядке отказало: больше не просим, ни через паузу, ни через час.
    policy.note_sleep_preparing();
    let refused = resumed + UNATTENDED_WAKE_SUSPEND;
    assert!(policy.note_resume(false, refused));
    for after in [UNATTENDED_WAKE_SUSPEND, Duration::from_secs(3600)] {
        assert!(!policy.evaluate(refused + after, false, dark).suspend);
    }
    assert_eq!(policy.next_deadline(), None);
}

#[test]
fn a_sleep_inhibitor_during_the_pause_gives_a_full_interval_when_it_ends() {
    let now = Instant::now();
    let dark = [(output(1), false)];
    let mut policy = owner_policy(now);
    let resumed = power_button_sleep(&mut policy, now);
    policy.note_resume(true, resumed);
    policy.set_sleep_inhibited(true, resumed + Duration::from_secs(2));
    let held = policy.evaluate(resumed + UNATTENDED_WAKE_SUSPEND, false, dark);
    assert!(!held.suspend);
    assert!(held.suspend_withheld);
    let ended = resumed + Duration::from_secs(100);
    policy.set_sleep_inhibited(false, ended);
    assert!(dark_suspends_after(
        &mut policy,
        ended,
        Duration::from_secs(30)
    ));
}

/// Экран, который горел перед сном, после сна ещё тёмный.
const LIT_BEFORE_SLEEP: [(OutputId, bool); 1] = [(OutputId(1), false)];

/// Кнопка питания «Сон» на зажжённом экране: система засыпает сразу, экран
/// гасит подготовка ко сну. Возвращает момент выхода из сна.
fn power_button_suspend(policy: &mut IdlePolicy, now: Instant) -> Instant {
    policy.note_sleep_preparing();
    policy.note_outputs_dark(true, now);
    now
}

#[test]
fn a_wake_nobody_saw_after_the_power_button_suspend_leaves_the_screen_dark() {
    let now = Instant::now();
    let lit = [IdlePowerRequest {
        output: output(1),
        powered: true,
    }];

    // Будильник после сна по кнопке: экран не зажигается, сон через паузу.
    let mut policy = owner_policy(now);
    let resumed = power_button_suspend(&mut policy, now);
    assert!(!policy.note_resume(true, resumed));
    assert!(
        policy
            .restore_after_resume(true, LIT_BEFORE_SLEEP)
            .is_empty()
    );
    assert!(dark_suspends_after(
        &mut policy,
        resumed,
        UNATTENDED_WAKE_SUSPEND
    ));

    // Видимый запрет простоя (видео в окне) экран после такого сна не
    // зажигает.
    let mut policy = owner_policy(now);
    let resumed = power_button_suspend(&mut policy, now);
    policy.note_resume(true, resumed);
    policy.restore_after_resume(true, LIT_BEFORE_SLEEP);
    assert!(
        policy
            .evaluate(resumed + Duration::from_secs(1), true, [(output(1), false)])
            .power_requests
            .is_empty()
    );

    // Пользователь будит планшет: кнопка питания, касание или клавиша,
    // открытый чехол — экран зажигается, срок полный.
    for path in ["power button", "input"] {
        let mut policy = owner_policy(now);
        let resumed = power_button_suspend(&mut policy, now);
        policy.note_resume(true, resumed);
        policy.restore_after_resume(true, LIT_BEFORE_SLEEP);
        let woke = resumed + Duration::from_secs(1);
        let requests = match path {
            "power button" => policy.toggle_now([(output(1), false)], woke).power_requests,
            _ => policy.note_activity(woke),
        };
        assert_eq!(requests, lit, "{path}");
        assert!(lit_then_full_interval(&mut policy, woke), "{path}");
    }

    // Нажатие пришло раньше, чем logind сообщил о выходе из сна: экран уже
    // горит, его не трогают, и он гаснет по таймеру как обычно.
    let mut policy = owner_policy(now);
    let resumed = power_button_suspend(&mut policy, now);
    assert_eq!(
        policy
            .toggle_now([(output(1), false)], resumed)
            .power_requests,
        lit
    );
    policy.note_resume(true, resumed);
    assert!(
        policy
            .restore_after_resume(true, [(output(1), true)])
            .is_empty()
    );
    assert!(lit_then_full_interval(&mut policy, resumed));
}

#[test]
fn a_refused_sleep_or_stay_awake_brings_the_screen_back_as_before() {
    let now = Instant::now();
    let lit = [IdlePowerRequest {
        output: output(1),
        powered: true,
    }];

    // На зарядке ядро отказало: сна не было, экран возвращается, как раньше.
    let mut policy = owner_policy(now);
    policy.set_line_power(true, now);
    let resumed = power_button_suspend(&mut policy, now);
    assert!(policy.note_resume(false, resumed));
    assert_eq!(policy.restore_after_resume(false, LIT_BEFORE_SLEEP), lit);

    // «Не засыпать»: экран после сна (по явной просьбе) снова горит.
    let mut policy = owner_policy(now);
    policy.set_stay_awake(true, now);
    let resumed = power_button_suspend(&mut policy, now);
    policy.note_resume(true, resumed);
    assert_eq!(policy.restore_after_resume(true, LIT_BEFORE_SLEEP), lit);
}

#[test]
fn the_power_button_never_asks_for_suspend_then_hibernate() {
    assert_eq!(PowerButtonAction::decode(4), None);
}

#[test]
fn a_suspend_inhibitor_lets_the_screen_go_dark_but_holds_sleep() {
    let started = Instant::now();
    let mut policy = IdlePolicy::default();
    policy.configure(
        configuration(
            Some(Duration::from_secs(5)),
            Some(Duration::from_secs(10)),
            Some(Duration::from_secs(15)),
        ),
        started,
    );
    policy.set_suspend_inhibited(true);

    assert!(
        policy
            .evaluate(started + Duration::from_secs(5), false, [(output(1), true)])
            .lock
    );
    assert_eq!(
        policy
            .evaluate(
                started + Duration::from_secs(10),
                false,
                [(output(1), true)]
            )
            .power_requests,
        [IdlePowerRequest {
            output: output(1),
            powered: false,
        }]
    );
    policy.note_outputs_dark(true, started + Duration::from_secs(10));
    assert_eq!(policy.next_deadline(), None);
    assert!(
        !policy
            .evaluate(
                started + Duration::from_secs(60),
                false,
                [(output(1), false)]
            )
            .suspend
    );

    // The sleep the inactivity earned comes once nothing holds it.
    policy.set_suspend_inhibited(false);
    assert!(
        policy
            .evaluate(
                started + Duration::from_secs(61),
                false,
                [(output(1), false)]
            )
            .suspend
    );
}

#[test]
fn an_inhibition_that_lapses_is_looked_at_again_when_it_does() {
    let started = Instant::now();
    let mut policy = IdlePolicy::default();
    policy.configure(
        configuration(
            Some(Duration::from_secs(5)),
            Some(Duration::from_secs(10)),
            None,
        ),
        started,
    );
    assert!(
        policy
            .evaluate(started + Duration::from_secs(1), true, [(output(1), true)])
            .power_requests
            .is_empty()
    );
    // A held policy has no deadline of its own: the lapse is the only one.
    assert_eq!(policy.next_deadline(), None);
    let lapse = started + Duration::from_secs(3);
    policy.inhibition_lapses_at(Some(lapse));
    assert_eq!(policy.next_deadline(), Some(lapse));
    policy.inhibition_lapses_at(None);
    assert_eq!(policy.next_deadline(), None);
}

#[test]
fn suspend_without_dpms_blanks_first_and_stays_dark_across_resume() {
    let started = Instant::now();
    let suspend_timeout = Duration::from_secs(300);
    let mut policy = IdlePolicy::default();
    policy.configure(configuration(None, None, Some(suspend_timeout)), started);
    assert_eq!(policy.next_deadline(), Some(started + suspend_timeout));

    let blank = policy.evaluate(started + suspend_timeout, false, [(output(1), true)]);
    assert!(!blank.suspend);
    assert!(!blank.lock);
    assert_eq!(
        blank.power_requests,
        [IdlePowerRequest {
            output: output(1),
            powered: false,
        }]
    );
    assert_eq!(policy.next_deadline(), Some(started + suspend_timeout));

    let suspend = policy.evaluate(started + suspend_timeout, false, [(output(1), false)]);
    assert!(suspend.suspend);
    assert!(suspend.power_requests.is_empty());
    assert_eq!(policy.next_deadline(), None);

    // An alarm wakes the SoC from s2idle without user input: the display stays
    // dark and the next idle interval suspends immediately without re-blanking.
    let resumed = started + Duration::from_secs(305);
    policy.note_resume(resumed);
    assert_eq!(policy.next_deadline(), Some(resumed + suspend_timeout));

    let mid_wake = policy.evaluate(
        resumed + Duration::from_secs(60),
        false,
        [(output(1), false)],
    );
    assert_eq!(mid_wake, IdlePolicyActions::default());

    let resleep = policy.evaluate(resumed + suspend_timeout, false, [(output(1), false)]);
    assert!(resleep.suspend);
    assert!(resleep.power_requests.is_empty());
    assert_eq!(policy.next_deadline(), None);

    // Real user activity wakes the output blanked before suspend.
    assert_eq!(
        policy.note_activity(resumed + Duration::from_secs(310)),
        [IdlePowerRequest {
            output: output(1),
            powered: true,
        }]
    );
}

#[test]
fn suspend_without_dpms_triggers_screen_off_lock_when_configured() {
    let started = Instant::now();
    let suspend_timeout = Duration::from_secs(60);

    let mut immediate = IdlePolicy::default();
    immediate.configure(
        IdlePolicyConfiguration {
            lock_after_screen_off: Some(Duration::ZERO),
            ..configuration(None, None, Some(suspend_timeout))
        },
        started,
    );
    let blank = immediate.evaluate(started + suspend_timeout, false, [(output(1), true)]);
    assert!(blank.lock);
    assert!(!blank.suspend);
    assert_eq!(
        blank.power_requests,
        [IdlePowerRequest {
            output: output(1),
            powered: false,
        }]
    );
    let suspend = immediate.evaluate(started + suspend_timeout, false, [(output(1), false)]);
    assert!(!suspend.lock);
    assert!(suspend.suspend);

    let mut delayed = IdlePolicy::default();
    delayed.configure(
        IdlePolicyConfiguration {
            lock_after_screen_off: Some(Duration::from_secs(5)),
            ..configuration(None, None, Some(suspend_timeout))
        },
        started,
    );
    let blank = delayed.evaluate(started + suspend_timeout, false, [(output(1), true)]);
    assert!(!blank.lock);
    assert!(!blank.suspend);
    assert_eq!(blank.power_requests.len(), 1);
    assert_eq!(delayed.next_deadline(), Some(started + suspend_timeout));
    let suspend = delayed.evaluate(started + suspend_timeout, false, [(output(1), false)]);
    assert!(suspend.suspend);
    assert_eq!(
        delayed.next_deadline(),
        Some(started + suspend_timeout + Duration::from_secs(5))
    );
}

#[test]
fn suspend_without_dpms_resumes_after_suspend_inhibitor_releases() {
    let started = Instant::now();
    let suspend_timeout = Duration::from_secs(15);
    let mut policy = IdlePolicy::default();
    policy.configure(configuration(None, None, Some(suspend_timeout)), started);
    policy.set_suspend_inhibited(true);

    assert_eq!(policy.next_deadline(), None);
    assert_eq!(
        policy.evaluate(
            started + Duration::from_secs(30),
            false,
            [(output(1), true)]
        ),
        IdlePolicyActions::default()
    );

    // Releasing the sleep hold lets the overdue idle suspend blank first, then
    // suspend on the next evaluation.
    policy.set_suspend_inhibited(false);
    assert_eq!(policy.next_deadline(), Some(started + suspend_timeout));

    let blank = policy.evaluate(
        started + Duration::from_secs(31),
        false,
        [(output(1), true)],
    );
    assert!(!blank.suspend);
    assert_eq!(
        blank.power_requests,
        [IdlePowerRequest {
            output: output(1),
            powered: false,
        }]
    );

    let suspend = policy.evaluate(
        started + Duration::from_secs(31),
        false,
        [(output(1), false)],
    );
    assert!(suspend.suspend);
    assert!(suspend.power_requests.is_empty());
}

#[test]
fn suspend_without_dpms_beside_a_desk_waits_for_phone_panel_then_blanks_desk() {
    let started = Instant::now();
    let suspend_timeout = Duration::from_secs(600);
    let mut policy = IdlePolicy::default();
    policy.configure(configuration(None, None, Some(suspend_timeout)), started);
    assert!(!policy.set_phone_with_desk(Some(output(1)), started));

    // While the phone panel is lit, neither blanking nor suspend happens.
    let while_lit = policy.evaluate(
        started + suspend_timeout,
        false,
        [(output(1), true), (output(2), true)],
    );
    assert_eq!(while_lit, IdlePolicyActions::default());

    // Once the phone panel is off, the desk output blanks first and suspend
    // follows on the next dispatch boundary.
    let blank_desk = policy.evaluate(
        started + suspend_timeout,
        false,
        [(output(1), false), (output(2), true)],
    );
    assert!(!blank_desk.suspend);
    assert_eq!(
        blank_desk.power_requests,
        [IdlePowerRequest {
            output: output(2),
            powered: false,
        }]
    );

    let suspend = policy.evaluate(
        started + suspend_timeout,
        false,
        [(output(1), false), (output(2), false)],
    );
    assert!(suspend.suspend);
    assert!(suspend.power_requests.is_empty());
}
