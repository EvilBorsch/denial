use super::*;

fn output(id: u64) -> OutputId {
    OutputId(id)
}

#[test]
fn powered_off_output_removal_is_deferred_until_wake() {
    let now = Instant::now();
    let mut guard = DpmsTopologyGuard::default();
    guard.note_powered_off(output(2));

    assert_eq!(
        guard.defer_missing_outputs(now, [output(1), output(2)], [output(1)],),
        Some(DeferredDpmsTopology {
            missing_outputs: 1,
            grace_until: None,
            first_observation: true,
        })
    );
    assert!(!guard.service_deadline(now + Duration::from_secs(60)));
}

#[test]
fn waking_output_removal_is_bounded_by_the_grace_deadline() {
    let now = Instant::now();
    let deadline = now + DPMS_WAKE_TOPOLOGY_GRACE;
    let mut guard = DpmsTopologyGuard::default();
    guard.note_powered_off(output(2));
    guard.note_wake(output(2), now);

    assert_eq!(
        guard.defer_missing_outputs(now, [output(1), output(2)], [output(1)],),
        Some(DeferredDpmsTopology {
            missing_outputs: 1,
            grace_until: Some(deadline),
            first_observation: true,
        })
    );
    assert_eq!(
        guard.limit_dispatch_timeout(now, Duration::from_secs(30)),
        DPMS_WAKE_TOPOLOGY_GRACE,
    );
    assert!(guard.service_deadline(deadline));
    assert_eq!(
        guard.defer_missing_outputs(deadline, [output(1), output(2)], [output(1)],),
        None,
    );
}

#[test]
fn recovered_connector_cancels_the_pending_removal() {
    let now = Instant::now();
    let mut guard = DpmsTopologyGuard::default();
    guard.note_powered_off(output(2));
    guard.note_wake(output(2), now);
    assert!(
        guard
            .defer_missing_outputs(now, [output(1), output(2)], [output(1)])
            .is_some()
    );

    assert_eq!(
        guard.defer_missing_outputs(
            now + Duration::from_millis(500),
            [output(1), output(2)],
            [output(1), output(2)],
        ),
        None,
    );
    assert!(!guard.service_deadline(now + DPMS_WAKE_TOPOLOGY_GRACE));
}

#[test]
fn genuine_non_dpms_removal_is_never_deferred() {
    let now = Instant::now();
    let mut guard = DpmsTopologyGuard::default();
    guard.note_powered_off(output(2));
    guard.note_wake(output(2), now);

    assert_eq!(
        guard.defer_missing_outputs(now, [output(1), output(2)], [output(2)],),
        None,
    );
}

#[test]
fn recovery_cancellation_removes_all_dpms_exceptions() {
    let now = Instant::now();
    let mut guard = DpmsTopologyGuard::default();
    guard.note_powered_off(output(2));
    guard.note_wake(output(2), now);
    guard.cancel();

    assert_eq!(
        guard.defer_missing_outputs(now, [output(1), output(2)], [output(1)],),
        None,
    );
}

#[test]
fn power_button_wake_guard_suppresses_off_until_kms_frame_and_grace_expire() {
    let start = Instant::now();
    let mut guard = PowerButtonWakeGuard::default();
    assert!(!guard.suppressing_off(start));

    // Начало пробуждения: пока KMS-кадр не отправлен, повторное нажатие подавляется,
    // даже если кадр строится дольше окна защиты.
    guard.note_wake_started(start);
    let long_modeset = start + POWER_BUTTON_WAKE_GRACE + Duration::from_millis(400);
    guard.sync(true, long_modeset);
    assert!(guard.suppressing_off(long_modeset));

    // Кадр отправлен: окно защиты отсчитывается от этого момента.
    let kms_submitted = long_modeset + Duration::from_millis(50);
    guard.sync(false, kms_submitted);
    assert!(guard.suppressing_off(kms_submitted));
    assert!(guard.suppressing_off(kms_submitted + POWER_BUTTON_WAKE_GRACE - Duration::from_millis(1)));

    // После окна защиты кнопка питания снова выключает экран.
    let after_grace = kms_submitted + POWER_BUTTON_WAKE_GRACE;
    guard.sync(false, after_grace);
    assert!(!guard.suppressing_off(after_grace));
}

#[test]
fn power_button_wake_guard_clears_when_outputs_power_off() {
    let start = Instant::now();
    let mut guard = PowerButtonWakeGuard::default();
    guard.note_wake_started(start);
    assert!(guard.suppressing_off(start));

    guard.note_powered_off();
    assert!(!guard.suppressing_off(start));
}
