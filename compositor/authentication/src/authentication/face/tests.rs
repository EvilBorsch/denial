use super::*;
use crate::{AuthenticationController, AuthenticationEventKind, UnavailableBackend};
use std::io::{BufRead, BufReader};
use std::os::unix::net::UnixListener;
use std::sync::atomic::AtomicBool;
use std::sync::mpsc;
use std::thread;

struct ControlledBackend {
    enrolled: bool,
    looks: mpsc::Sender<()>,
    answers: mpsc::Receiver<Look>,
    /// Somebody else is before the camera when a look is cancelled.
    stranger: Arc<AtomicBool>,
}

impl FaceBackend for ControlledBackend {
    fn prepare(&mut self) -> bool {
        self.enrolled
    }

    fn look(&mut self, cancelled: &dyn Fn() -> bool, _changed: &Wakeup) -> Look {
        self.looks.send(()).unwrap();
        loop {
            if cancelled() {
                return if self.stranger.load(Ordering::Relaxed) {
                    Look::NoMatch
                } else {
                    Look::Cancelled
                };
            }
            if let Ok(answer) = self.answers.recv_timeout(Duration::from_millis(5)) {
                return answer;
            }
        }
    }

    fn release(&mut self) {}
}

struct Tablet {
    controller: AuthenticationController,
    looks: mpsc::Receiver<()>,
    answers: mpsc::Sender<Look>,
    stranger: Arc<AtomicBool>,
}

impl Tablet {
    /// An unlocked session with the screen on, which a typed credential has
    /// opened since the start.
    fn new(enrolled: bool) -> Self {
        let controller = AuthenticationController::with_backend(
            Box::new(UnavailableBackend {
                reason: "test".into(),
            }),
            None,
            false,
        )
        .unwrap();
        controller.set_displays_lit(true);
        let (looked, looks) = mpsc::channel();
        let (answers, answered) = mpsc::channel();
        let shared = Arc::clone(&controller.shared);
        let stranger = Arc::new(AtomicBool::new(false));
        let mut backend = ControlledBackend {
            enrolled,
            looks: looked,
            answers: answered,
            stranger: Arc::clone(&stranger),
        };
        *lock_unpoisoned(&controller.face_worker) =
            Some(thread::spawn(move || run_worker(&shared, &mut backend)));
        Self {
            controller,
            looks,
            answers,
            stranger,
        }
    }

    fn lock_and_go_dark(&self) {
        self.controller.lock();
        self.controller.set_displays_lit(false);
    }

    fn wake(&self) {
        self.controller.set_displays_lit(true);
    }

    fn looks(&self) -> bool {
        self.looks.recv_timeout(Duration::from_millis(300)).is_ok()
    }

    /// Touches the lock screen this long after now.
    fn touch_after(&self, delay: Duration) {
        note_activity(&self.controller.shared, Instant::now() + delay);
    }

    fn wait_for_face(&self, expected: Option<&str>) {
        let deadline = Instant::now() + Duration::from_secs(2);
        while lock_unpoisoned(&self.controller.shared.state)
            .face
            .wire_name()
            != expected
        {
            assert!(Instant::now() < deadline, "the face is not {expected:?}");
            thread::sleep(Duration::from_millis(1));
        }
    }

    fn unlocks(&self) -> bool {
        let deadline = Instant::now() + Duration::from_millis(500);
        while self.controller.locked() && Instant::now() < deadline {
            self.controller
                .advance_fingerprint_unlock(Instant::now(), true);
            thread::sleep(Duration::from_millis(1));
        }
        !self.controller.locked()
    }
}

#[test]
fn waking_the_tablet_unlocks_it_for_its_owner() {
    let tablet = Tablet::new(true);
    tablet.lock_and_go_dark();
    assert!(!tablet.looks(), "the camera stays off in the dark");
    tablet.wake();
    assert!(tablet.looks());
    tablet.wait_for_face(Some("looking"));
    tablet.answers.send(Look::Match).unwrap();
    assert!(tablet.unlocks());
    let credentials: Vec<_> = std::iter::from_fn(|| tablet.controller.try_event())
        .filter(|event| matches!(event.kind, AuthenticationEventKind::Credential { .. }))
        .map(|event| event.message)
        .collect();
    assert!(
        credentials
            .iter()
            .any(|message| message == r#"{"face":"looking"}"#),
        "{credentials:?}"
    );
}

#[test]
fn locking_with_the_screen_on_does_not_open_it_again() {
    let tablet = Tablet::new(true);
    tablet.controller.lock();
    tablet.touch_after(Duration::ZERO);
    assert!(!tablet.looks(), "whoever locked it is still in front");
    tablet.touch_after(LOOK_AGAIN);
    assert!(tablet.looks());
}

#[test]
fn an_empty_look_starts_again_with_a_touch_and_costs_no_try() {
    let tablet = Tablet::new(true);
    tablet.lock_and_go_dark();
    tablet.wake();
    for _ in 0..=FACE_LIMIT {
        assert!(tablet.looks());
        tablet.answers.send(Look::Nobody).unwrap();
        tablet.wait_for_face(Some("ready"));
        assert!(!tablet.looks(), "nobody touched it");
        tablet.touch_after(LOOK_AGAIN);
    }
    assert!(tablet.looks());
}

#[test]
fn strangers_run_out_of_tries_until_a_typed_unlock() {
    let tablet = Tablet::new(true);
    for tried in 1..=FACE_LIMIT {
        tablet.lock_and_go_dark();
        tablet.wake();
        assert!(tablet.looks());
        tablet.answers.send(Look::NoMatch).unwrap();
        tablet.wait_for_face(Some(if tried < FACE_LIMIT {
            "rejected"
        } else {
            "exhausted"
        }));
        assert!(tablet.controller.locked());
    }
    tablet.lock_and_go_dark();
    tablet.wake();
    assert!(!tablet.looks());
}

#[test]
fn turning_the_screen_off_gives_a_stranger_no_try_back() {
    let tablet = Tablet::new(true);
    tablet.stranger.store(true, Ordering::Relaxed);
    tablet.lock_and_go_dark();
    for tried in 1..=FACE_LIMIT {
        tablet.wake();
        assert!(tablet.looks());
        tablet.controller.set_displays_lit(false);
        tablet.wait_for_face(Some(if tried < FACE_LIMIT {
            "rejected"
        } else {
            "exhausted"
        }));
    }
    tablet.wake();
    assert!(!tablet.looks());
}

#[test]
fn going_dark_or_locking_again_drops_a_late_match() {
    let tablet = Tablet::new(true);
    tablet.lock_and_go_dark();
    tablet.wake();
    assert!(tablet.looks());
    tablet.controller.set_displays_lit(false);
    tablet.wait_for_face(Some("ready"));
    assert!(!tablet.controller.fingerprint_unlock_pending());
    tablet.wake();
    assert!(tablet.looks(), "the next wake looks again");
}

#[test]
fn the_face_waits_for_the_first_typed_unlock_and_for_its_switch() {
    let tablet = Tablet::new(true);
    lock_unpoisoned(&tablet.controller.shared.state).typed_since_start = false;
    tablet.lock_and_go_dark();
    tablet.wake();
    assert!(!tablet.looks(), "the first unlock after a start is typed");
    lock_unpoisoned(&tablet.controller.shared.state).typed_since_start = true;
    tablet.controller.enable_face(false);
    tablet.lock_and_go_dark();
    tablet.wake();
    assert!(!tablet.looks(), "switched off in Settings");
}

#[test]
fn without_an_enrolled_face_the_lock_screen_says_nothing_of_it() {
    let tablet = Tablet::new(false);
    tablet.lock_and_go_dark();
    tablet.wake();
    assert!(!tablet.looks());
    tablet.wait_for_face(None);
}

#[test]
fn the_service_is_asked_over_one_connection_and_told_to_stop() {
    let directory = std::env::temp_dir().join(format!("denial-face-{}", std::process::id()));
    std::fs::create_dir_all(&directory).unwrap();
    let socket = directory.join("face.sock");
    let enrolled = directory.join("user.npy");
    let _ = std::fs::remove_file(&socket);
    let listener = UnixListener::bind(&socket).unwrap();
    let mut backend = SocketBackend::at(&socket, enrolled.clone());
    assert!(!backend.prepare(), "nobody is enrolled yet");
    std::fs::write(&enrolled, b"").unwrap();
    assert!(backend.prepare());

    let service = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut lines = BufReader::new(stream.try_clone().unwrap()).lines();
        for (command, answer) in [
            ("session", ""),
            ("look", "no\n"),
            ("look", "nobody\n"),
            ("look", ""),
            ("stop", "stopped\n"),
            ("look", ""),
            ("stop", "ok\n"),
            ("look", ""),
            ("stop", "no\n"),
        ] {
            assert_eq!(lines.next().unwrap().unwrap(), command);
            stream.write_all(answer.as_bytes()).unwrap();
        }
    });
    let changed = Wakeup::new().unwrap();
    assert_eq!(backend.look(&|| false, &changed), Look::NoMatch);
    assert_eq!(backend.look(&|| false, &changed), Look::Nobody);
    assert_eq!(backend.look(&|| true, &changed), Look::Cancelled);
    assert_eq!(backend.look(&|| true, &changed), Look::Cancelled);
    assert_eq!(backend.look(&|| true, &changed), Look::NoMatch);
    service.join().unwrap();
    assert_eq!(
        backend.look(&|| false, &changed),
        Look::Unavailable,
        "the service is gone"
    );
    std::fs::remove_dir_all(&directory).unwrap();
}
