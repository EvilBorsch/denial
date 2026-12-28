//! Face unlock: the front camera looks at who woke the locked session.
//!
//! The camera and the recognition live in a root service behind a socket; it
//! only ever answers for the user on the other end of the connection.

use std::io::{self, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::{Arc, MutexGuard};
use std::time::{Duration, Instant};

use async_io::Async;
use denial_platform::wakeup::Wakeup;
use futures_lite::{AsyncReadExt, future};
use tracing::{info, warn};

use super::{
    AuthenticationBackend, AuthenticationState, PamBackend, SharedAuthentication, credential_event,
    current_username, fingerprint, lock_unpoisoned,
};

const SOCKET: &str = "/run/erhai-face.sock";
/// Holds `<user>.npy` for everyone with an enrolled face; only root reads it.
const STORE: &str = "/var/lib/erhai-face";
/// After this many looks at a wrong face only a typed credential unlocks.
const FACE_LIMIT: u32 = 5;
/// Touching the lit lock screen looks again, but not sooner than this after
/// the previous look or the lock itself: whoever locks is still in front.
const LOOK_AGAIN: Duration = Duration::from_secs(2);

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum Look {
    /// Includes successful PAM account validation, not just a match.
    Match,
    /// A face, but not an enrolled one.
    NoMatch,
    Nobody,
    Cancelled,
    Unavailable,
}

pub(super) trait FaceBackend {
    /// Starts the service, so that a look has only the camera to wait for.
    /// False when the user has no enrolled face.
    fn prepare(&mut self) -> bool;
    /// `changed` wakes whenever the inputs of `cancelled` may have changed.
    fn look(&mut self, cancelled: &dyn Fn() -> bool, changed: &Wakeup) -> Look;
    fn release(&mut self);
}

/// What the lock screen and the worker share about the face.
pub(super) struct FaceState {
    pub(super) enabled: bool,
    enrolled: bool,
    requested: bool,
    looking: bool,
    /// The last look saw a face it does not know.
    rejected: bool,
    /// Unknown faces since the last unlock; locking again does not clear them.
    rejections: u32,
    /// When the last look or the lock ended.
    rested: Instant,
}

impl FaceState {
    pub(super) fn new() -> Self {
        Self {
            enabled: true,
            enrolled: false,
            requested: false,
            looking: false,
            rejected: false,
            rejections: 0,
            rested: Instant::now(),
        }
    }

    pub(super) fn locked(&mut self) {
        self.requested = false;
        self.rejected = false;
        self.rested = Instant::now();
    }

    pub(super) fn unlocked(&mut self) {
        self.rejected = false;
        self.rejections = 0;
    }

    fn exhausted(&self) -> bool {
        self.rejections >= FACE_LIMIT
    }

    /// What the lock screen shows, None where the face cannot unlock.
    pub(super) fn wire_name(&self) -> Option<&'static str> {
        (self.enabled && self.enrolled).then_some(if self.looking {
            "looking"
        } else if self.exhausted() {
            "exhausted"
        } else if self.rejected {
            "rejected"
        } else {
            "ready"
        })
    }
}

/// The displays lit or went dark. Waking a locked session looks at once.
pub(super) fn displays_changed(shared: &SharedAuthentication, lit: bool) {
    if shared.displays_lit.swap(lit, Ordering::AcqRel) == lit {
        return;
    }
    lock_unpoisoned(&shared.state).face.requested = lit;
    shared.notify();
}

/// Somebody touched the locked session after a look that did not unlock.
pub(super) fn note_activity(shared: &SharedAuthentication, now: Instant) {
    let mut state = lock_unpoisoned(&shared.state);
    if state.face.requested
        || state.face.looking
        || state.busy
        || now.saturating_duration_since(state.face.rested) < LOOK_AGAIN
        || !matches!(next_step(shared, &state), Step::Standby(_))
    {
        return;
    }
    state.face.requested = true;
    drop(state);
    shared.notify();
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Step {
    Stop,
    /// Unlocked, or the face may not unlock.
    Rest,
    /// Locked: the service is ready to look.
    Standby(u64),
    Look(u64),
}

/// The first unlock after a start stays typed, as for fingerprints: a face
/// cannot open the keyring that a typed credential does.
fn next_step(shared: &SharedAuthentication, state: &AuthenticationState) -> Step {
    if state.stopping {
        Step::Stop
    } else if !shared.locked.load(Ordering::Acquire)
        || !state.face.enabled
        || !state.typed_since_start
        || state.face.exhausted()
        || state.fingerprint_unlock.is_some()
    {
        Step::Rest
    } else if state.face.requested && shared.displays_lit.load(Ordering::Acquire) {
        Step::Look(state.lock_epoch)
    } else {
        Step::Standby(state.lock_epoch)
    }
}

pub(super) fn run_worker(shared: &Arc<SharedAuthentication>, backend: &mut impl FaceBackend) {
    loop {
        let step = next_step(shared, &lock_unpoisoned(&shared.state));
        let enrolled = match step {
            Step::Stop => return,
            Step::Rest => {
                backend.release();
                None
            }
            Step::Standby(_) | Step::Look(_) => Some(backend.prepare()),
        };
        let mut state = lock_unpoisoned(&shared.state);
        if let Some(enrolled) = enrolled
            && state.face.enrolled != enrolled
        {
            state.face.enrolled = enrolled;
            shared.push_event(credential_event(shared, &state));
        }
        match step {
            Step::Look(epoch) if enrolled == Some(true) => {
                look(shared, backend, state, epoch);
            }
            _ => drop(
                shared
                    .condition
                    .wait_while(state, |state| next_step(shared, state) == step)
                    .unwrap_or_else(|error| error.into_inner()),
            ),
        }
    }
}

fn look(
    shared: &SharedAuthentication,
    backend: &mut impl FaceBackend,
    mut state: MutexGuard<'_, AuthenticationState>,
    epoch: u64,
) {
    state.face.looking = true;
    state.face.rejected = false;
    shared.push_event(credential_event(shared, &state));
    drop(state);

    let started = Instant::now();
    let result = backend.look(
        &|| next_step(shared, &lock_unpoisoned(&shared.state)) != Step::Look(epoch),
        &shared.face_changed,
    );
    info!(
        elapsed_ms = started.elapsed().as_millis() as u64,
        ?result,
        "looked for the user's face"
    );

    let mut state = lock_unpoisoned(&shared.state);
    let current = next_step(shared, &state) == Step::Look(epoch);
    state.face.looking = false;
    state.face.rested = Instant::now();
    // A look cancelled by the screen going dark may already be wanted again.
    if current && result != Look::Cancelled {
        state.face.requested = false;
    }
    match result {
        Look::Match if current => {
            fingerprint::begin_unlock(shared, &mut state, "Face recognized");
        }
        // Turning the screen off does not give a stranger the try back.
        Look::NoMatch if shared.locked.load(Ordering::Acquire) && state.lock_epoch == epoch => {
            state.face.rejected = true;
            state.face.rejections += 1;
            if state.face.exhausted() {
                info!("too many unknown faces; only the PIN or password unlocks");
            }
        }
        _ => {}
    }
    shared.push_event(credential_event(shared, &state));
}

pub(super) struct SocketBackend {
    socket: PathBuf,
    enrolled: PathBuf,
    connection: Option<Async<UnixStream>>,
}

impl SocketBackend {
    pub(super) fn new() -> Self {
        Self::at(
            Path::new(SOCKET),
            Path::new(STORE).join(format!("{}.npy", current_username())),
        )
    }

    fn at(socket: &Path, enrolled: PathBuf) -> Self {
        Self {
            socket: socket.into(),
            enrolled,
            connection: None,
        }
    }

    /// Asks for one look and waits for its answer. A cancelled look is told to
    /// stop, and the service stays for the next one; it still says when it
    /// has seen a wrong face by then.
    fn ask(
        connection: &Async<UnixStream>,
        cancelled: &dyn Fn() -> bool,
        changed: &Wakeup,
    ) -> io::Result<Look> {
        connection.get_ref().write_all(b"look\n")?;
        let mut stopped = false;
        let mut answer = Vec::new();
        let mut reader = connection;
        future::block_on(async {
            while answer.last() != Some(&b'\n') {
                if !stopped && cancelled() {
                    connection.get_ref().write_all(b"stop\n")?;
                    stopped = true;
                }
                let mut byte = [0];
                let read = future::race(async { Some(reader.read(&mut byte).await) }, async {
                    changed.wait().await;
                    None
                })
                .await;
                match read {
                    Some(Ok(1)) => answer.push(byte[0]),
                    Some(Ok(_)) => return Err(io::ErrorKind::UnexpectedEof.into()),
                    Some(Err(error)) => return Err(error),
                    None => {}
                }
            }
            Ok(match answer.as_slice() {
                b"no\n" => Look::NoMatch,
                _ if stopped => Look::Cancelled,
                b"ok\n" => Look::Match,
                b"nobody\n" => Look::Nobody,
                _ => Look::Unavailable,
            })
        })
    }
}

impl FaceBackend for SocketBackend {
    fn prepare(&mut self) -> bool {
        if !self.enrolled.exists() {
            self.connection = None;
            return false;
        }
        if self.connection.is_none() {
            let connection = UnixStream::connect(&self.socket).and_then(|mut stream| {
                stream.write_all(b"session\n")?;
                Async::new(stream)
            });
            match connection {
                Ok(connection) => self.connection = Some(connection),
                Err(error) => warn!(%error, "could not reach the face service"),
            }
        }
        true
    }

    fn look(&mut self, cancelled: &dyn Fn() -> bool, changed: &Wakeup) -> Look {
        let Some(connection) = &self.connection else {
            return Look::Unavailable;
        };
        match Self::ask(connection, cancelled, changed) {
            Ok(Look::Match) => {
                match PamBackend::load().and_then(|backend| backend.validate_account()) {
                    Ok(()) => Look::Match,
                    Err(error) => {
                        warn!(%error, "the face matched but PAM account policy refused the unlock");
                        Look::Unavailable
                    }
                }
            }
            Ok(look) => look,
            Err(error) => {
                warn!(%error, "the face service went away");
                self.connection = None;
                Look::Unavailable
            }
        }
    }

    fn release(&mut self) {
        self.connection = None;
    }
}

#[cfg(test)]
#[path = "face/tests.rs"]
mod tests;
