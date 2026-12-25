//! Screenshot capture and region selection.

use super::*;

impl Session<'_, '_> {
    pub(super) fn begin_pending_screenshot_selection(&mut self) -> Result<bool, Box<dyn Error>> {
        let Self {
            events,
            screenshot_manager: manager,
            topology,
            scheduler,
            swapchain,
            scanouts,
            allocator,
            flutter: runtime,
            ..
        } = self;
        let Some(target_output) = events.pending_screenshot_selection.take() else {
            return Ok(false);
        };
        let Some(manager) = manager.as_mut() else {
            warn!("screenshot selection ignored because the writer is unavailable");
            return Ok(false);
        };
        let snapshot = topology.snapshot();
        let atlas =
            AtlasPlan::for_snapshot(&snapshot).ok_or("screenshot preparation has no atlas")?;
        if scheduler
            .framebuffer_index_for_output(target_output, scanouts)
            .is_none()
        {
            warn!(?target_output, "screenshot target output is not powered");
            return Ok(true);
        }
        let modifier = screenshot_buffer_modifier(scheduler, swapchain.outputs(), target_output)?;
        match manager.begin_selection(allocator, target_output, atlas, modifier) {
            Ok(Some(request_id)) => {
                if let Err(error) = runtime.send_screenshot_action(
                    wire::ShellAction::ScreenshotRegion,
                    request_id,
                    None,
                ) {
                    let _ = manager.cancel_selection(runtime, Some(request_id));
                    return Err(error);
                }
                // The next pass asks the cursor for a frame without it.
                crate::loop_wake::wake();
            }
            Ok(None) => debug!("ignored repeated screenshot selection shortcut"),
            Err(error) => warn!(%error, "could not allocate screenshot selection buffer"),
        }
        Ok(false)
    }

    pub(super) fn handle_cancelled_screenshot(
        &mut self,
        request_id: Option<std::num::NonZeroU64>,
    ) -> Result<(), Box<dyn Error>> {
        let Self {
            screenshot_manager: manager,
            flutter: runtime,
            ..
        } = self;
        let Some(request_id) = request_id else {
            return Ok(());
        };
        let Some(manager) = manager.as_mut() else {
            return Ok(());
        };
        let Some(request_id) = manager.cancel_selection(runtime, Some(request_id.get()))? else {
            return Ok(());
        };
        runtime.send_screenshot_action(wire::ShellAction::ScreenshotDone, request_id, None)?;
        Ok(())
    }

    pub(super) fn handle_screenshot_request(
        &mut self,
        request: Option<flutter_runtime::system_command::ScreenshotRequest>,
    ) -> Result<(), Box<dyn Error>> {
        let Self {
            screenshot_manager: manager,
            renderer,
            flutter: runtime,
            ..
        } = self;
        let Some(request) = request else {
            return Ok(());
        };
        let Some(manager) = manager.as_mut() else {
            warn!("screenshot request ignored because the writer is unavailable");
            return Ok(());
        };

        let Some(request_id) = request.request_id.map(|request_id| request_id.get()) else {
            // Taken once every screen shows a frame without cursor.
            if manager.queue_live(request) {
                // The next pass asks the cursor for a frame without it.
                crate::loop_wake::wake();
            } else {
                debug!("ignored a screenshot while another waits for its frame");
            }
            return Ok(());
        };
        if manager.request_id() != Some(request_id) {
            return Ok(());
        }
        if let Err(error) = manager.finish_selection(renderer, runtime, request) {
            warn!(%error, request_id, "frozen screenshot capture failed");
        }
        runtime.send_screenshot_action(wire::ShellAction::ScreenshotDone, request_id, None)?;
        Ok(())
    }

    /// Captures read composed frames, and a waiting one keeps new frames from
    /// going direct (`plane_candidates::block`). A still screen draws none, so
    /// an output resting on a direct frame is asked for one.
    pub(super) fn compose_for_waiting_captures(&mut self) {
        let screenshot_waiting = self
            .screenshot_manager
            .as_ref()
            .is_some_and(|manager| manager.waiting_since().is_some());
        let frontend = self.events.frontend();
        if !screenshot_waiting && !frontend.has_pending_screencopies() {
            return;
        }
        for output in self.scheduler.screen_outputs() {
            if (screenshot_waiting || frontend.has_pending_screencopy_for_output(output))
                && self.scheduler.rests_on_direct_frame(output)
                && !self.frame_scheduler.output_dirty(output)
            {
                self.frame_scheduler.mark_output_dirty(output);
                self.bypass_tracker.mark_shell_dirty(output);
            }
        }
    }

    /// Takes the waiting screenshots once every output that is on shows a
    /// frame without cursor, the same check Wayland captures pass. Frames
    /// are composed into the atlas before another one can replace them.
    pub(super) fn capture_waiting_screenshots(&mut self) -> Result<(), Box<dyn Error>> {
        let Self {
            screenshot_manager: manager,
            renderer,
            allocator,
            flutter: runtime,
            topology,
            scheduler,
            swapchain,
            ..
        } = self;
        let Some(manager) = manager.as_mut() else {
            return Ok(());
        };
        // The screenshot reads output buffers, which direct frames leave
        // unfinished: it waits for composed ones.
        denial_stagecraft::plane_candidates::block(
            denial_stagecraft::plane_candidates::Block::Screenshot,
            manager.waiting_since().is_some(),
        );
        if manager.waiting_since().is_none() {
            return Ok(());
        }
        if !scheduler.screens_serve(false) {
            if !manager.waited_too_long(Instant::now()) {
                return Ok(());
            }
            warn!("no frame without cursor came in time; the screenshot takes the screen as it is");
        }

        let snapshot = topology.snapshot();
        let Some(atlas) = AtlasPlan::for_snapshot(&snapshot) else {
            warn!("screenshot capture skipped because the atlas is unavailable");
            let _ = manager.take_live();
            let cover = manager.is_cover();
            if let Some(request_id) = manager.cancel_selection(runtime, None)? {
                let action = if cover {
                    wire::ShellAction::PresentationCover
                } else {
                    wire::ShellAction::ScreenshotDone
                };
                runtime.send_screenshot_action(action, request_id, None)?;
            }
            return Ok(());
        };
        let mut sources = screenshot_composite_sources(scheduler, swapchain.outputs(), &atlas)?;

        if manager.selection_waiting() {
            let cover = manager.is_cover();
            match manager.capture_prepared_frame(renderer, runtime, &mut sources) {
                Ok(Some((request_id, texture_id))) if cover => {
                    info!(
                        request_id,
                        texture_id,
                        "froze the frame on screen for a presentation switch"
                    );
                    runtime.send_screenshot_action(
                        wire::ShellAction::PresentationCover,
                        request_id,
                        Some(texture_id),
                    )?;
                }
                Ok(Some((request_id, texture_id))) => runtime.send_screenshot_action(
                    wire::ShellAction::ScreenshotTextureReady,
                    request_id,
                    Some(texture_id),
                )?,
                Ok(None) => {}
                Err(error) => {
                    warn!(%error, cover, "could not freeze the screenshot selection canvas");
                    if let Some(request_id) = manager.cancel_selection(runtime, None)? {
                        let action = if cover {
                            wire::ShellAction::PresentationCover
                        } else {
                            wire::ShellAction::ScreenshotDone
                        };
                        runtime.send_screenshot_action(action, request_id, None)?;
                    }
                }
            }
        }

        if let Some(request) = manager.take_live() {
            let source_output = atlas
                .outputs
                .first()
                .ok_or("live screenshot atlas has no outputs")?
                .id;
            let modifier =
                screenshot_buffer_modifier(scheduler, swapchain.outputs(), source_output)?;
            match manager.capture_live(renderer, allocator, &atlas, modifier, &mut sources, request)
            {
                // The pixels are copied: feedback the shell shows now is not in them.
                Ok(()) => {
                    runtime.send_shell_action(wire::ShellAction::ScreenshotCaptured, None, None)?
                }
                Err(error) => warn!(%error, "screenshot capture failed"),
            }
        }
        Ok(())
    }

    /// The shell switches presentations and asks for the frame on screen as
    /// its cover. Once the screen shows a cursor-free composed frame
    /// (`capture_waiting_screenshots`), a GPU copy of what was presented is
    /// registered as a texture: nothing is drawn again. Without a frozen frame
    /// (a screenshot holds the buffer, the output is off) the shell hears so at
    /// once.
    pub(super) fn handle_presentation_cover_request(
        &mut self,
        request: Option<std::num::NonZeroU64>,
    ) -> Result<(), Box<dyn Error>> {
        let Self {
            screenshot_manager: manager,
            topology,
            scheduler,
            swapchain,
            scanouts,
            allocator,
            flutter: runtime,
            ..
        } = self;
        let Some(request_id) = request.map(std::num::NonZeroU64::get) else {
            return Ok(());
        };
        // The switch rebuilds the whole scene and the windows redraw at their
        // new sizes. It follows the user's own action (the cover keyboard
        // attached or detached, the tile, a setting) but brings no input event
        // here: hold the CPU and GPU floors as input does, or the new scene's
        // first frames run at the GPU's resting clock (160-342 MHz on the
        // Pad 3: 10 ms of GPU time for a frame that takes 1.5 ms at 1100 MHz).
        crate::cpu_scheduling::note_interaction();
        let begun = (|| -> Result<Option<OutputId>, Box<dyn Error>> {
            let Some(manager) = manager.as_mut() else {
                return Ok(None);
            };
            let snapshot = topology.snapshot();
            let atlas = AtlasPlan::for_snapshot(&snapshot).ok_or("presentation cover has no atlas")?;
            // The switch happens on one screen.
            let [output] = atlas.outputs.as_slice() else {
                return Ok(None);
            };
            let target_output = output.id;
            if scheduler
                .framebuffer_index_for_output(target_output, scanouts)
                .is_none()
            {
                return Ok(None);
            }
            let output_swapchains = swapchain.outputs();
            let modifier = screenshot_buffer_modifier(scheduler, output_swapchains, target_output)?;
            Ok(manager
                .begin_cover(allocator, target_output, atlas, modifier, request_id)?
                .then_some(target_output))
        })();
        match begun {
            Ok(Some(_target_output)) => {
                // The next pass freezes the composed cursor-free frame.
                crate::loop_wake::wake();
            }
            Ok(None) => runtime.send_screenshot_action(
                wire::ShellAction::PresentationCover,
                request_id,
                None,
            )?,
            Err(error) => {
                warn!(%error, request_id, "could not prepare a presentation cover");
                runtime.send_screenshot_action(
                    wire::ShellAction::PresentationCover,
                    request_id,
                    None,
                )?;
            }
        }
        Ok(())
    }

    /// The shell's switch is over: its cover's texture and buffer go.
    pub(super) fn handle_presentation_cover_release(
        &mut self,
        request: Option<std::num::NonZeroU64>,
    ) -> Result<(), Box<dyn Error>> {
        let Self {
            screenshot_manager: manager,
            flutter: runtime,
            ..
        } = self;
        if let (Some(request_id), Some(manager)) = (request, manager.as_mut()) {
            manager.release_cover(runtime, request_id.get())?;
        }
        Ok(())
    }

    pub(super) fn cancel_invalid_screenshot_selection(&mut self) -> Result<(), Box<dyn Error>> {
        let Self {
            screenshot_manager: manager,
            flutter: runtime,
            topology,
            scheduler,
            scanouts,
            events,
            ..
        } = self;
        let invalid = manager.as_ref().is_some_and(|manager| {
            manager.request_id().is_some()
                && (events.secure_session_locked()
                    || manager.topology_epoch() != Some(topology.epoch())
                    || manager.target_output().is_some_and(|output| {
                        scheduler
                            .framebuffer_index_for_output(output, scanouts)
                            .is_none()
                    }))
        });
        if invalid {
            cancel_active_screenshot(
                manager,
                runtime,
                true,
                "screenshot canvas is no longer valid",
            )?;
        }
        Ok(())
    }
}
