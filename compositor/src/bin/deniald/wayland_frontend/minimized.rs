//! How often a minimized window may draw, and what Denial shows meanwhile.
//!
//! On the phone a minimized window gets no frame callbacks: it is paused, and
//! Denial keeps showing its last frame. Some clients draw a transparent
//! buffer once they are suspended; that frame never reaches the scene. The
//! callbacks a paused window asks for are parked and sent once it is
//! restored, and the kept frame stays until the restored window shows a new
//! one, or for half a second at most: the kept frame holds the client's
//! buffer, and a client may need that buffer back before it can draw again
//! (Chrome acknowledges a frame only once the buffer of the frame before it is
//! released), so waiting longer could freeze the window for good. The desktop
//! shell lets minimized windows draw at the output's rate, and so do windows
//! on a desk next to the phone.
//!
//! A paused window given a new size, such as the app that leaves a Split
//! View pair and is minimized at once, would keep a frame of its old size:
//! it draws until its frame at the new size is in the scene, and keeps that
//! one.
//!
//! A window that committed a frame while minimized shows that frame as soon
//! as it is restored, so the buffer under its kept frame goes back to the
//! client at once.
//!
//! A restored window that has not drawn when its kept frame goes reports what
//! its surfaces committed meanwhile: how many commits arrived, how many
//! applied and how many applied while it still counted as minimized. For three
//! seconds after a restore, each of the window's surfaces reports the
//! commits it applied and the buffers it published to the scene.
//!
//! The phone's lock screen covers every window: all of them are suspended
//! while the session is locked, so apps stay paused until it unlocks. One
//! window may show over the lock screen and keep running: the calls app's
//! while its call stands, the clock app's while its alarm rings, or the
//! camera's on the terms of `lock_camera`.

use std::collections::{HashMap, HashSet};
use std::time::{Duration, Instant};

use smithay::desktop::Window;
#[cfg(feature = "flutter")]
use smithay::reexports::calloop::timer::{TimeoutAction, Timer};
use smithay::reexports::wayland_server::Resource;
use smithay::reexports::wayland_server::backend::ObjectId;
use smithay::reexports::wayland_server::protocol::wl_surface::WlSurface;
use smithay::wayland::compositor::{TraversalAction, with_surface_tree_upward};

use tracing::{info, warn};

#[cfg(feature = "flutter")]
use super::RuntimeState;
use super::WaylandFrontend;
use super::managed_window::ManagedWindow;

/// How often a window gets frame callbacks. Per-app rates for minimized
/// windows go here.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum FramePace {
    /// Every output frame it is on.
    Output,
    /// None until it is restored.
    Paused,
}

/// Where a paused window given a new size is in drawing at that size.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Redraw {
    /// Its frame at the new size is not committed yet.
    Waiting,
    /// That frame is committed: the next scene shows it, and keeps it.
    Drawn,
}

/// How long a restored window may show its kept frame without drawing.
const THAW_LIMIT: Duration = Duration::from_millis(500);

/// How long Denial follows a restored window's surfaces before it reports.
const RESTORE_WATCH: Duration = Duration::from_secs(3);

/// What one surface of a restored window did since the restore.
#[derive(Debug, Default)]
struct SurfaceTally {
    applied: u32,
    visual: u32,
    published: u32,
}

/// The window restored last, followed for [`RESTORE_WATCH`].
#[derive(Debug)]
struct RestoreWatch {
    root: ObjectId,
    since: Instant,
    /// Publishes skipped because the window was frozen.
    held: u32,
    surfaces: HashMap<ObjectId, SurfaceTally>,
}

/// A restored window still showing its kept frame, and what its surfaces
/// committed since it was restored.
#[derive(Debug)]
struct Thaw {
    since: Instant,
    /// Commits that reached Denial, before any blocker held them.
    arrived: u32,
    /// Commits Denial applied.
    applied: u32,
    /// Applied commits with new content while the window was minimized.
    visual_while_minimized: u32,
}

impl Thaw {
    fn new(since: Instant) -> Self {
        Self {
            since,
            arrived: 0,
            applied: 0,
            visual_while_minimized: 0,
        }
    }
}

#[derive(Debug, Default)]
pub(super) struct MinimizedWindows {
    /// Paused windows that asked for a frame callback.
    parked: HashSet<ObjectId>,
    /// Restored windows still showing their kept frame.
    thawing: HashMap<ObjectId, Thaw>,
    /// Paused windows drawing once at a new size.
    redrawing: HashMap<ObjectId, Redraw>,
    /// The window restored last, while it is followed.
    watch: Option<RestoreWatch>,
    /// The textures of frozen windows in the scene last built: they keep
    /// their frame without being given a new one.
    kept_textures: Vec<u64>,
    /// The lock screen covers every window.
    covered: bool,
    /// The window shown over the lock screen, by root surface.
    over_lock: Option<ObjectId>,
}

impl MinimizedWindows {
    /// Ends the thaw that began at `since` once the restored window rooted at
    /// `root` has shown its kept frame for [`THAW_LIMIT`] by `now`. A thaw
    /// that ended or began again meanwhile, or a window minimized again,
    /// keeps its state.
    fn end_overdue_thaw(
        &mut self,
        root: &ObjectId,
        since: Instant,
        now: Instant,
        minimized: bool,
    ) -> Option<Thaw> {
        let thaw = self.thawing.get(root)?;
        if minimized || thaw.since != since || now.duration_since(since) < THAW_LIMIT {
            return None;
        }
        self.thawing.remove(root)
    }

    /// The paused window rooted at `root` draws until its frame at its new
    /// size is in the scene. Returns whether it had parked frame callbacks,
    /// which it needs to draw.
    fn start_redraw(&mut self, root: ObjectId) -> bool {
        let parked = self.parked.remove(&root);
        self.redrawing.insert(root, Redraw::Waiting);
        parked
    }

    /// The window rooted at `root` committed its frame at its new size.
    fn redrawn(&mut self, root: &ObjectId) {
        if let Some(redraw) = self.redrawing.get_mut(root) {
            *redraw = Redraw::Drawn;
        }
    }

    /// A scene took the window rooted at `root` as it is: one that drew at
    /// its new size keeps that frame from the next scene on.
    fn end_redraw(&mut self, root: &ObjectId) {
        if self.redrawing.get(root) == Some(&Redraw::Drawn) {
            self.redrawing.remove(root);
        }
    }
}

fn window_names_app(window: &Window, app_id: &str) -> bool {
    ManagedWindow::new(window)
        .and_then(|managed| managed.identity())
        .is_some_and(|identity| identity.app_id() == app_id)
}

impl WaylandFrontend {
    fn surface_is_hidden_on_phone(&self, root: &ObjectId) -> bool {
        #[cfg(feature = "flutter")]
        {
            self.root_on_phone(root)
                && self.input_visibility_known
                && self
                    .window_record_for_surface(root)
                    .is_some_and(|record| record.seen_visible && !record.visible)
        }
        #[cfg(not(feature = "flutter"))]
        {
            let _ = root;
            false
        }
    }

    fn surface_is_offscreen_in_screens(&self, root: &ObjectId) -> bool {
        #[cfg(feature = "flutter")]
        {
            self.window_record_for_surface(root)
                .is_some_and(|record| record.offscreen_in_screens)
        }
        #[cfg(not(feature = "flutter"))]
        {
            let _ = root;
            false
        }
    }

    /// Whether the window rooted at `root` should be paused (no frame callbacks).
    fn surface_is_paused(&self, root: &ObjectId) -> bool {
        let covered = self.minimized_windows.covered
            && self.minimized_windows.over_lock.as_ref() != Some(root);
        let paused_on_phone =
            (self.surface_is_minimized(root) && self.root_on_phone(root))
                || self.surface_is_hidden_on_phone(root);
        covered || paused_on_phone || self.surface_is_offscreen_in_screens(root)
    }

    /// Whether `window` should carry xdg `suspended`.
    pub(super) fn window_should_be_suspended(&self, window: &Window) -> bool {
        if self.window_over_lock(window) {
            return false;
        }
        let Some(root) = self.window_root_surface(window) else {
            return self.minimized_windows.covered;
        };
        let id = root.id();
        self.minimized_windows.covered
            || self.surface_is_minimized(&id)
            || self.surface_is_hidden_on_phone(&id)
            || self.surface_is_offscreen_in_screens(&id)
    }

    /// Synchronizes xdg `suspended` and parked frame callbacks for all windows.
    pub(super) fn sync_window_suspension(&mut self) {
        let windows = self.space.elements().cloned().collect::<Vec<_>>();
        for window in &windows {
            let Some(root) = self.window_root_surface(window) else {
                continue;
            };
            let id = root.id();
            let suspended = self.window_should_be_suspended(window);
            if let Some(managed) = ManagedWindow::new(window) {
                managed.prepare_suspended(suspended);
            }
            let paused =
                self.surface_is_paused(&id) && !self.minimized_windows.redrawing.contains_key(&id);
            if paused {
                if self.pending_frame_callback_windows.remove(&id) {
                    self.minimized_windows.parked.insert(id);
                }
            } else if self.minimized_windows.parked.remove(&id) {
                self.pending_frame_callback_windows.insert(id);
            }
        }
    }

    fn frame_pace(&self, root: &ObjectId) -> FramePace {
        if self.surface_is_paused(root) && !self.minimized_windows.redrawing.contains_key(root) {
            FramePace::Paused
        } else {
            FramePace::Output
        }
    }

    /// Whether the window rooted at `root` gets no frame callbacks until it
    /// is restored.
    pub(super) fn window_paused(&self, root: &ObjectId) -> bool {
        self.frame_pace(root) == FramePace::Paused
    }

    /// Queues the frame callbacks of the window rooted at `root` for the next
    /// output frame, or parks them while the window is paused.
    pub(super) fn queue_window_frame_callbacks(&mut self, root: ObjectId) {
        match self.frame_pace(&root) {
            FramePace::Output => {
                self.pending_frame_callback_windows.insert(root);
            }
            FramePace::Paused => {
                self.minimized_windows.parked.insert(root);
            }
        }
    }

    /// Follows the window rooted at `root` being minimized or restored.
    pub(super) fn minimized_changed(&mut self, root: &ObjectId, minimized: bool) {
        if !self.root_on_phone(root) {
            return;
        }
        if minimized {
            self.minimized_windows.thawing.remove(root);
            if self.pending_frame_callback_windows.remove(root) {
                self.minimized_windows.parked.insert(root.clone());
            }
            // Minimized before it drew at the size it was just given.
            if self.resize_undrawn(root) {
                self.redraw_paused_window(root);
            }
        } else {
            self.minimized_windows.redrawing.remove(root);
            self.keep_window_on_phone(root);
            self.report_restore_watch();
            info!(surface_id = ?root, "window restored");
            self.minimized_windows.watch = Some(RestoreWatch {
                root: root.clone(),
                since: Instant::now(),
                held: 0,
                surfaces: HashMap::new(),
            });
            if !self.publish_held_frames(root) {
                let since = Instant::now();
                self.minimized_windows
                    .thawing
                    .insert(root.clone(), Thaw::new(since));
                #[cfg(feature = "flutter")]
                self.limit_kept_frame(root.clone(), since);
            }
            if self.minimized_windows.parked.remove(root) {
                self.pending_frame_callback_windows.insert(root.clone());
            }
        }
    }

    /// The paused window rooted at `root` was given a size it has not drawn
    /// at: it draws until its frame at that size is in the scene, and keeps
    /// that frame instead of one of its old size.
    pub(super) fn redraw_paused_window(&mut self, root: &ObjectId) {
        if self.frame_pace(root) != FramePace::Paused {
            return;
        }
        if self.minimized_windows.start_redraw(root.clone()) {
            self.pending_frame_callback_windows.insert(root.clone());
        }
        info!(surface_id = ?root, "paused window draws at its new size");
    }

    /// Whether the window rooted at `root` has yet to commit the size it was
    /// last configured to.
    fn resize_undrawn(&self, root: &ObjectId) -> bool {
        let Some(window) = self.space.elements().find(|window| {
            self.window_root_surface(window)
                .is_some_and(|surface| surface.id() == *root)
        }) else {
            return false;
        };
        let Some(target) = self.recorded_exact_window_geometry(window) else {
            return false;
        };
        window.toplevel().is_some_and(|toplevel| {
            toplevel.with_committed_state(|state| state.and_then(|state| state.size))
                != Some(target.size)
        })
    }

    /// A scene took the window rooted at `root` as it is.
    pub(super) fn window_in_scene(&mut self, root: &ObjectId) {
        self.minimized_windows.end_redraw(root);
    }

    /// Publishes the frames the restored window rooted at `root` committed
    /// while it was minimized, which the kept frame held back. Returns
    /// whether there were any: the window then shows them at once, and the
    /// buffers under its kept frame go back to the client.
    fn publish_held_frames(&mut self, root: &ObjectId) -> bool {
        let Some(surface) = self
            .space
            .elements()
            .find_map(|window| self.window_root_surface(window).filter(|s| s.id() == *root))
        else {
            return false;
        };
        let mut held = 0_u32;
        with_surface_tree_upward(
            &surface,
            (),
            |_, _, _| TraversalAction::DoChildren(()),
            |surface, _, _| {
                held += u32::from(self.surfaces.has_pending_commit(&surface.id()))
            },
            |_, _, _| true,
        );
        if held == 0 {
            return false;
        }
        let published = self.publish_surface_commits(&surface);
        info!(
            surface_id = ?root,
            surfaces = held,
            "restored window shows the frame it committed while minimized"
        );
        self.recycle_published_surface_ids(published.buffer_surface_ids);
        true
    }


    /// Whether the lock screen covers every window: they stay suspended.
    pub(super) fn windows_covered(&self) -> bool {
        self.minimized_windows.covered
    }

    /// Whether the lock screen keeps `window` suspended: every window but the
    /// one shown over it.
    pub(super) fn window_covered(&self, window: &Window) -> bool {
        self.minimized_windows.covered && !self.window_over_lock(window)
    }

    pub(super) fn window_over_lock(&self, window: &Window) -> bool {
        self.minimized_windows
            .over_lock
            .as_ref()
            .is_some_and(|over_lock| {
                self.window_root_surface(window)
                    .is_some_and(|root| root.id() == *over_lock)
            })
    }

    /// The window of `app_id`, as it names itself.
    pub(super) fn window_of_app(&self, app_id: &str) -> Option<Window> {
        self.space
            .elements()
            .find(|window| window_names_app(window, app_id))
            .cloned()
    }

    /// Whether `window` belongs to the process Denial started for the lock
    /// screen's camera: an unsandboxed Wayland client in that process's
    /// session.
    pub(super) fn window_of_lock_camera(
        &self,
        window: &Window,
        camera: &crate::lock_camera::LockCamera,
    ) -> bool {
        let Some(process) = camera.process() else {
            return false;
        };
        window
            .toplevel()
            .and_then(|toplevel| toplevel.wl_surface().client())
            .filter(super::security_context::is_public_session_client)
            .and_then(|client| client.get_credentials(&self.display_handle).ok())
            // SAFETY: getsid reads a number and touches no memory.
            .is_some_and(|credentials| unsafe { libc::getsid(credentials.pid) } == process)
    }

    /// The window the lock screen's camera has open, whatever its state.
    pub(crate) fn lock_camera_window(
        &self,
        camera: &crate::lock_camera::LockCamera,
    ) -> Option<crate::lock_camera::CameraWindow> {
        camera.process()?;
        let app_id = self.settings.camera_app();
        self.space.elements().find_map(|window| {
            if !window_names_app(window, app_id) || !self.window_of_lock_camera(window, camera) {
                return None;
            }
            let root = self.window_root_surface(window)?;
            Some(crate::lock_camera::CameraWindow {
                id: self.surface_id(&root)?,
                minimized: self.surface_is_minimized(&root.id()),
                drawn: !window.bbox().is_empty(),
            })
        })
    }

    /// Shows `window` over the lock screen and lets it run, or none with
    /// `None`. Returns the window when it newly shows there.
    pub(super) fn set_over_lock_window(&mut self, window: Option<Window>) -> Option<Window> {
        let window = window.filter(|_| self.mobile_shell && self.minimized_windows.covered);
        let root = window
            .as_ref()
            .and_then(|window| self.window_root_surface(window))
            .map(|root| root.id());
        if root == self.minimized_windows.over_lock {
            return None;
        }
        let previous = std::mem::replace(&mut self.minimized_windows.over_lock, root);
        self.charge_hold_dirty = true;
        if let Some(previous) = previous
            && let Some(window) = self.space.elements().find(|window| {
                self.window_root_surface(window)
                    .is_some_and(|root| root.id() == previous)
            })
            && let Some(managed) = ManagedWindow::new(window)
        {
            managed.prepare_suspended(self.window_should_be_suspended(window));
        }
        let window = window?;
        if let Some(managed) = ManagedWindow::new(&window) {
            managed.prepare_suspended(false);
        }
        Some(window)
    }

    /// Follows the session lock: suspends every window while the lock screen
    /// covers it (in both tablet and desktop modes), and restores unlocked state.
    pub(crate) fn synchronize_window_cover(&mut self, locked: bool) {
        if self.minimized_windows.covered == locked {
            return;
        }
        self.minimized_windows.covered = locked;
        self.minimized_windows.over_lock = None;
        self.charge_hold_dirty = true;
        self.sync_window_suspension();
    }

    pub(crate) fn mobile_shell(&self) -> bool {
        self.mobile_shell
    }

    /// Whether any window is currently minimized or thawing and could therefore
    /// be frozen on mobile.
    pub(super) fn has_potentially_frozen_windows(&self) -> bool {
        !self.minimized_windows.thawing.is_empty()
            || self.window_registry.iter().any(|(_, record)| record.minimized)
    }

    /// Whether the window rooted at `root` shows its kept frame instead of
    /// its committed buffers.
    pub(super) fn window_frozen(&self, root: &ObjectId) -> bool {
        let paused =
            self.surface_is_minimized(root) && !self.minimized_windows.redrawing.contains_key(root);
        (paused || self.minimized_windows.thawing.contains_key(root)) && self.root_on_phone(root)
    }

    /// A commit reached a surface, before any blocker holds it.
    pub(super) fn note_thawing_commit_arrived(&mut self, surface: &WlSurface) {
        if self.minimized_windows.thawing.is_empty() {
            return;
        }
        let Some(root) = self.owning_toplevel_surface(surface) else {
            return;
        };
        let root = root.id();
        if let Some(thaw) = self.minimized_windows.thawing.get_mut(&root) {
            thaw.arrived += 1;
        }
    }

    /// A surface's commit applied. One with new content makes a restored
    /// window it belongs to show its buffers again from this commit on.
    pub(super) fn thaw_on_commit(&mut self, surface: &WlSurface, visual: bool) {
        if let Some(tally) = self.watched_surface(surface) {
            tally.applied += 1;
            tally.visual += u32::from(visual);
        }
        if self
            .minimized_windows
            .watch
            .as_ref()
            .is_some_and(|watch| watch.since.elapsed() >= RESTORE_WATCH)
        {
            self.report_restore_watch();
        }
        if visual
            && !self.minimized_windows.redrawing.is_empty()
            && let Some(root) = self.owning_toplevel_surface(surface)
            && self.minimized_windows.redrawing.contains_key(&root.id())
            && !self.resize_undrawn(&root.id())
        {
            self.minimized_windows.redrawn(&root.id());
        }
        if self.minimized_windows.thawing.is_empty() {
            return;
        }
        let Some(root) = self.owning_toplevel_surface(surface) else {
            return;
        };
        let root = root.id();
        let minimized = self.surface_is_minimized(&root);
        let Some(thaw) = self.minimized_windows.thawing.get_mut(&root) else {
            return;
        };
        thaw.applied += 1;
        if !visual {
            return;
        }
        if minimized {
            thaw.visual_while_minimized += 1;
            return;
        }
        let thaw = self
            .minimized_windows
            .thawing
            .remove(&root)
            .expect("thawing window exists");
        info!(
            surface_id = ?root,
            by = ?surface.id(),
            frozen_ms = thaw.since.elapsed().as_millis() as u64,
            arrived = thaw.arrived,
            applied = thaw.applied,
            "restored window shows new frames again"
        );
    }

    /// The tally of `surface` when it belongs to the followed window.
    fn watched_surface(&mut self, surface: &WlSurface) -> Option<&mut SurfaceTally> {
        let watched = self.minimized_windows.watch.as_ref()?.root.clone();
        let root = self.owning_toplevel_surface(surface)?;
        if root.id() != watched {
            return None;
        }
        Some(
            self.minimized_windows
                .watch
                .as_mut()?
                .surfaces
                .entry(surface.id())
                .or_default(),
        )
    }

    /// A publish of the window rooted at `root` waited for it to thaw.
    pub(super) fn note_held_publish(&mut self, root: &ObjectId) {
        if let Some(watch) = self.minimized_windows.watch.as_mut()
            && watch.root == *root
        {
            watch.held += 1;
        }
    }

    /// `surface`'s applied commit reached the scene.
    pub(super) fn note_published(&mut self, surface: &WlSurface) {
        if let Some(tally) = self.watched_surface(surface) {
            tally.published += 1;
        }
    }

    fn report_restore_watch(&mut self) {
        let Some(watch) = self.minimized_windows.watch.take() else {
            return;
        };
        info!(
            surface_id = ?watch.root,
            watched_ms = watch.since.elapsed().as_millis() as u64,
            held = watch.held,
            minimized = self.surface_is_minimized(&watch.root),
            frozen = self.window_frozen(&watch.root),
            surfaces = watch.surfaces.len(),
            "restored window after the restore"
        );
        for (surface, tally) in &watch.surfaces {
            let stable_id = self.surfaces.stable_id(surface);
            info!(
                root = ?watch.root,
                surface_id = ?surface,
                stable_id,
                in_scene = stable_id.is_some_and(|id| self.scene_surface_windows.contains_key(&id)),
                applied = tally.applied,
                visual = tally.visual,
                published = tally.published,
                "restored window surface"
            );
        }
    }

    /// Lets the window rooted at `root`, restored at `since`, show its
    /// committed buffers [`THAW_LIMIT`] later even if it has not drawn.
    #[cfg(feature = "flutter")]
    fn limit_kept_frame(&self, root: ObjectId, since: Instant) {
        let timer = Timer::from_deadline(since + THAW_LIMIT);
        if let Err(error) = self.loop_handle.insert_source(timer, move |_, _, state| {
            release_kept_frame(state, &root, since);
            TimeoutAction::Drop
        }) {
            warn!(%error, "could not limit a restored window's kept frame");
        }
    }

    pub(super) fn clear_kept_textures(&mut self) {
        self.minimized_windows.kept_textures.clear();
    }

    pub(super) fn keep_texture(&mut self, texture_id: u64) {
        self.minimized_windows.kept_textures.push(texture_id);
    }

    /// The textures of frozen windows in the scene last built.
    pub fn kept_texture_ids(&self) -> &[u64] {
        &self.minimized_windows.kept_textures
    }

    pub(super) fn forget_minimized_window(&mut self, root: &ObjectId) {
        self.minimized_windows.parked.remove(root);
        self.minimized_windows.thawing.remove(root);
        self.minimized_windows.redrawing.remove(root);
    }
}

/// Shows the committed buffers of the window rooted at `root` when it has not
/// drawn since its restore at `since`: the scene lets go of the kept frame
/// and so of the client buffer under it.
#[cfg(feature = "flutter")]
fn release_kept_frame(state: &mut RuntimeState, root: &ObjectId, since: Instant) {
    let Some(frontend) = state.wayland.as_mut() else {
        return;
    };
    let minimized = frontend.surface_is_minimized(root);
    let Some(thaw) =
        frontend
            .minimized_windows
            .end_overdue_thaw(root, since, Instant::now(), minimized)
    else {
        return;
    };
    warn!(
        surface_id = ?root,
        arrived = thaw.arrived,
        applied = thaw.applied,
        visual_while_minimized = thaw.visual_while_minimized,
        "restored window has not drawn: it shows its committed frame instead of the kept one"
    );
    let Some(window_id) = frontend.surfaces.stable_id(root) else {
        return;
    };
    let Some(surface) = frontend.surfaces_by_id.get(&window_id).cloned() else {
        return;
    };
    let published = frontend.publish_surface_commits(&surface);
    frontend.recycle_published_surface_ids(published.buffer_surface_ids);
    state.scene_sync.mark_window_dirty(window_id);
}

#[cfg(test)]
mod tests {
    use super::*;

    fn restored_at(since: Instant) -> (MinimizedWindows, ObjectId) {
        let root = ObjectId::null();
        let mut windows = MinimizedWindows::default();
        windows.thawing.insert(root.clone(), Thaw::new(since));
        (windows, root)
    }

    #[test]
    fn a_restored_window_that_does_not_draw_shows_its_committed_frame_after_the_limit() {
        let since = Instant::now();
        let (mut windows, root) = restored_at(since);

        let early = since + THAW_LIMIT / 2;
        assert!(
            windows
                .end_overdue_thaw(&root, since, early, false)
                .is_none()
        );
        assert!(
            windows.thawing.contains_key(&root),
            "the kept frame stays while the app may still draw"
        );

        let due = since + THAW_LIMIT;
        assert!(windows.end_overdue_thaw(&root, since, due, false).is_some());
        assert!(
            !windows.thawing.contains_key(&root),
            "the window no longer shows its kept frame"
        );
        assert!(windows.end_overdue_thaw(&root, since, due, false).is_none());
    }

    #[test]
    fn the_limit_leaves_windows_that_drew_were_minimized_or_were_restored_again() {
        let since = Instant::now();
        let due = since + THAW_LIMIT;

        // Minimized again before the limit: the kept frame is what the shell
        // shows of a minimized window.
        let (mut windows, root) = restored_at(since);
        assert!(windows.end_overdue_thaw(&root, since, due, true).is_none());
        assert!(windows.thawing.contains_key(&root));

        // Restored again: the newer restore has its own limit.
        let (mut windows, root) = restored_at(since + THAW_LIMIT / 4);
        assert!(windows.end_overdue_thaw(&root, since, due, false).is_none());
        assert!(windows.thawing.contains_key(&root));

        // Drew in time: the thaw already ended.
        let (mut windows, root) = restored_at(since);
        windows.thawing.remove(&root);
        assert!(windows.end_overdue_thaw(&root, since, due, false).is_none());
    }

    #[test]
    fn a_paused_window_given_a_new_size_draws_once_and_keeps_that_frame() {
        // An app leaves its Split View pair for the whole screen and is
        // minimized before it drew: it had asked for a frame.
        let root = ObjectId::null();
        let mut windows = MinimizedWindows::default();
        windows.parked.insert(root.clone());

        assert!(
            windows.start_redraw(root.clone()),
            "its parked frame callback goes out, so it can draw"
        );
        assert!(!windows.parked.contains(&root));

        // Scenes before its frame at the new size show what it has.
        windows.end_redraw(&root);
        assert_eq!(windows.redrawing.get(&root), Some(&Redraw::Waiting));

        // It drew at the new size: the next scene shows that frame, and from
        // then on the window keeps it.
        windows.redrawn(&root);
        assert_eq!(windows.redrawing.get(&root), Some(&Redraw::Drawn));
        windows.end_redraw(&root);
        assert!(!windows.redrawing.contains_key(&root));

        // Without a parked callback it draws when it next asks for one.
        assert!(!windows.start_redraw(root.clone()));
    }
}
