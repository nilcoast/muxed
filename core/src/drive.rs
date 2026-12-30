//! Drive mode: attaches a client to a zellij session at phone geometry via streamlocal
//! `AttachClient` + `TerminalResize`, sends `SetMobileRenderPreferences` after the first
//! `Render` (avoiding server coercion at attach time), feeds `Render` ANSI into `libghostty-vt`,
//! and sends structured `Key{KeyWithModifier}` events.

use russh::client::Msg;
use russh::ChannelStream;
use thiserror::Error;
use tracing::debug;

use crate::actions::NavDir;
use crate::discovery::{PaneEntry, TabEntry};
use crate::ipc;
use crate::proto::action::ActionType;
use crate::proto::server_to_client_msg::Message as S2C;
use crate::proto::{
    BareKey, CloseTabByIdAction, CloseTerminalPaneAction, Direction, FocusGuestSessionAction,
    FocusHostSessionAction, FocusTerminalPaneWithIdAction, GoToTabAction, GoToTabByIdAction,
    KeyModifier, MouseEvent, MouseEventAction, MouseEventType, NewPaneAction, NewTabAction,
    PasteAction, Position, RenameTabByIdAction, RenameTerminalPaneAction, ScrollToBottomAction,
    ToggleFocusFullscreenAction, ToggleHostFullscreenAction,
};
use crate::ssh::{SshClient, SshError, StreamTransport};
use crate::term::{GridSnapshot, TermError, TerminalActor};
use crate::wire::{self, WireError};
#[derive(Debug, Error)]
pub enum DriveError {
    #[error("ssh error: {0}")]
    Ssh(#[from] SshError),
    #[error("wire error: {0}")]
    Wire(#[from] WireError),
    #[error("terminal error: {0}")]
    Term(#[from] TermError),
    #[error("server error: {0}")]
    Server(String),
    #[error("server exited client (reason={0})")]
    ServerExit(i32),
}

#[derive(Debug, Clone)]
pub struct DriveOpts {
    pub cols: u16,
    pub rows: u16,
    pub tab_position_to_focus: Option<u32>,
    pub pane_to_focus: Option<(u32, bool)>,
    pub single_pane: bool,
    pub fit: bool,
    /// Native SSH client (`false`) works against every session regardless of `web_sharing`.
    pub is_web_client: bool,
}

impl DriveOpts {
    pub fn new(cols: u16, rows: u16) -> Self {
        Self {
            cols: cols.max(1),
            rows: rows.max(1),
            tab_position_to_focus: None,
            pane_to_focus: None,
            single_pane: true,
            fit: true,
            is_web_client: false,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MouseKind {
    Press,
    Release,
    Motion,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MouseButton {
    Left,
    Middle,
    Right,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionLayoutSnapshot {
    pub tabs: Vec<TabEntry>,
    pub panes: Vec<PaneEntry>,
    pub active_tab_position: u32,
    pub active_pane_id: Option<u32>,
    pub desktop_client_connected: bool,
    pub desktop_size: Option<(u16, u16)>,
    pub single_pane: bool,
    pub fit: bool,
    /// False when built from Zellij `MobileState` (which omits stable `tab_id`s).
    pub tab_ids_authoritative: bool,
}

#[derive(Debug, Clone)]
pub enum DriveEvent {
    Frame {
        snapshot: GridSnapshot,
        raw_ansi_len: usize,
        clipboard_writes: Vec<String>,
    },
    /// Standalone OSC 52 / clipboard write emitted when no visible grid cells changed.
    ClipboardWrite(Vec<String>),
    LayoutChanged(SessionLayoutSnapshot),
    Closed,
}

pub struct DriveSession {
    stream: ChannelStream<Msg>,
    frame_reader: wire::FrameReader,
    transport: StreamTransport,
    term: TerminalActor,
    term_size: (u16, u16),
    last_desktop_size: Option<(u16, u16)>,
    opts: DriveOpts,
    sent_post_attach_prefs: bool,
    has_emitted_frame: bool,
    /// True when remote Zellij supports 0.45+ mobile RPCs (`SetMobileRenderPreferences`, `FocusGuestSession`).
    /// On stock Zellij 0.43/0.44 servers we skip those RPCs so attach & rendering degrade cleanly.
    supports_mobile_extensions: bool,
}
impl DriveSession {
    pub async fn attach(
        ssh: &SshClient,
        sock_dir: Option<&str>,
        session: &str,
        opts: DriveOpts,
    ) -> Result<Self, DriveError> {
        let (sock_path, zj_ver) = tokio::join!(
            ssh.resolve_session_socket_path(sock_dir, session),
            ssh.remote_zellij_version()
        );
        let sock_path = sock_path?;
        let supports_mobile_extensions = zj_ver.is_none_or(|(maj, min, _)| maj > 0 || min >= 45);
        let (mut stream, transport) = ssh.open_unix_socket(&sock_path).await?;

        let attach = ipc::attach_client(
            u32::from(opts.cols),
            u32::from(opts.rows),
            opts.tab_position_to_focus,
            opts.pane_to_focus,
            opts.is_web_client,
        );
        wire::write_msg(&mut stream, &attach).await?;
        debug!(
            %session,
            cols = opts.cols,
            rows = opts.rows,
            ?transport,
            ?zj_ver,
            supports_mobile_extensions,
            "attached drive client"
        );

        let term = TerminalActor::spawn(opts.cols, opts.rows)?;
        let term_size = (opts.cols, opts.rows);
        Ok(Self {
            stream,
            frame_reader: wire::FrameReader::new(),
            transport,
            term,
            term_size,
            last_desktop_size: None,
            opts,
            sent_post_attach_prefs: false,
            has_emitted_frame: false,
            supports_mobile_extensions,
        })
    }
    pub fn transport(&self) -> StreamTransport {
        self.transport
    }

    pub fn set_desktop_size(&mut self, desktop_size: Option<(u16, u16)>) -> Result<(), DriveError> {
        if let Some((dw, dh)) = desktop_size {
            if dw > 0 && dh > 0 {
                self.last_desktop_size = Some((dw, dh));
            }
        }
        self.sync_term_size()
    }

    pub fn size(&self) -> (u16, u16) {
        (self.opts.cols, self.opts.rows)
    }

    fn sync_term_size(&mut self) -> Result<(), DriveError> {
        let target = desired_term_size(
            self.opts.fit,
            (self.opts.cols, self.opts.rows),
            self.last_desktop_size,
        );
        if target != self.term_size {
            self.term.resize(target.0, target.1)?;
            self.term_size = target;
        }
        Ok(())
    }

    pub async fn resize(&mut self, cols: u16, rows: u16) -> Result<(), DriveError> {
        let cols = cols.max(1);
        let rows = rows.max(1);
        self.opts.cols = cols;
        self.opts.rows = rows;
        self.sync_term_size()?;
        if self.opts.fit {
            wire::write_msg(
                &mut self.stream,
                &ipc::terminal_resize(u32::from(cols), u32::from(rows)),
            )
            .await?;
        }
        Ok(())
    }

    pub async fn send_char(&mut self, ch: char, modifiers: &[KeyModifier]) -> Result<(), DriveError> {
        wire::write_msg(&mut self.stream, &ipc::key_char(ch, modifiers)).await?;
        Ok(())
    }

    pub async fn send_bare_key(
        &mut self,
        bare_key: BareKey,
        modifiers: &[KeyModifier],
        raw_bytes: &[u8],
    ) -> Result<(), DriveError> {
        wire::write_msg(&mut self.stream, &ipc::key_bare(bare_key, modifiers, raw_bytes)).await?;
        Ok(())
    }

    pub async fn send_text(&mut self, text: &str) -> Result<(), DriveError> {
        for ch in text.chars() {
            match ch {
                '\r' | '\n' => {
                    self.send_bare_key(BareKey::Enter, &[], b"\r").await?;
                }
                '\t' => {
                    self.send_bare_key(BareKey::Tab, &[], b"\t").await?;
                }
                '\x1b' => {
                    self.send_bare_key(BareKey::Esc, &[], b"\x1b").await?;
                }
                '\x7f' => {
                    self.send_bare_key(BareKey::Backspace, &[], b"\x7f").await?;
                }
                c => {
                    self.send_char(c, &[]).await?;
                }
            }
        }
        Ok(())
    }
    /// Paste text into the active pane.
    ///
    /// Single-line pastes use `Action::WriteChars` so shells, readline, and TUIs that do NOT
    /// enable DECSET 2004 bracketed paste echo cleanly without stray `200~`/`201~` escapes.
    /// Multi-line pastes use `Action::Paste` (bracketed paste) so embedded newlines don't
    /// prematurely execute each line as a separate command.
    pub async fn paste_text(&mut self, text: &str) -> Result<(), DriveError> {
        if text.is_empty() {
            return Ok(());
        }
        if text.contains('\n') || text.contains('\r') {
            self.send_attached_action(ActionType::Paste(PasteAction {
                chars: text.to_owned(),
                pane_id: None,
            }))
            .await
        } else {
            self.send_attached_action(ActionType::WriteChars(crate::proto::WriteCharsAction {
                chars: text.to_owned(),
            }))
            .await
        }
    }

    pub async fn send_attached_action(&mut self, action: ActionType) -> Result<(), DriveError> {
        wire::write_msg(&mut self.stream, &ipc::attached_action(action)).await?;
        Ok(())
    }

    pub async fn set_view_prefs(&mut self, single_pane: bool, fit: bool) -> Result<(), DriveError> {
        let single_changed = self.opts.single_pane != single_pane;
        self.opts.single_pane = single_pane;
        self.opts.fit = fit;
        self.sync_term_size()?;
        if fit {
            wire::write_msg(
                &mut self.stream,
                &ipc::terminal_resize(u32::from(self.opts.cols), u32::from(self.opts.rows)),
            )
            .await?;
        }
        if self.supports_mobile_extensions {
            wire::write_msg(
                &mut self.stream,
                &ipc::set_mobile_render_preferences(single_pane, fit),
            )
            .await?;
        } else if single_changed {
            // Graceful fallback on stock Zellij < 0.45: toggle native pane fullscreen.
            self.send_attached_action(ActionType::ToggleFocusFullscreen(
                ToggleFocusFullscreenAction {},
            ))
            .await?;
        }
        Ok(())
    }
    pub fn set_tab_position_hint(&mut self, tab_position: Option<u32>) {
        self.opts.tab_position_to_focus = tab_position;
    }

    pub async fn focus_pane(&mut self, pane_id: u32) -> Result<(), DriveError> {
        self.opts.pane_to_focus = Some((pane_id, false));
        self.send_attached_action(ActionType::FocusTerminalPaneWithId(
            FocusTerminalPaneWithIdAction {
                pane_id,
                should_float_if_hidden: true,
                should_be_in_place_if_hidden: false,
            },
        ))
        .await?;
        // Zellij's `FocusPaneWithId` does not call `report_key_passthrough_state` when switching
        // panes on the same tab, and new mobile clients start behind a guest modal on nested
        // sessions. `FocusGuestSession` is an exact no-op for non-guest panes and immediately
        // dismisses the guest modal + activates key passthrough if the focused pane is a live
        if self.supports_mobile_extensions {
            self.send_attached_action(ActionType::FocusGuestSession(FocusGuestSessionAction {}))
                .await?;
        }
        if self.opts.fit {
            wire::write_msg(
                &mut self.stream,
                &ipc::terminal_resize(u32::from(self.opts.cols), u32::from(self.opts.rows)),
            )
            .await?;
        }
        if self.opts.single_pane && self.supports_mobile_extensions {
            wire::write_msg(
                &mut self.stream,
                &ipc::set_mobile_render_preferences(self.opts.single_pane, self.opts.fit),
            )
            .await?;
        }
        Ok(())
    }

    /// Focus a tab. Uses `GoToTabById` only when `tab_id` is `Some(id)` (authoritative from
    /// `list-tabs --json`); otherwise uses 1-based display index `GoToTab(tab_position + 1)` so
    /// synthetic `MobileState` positions never collide with monotonic Zellij `tab_id`s.
    pub async fn focus_tab(
        &mut self,
        tab_position: u32,
        tab_id: Option<u32>,
    ) -> Result<(), DriveError> {
        self.opts.tab_position_to_focus = Some(tab_position);
        self.opts.pane_to_focus = None;
        if let Some(id) = tab_id {
            self.send_attached_action(ActionType::GoToTabById(GoToTabByIdAction {
                id: u64::from(id),
            }))
            .await?;
        } else {
            self.send_attached_action(ActionType::GoToTab(GoToTabAction {
                index: tab_position.saturating_add(1),
            }))
            .await?;
        }
        if self.supports_mobile_extensions {
            self.send_attached_action(ActionType::FocusGuestSession(FocusGuestSessionAction {}))
                .await?;
        }
        if self.opts.fit {
            wire::write_msg(
                &mut self.stream,
                &ipc::terminal_resize(u32::from(self.opts.cols), u32::from(self.opts.rows)),
            )
            .await?;
        }
        if self.opts.single_pane && self.supports_mobile_extensions {
            wire::write_msg(
                &mut self.stream,
                &ipc::set_mobile_render_preferences(self.opts.single_pane, self.opts.fit),
            )
            .await?;
        }
        Ok(())
    }

    /// Descend into a nested Zellij guest session inside the currently focused pane
    /// (dismisses guest modal / enables server key passthrough).
    pub async fn focus_guest_session(&mut self) -> Result<(), DriveError> {
        self.send_attached_action(ActionType::FocusGuestSession(FocusGuestSessionAction {}))
            .await
    }

    /// Ascend out of a nested Zellij guest session back to the host session.
    pub async fn focus_host_session(&mut self) -> Result<(), DriveError> {
        self.send_attached_action(ActionType::FocusHostSession(FocusHostSessionAction {}))
            .await
    }

    /// Toggle host fullscreen for a nested guest session.
    pub async fn toggle_host_fullscreen(&mut self) -> Result<(), DriveError> {
        self.send_attached_action(ActionType::ToggleHostFullscreen(
            ToggleHostFullscreenAction {},
        ))
        .await
    }
    /// Send a structured terminal mouse event at 0-based `(col, row)` viewport cell coordinates.
    /// `mod_mask`: bit 0 = Ctrl (1), bit 1 = Alt (2), bit 2 = Shift (4).
    pub async fn send_mouse_event(
        &mut self,
        kind: MouseKind,
        button: MouseButton,
        col: u16,
        row: u16,
        mod_mask: u8,
    ) -> Result<(), DriveError> {
        let event_type = match kind {
            MouseKind::Press => MouseEventType::Press as i32,
            MouseKind::Release => MouseEventType::Release as i32,
            MouseKind::Motion => MouseEventType::Motion as i32,
        };
        let pos = Position {
            line: i32::from(row),
            column: u64::from(col),
        };
        self.send_attached_action(ActionType::MouseEvent(MouseEventAction {
            event: Some(MouseEvent {
                event_type,
                left: button == MouseButton::Left,
                right: button == MouseButton::Right,
                middle: button == MouseButton::Middle,
                wheel_up: false,
                wheel_down: false,
                shift: (mod_mask & 4) != 0,
                alt: (mod_mask & 2) != 0,
                ctrl: (mod_mask & 1) != 0,
                position: Some(pos),
                wheel_left: false,
                wheel_right: false,
            }),
        }))
        .await
    }

    /// Scroll the pane at optional 0-based `(col, row)` viewport coordinates (defaulting to
    /// viewport center) by `lines` (> 0 = scroll up into scrollback, < 0 = scroll down toward live).
    ///
    /// Emits Zellij `MouseEvent` wheel ticks at `(col, row)` so split panes scroll the pane under
    /// the touch instead of always hitting the pane at `(cols / 2, rows / 2)`, while routing cleanly
    /// to mouse-aware TUIs, alt-screen apps, and normal scrollback buffers.
    pub async fn scroll_lines(
        &mut self,
        lines: i32,
        col: Option<u16>,
        row: Option<u16>,
    ) -> Result<(), DriveError> {
        if lines == 0 {
            return Ok(());
        }
        let wheel_up = lines > 0;
        // Each Zellij MouseEvent wheel tick scrolls 3 lines.
        let ticks = ((lines.unsigned_abs() as usize).div_ceil(3)).clamp(1, 20);
        let pos = scroll_wheel_position(self.opts.cols, self.opts.rows, col, row);
        for _ in 0..ticks {
            self.send_attached_action(ActionType::MouseEvent(MouseEventAction {
                event: Some(MouseEvent {
                    event_type: MouseEventType::Press as i32,
                    left: false,
                    right: false,
                    middle: false,
                    wheel_up,
                    wheel_down: !wheel_up,
                    shift: false,
                    alt: false,
                    ctrl: false,
                    position: Some(pos),
                    wheel_left: false,
                    wheel_right: false,
                }),
            }))
            .await?;
        }
        Ok(())
    }

    /// Snap the active pane back to live bottom of scrollback.
    pub async fn scroll_to_bottom(&mut self) -> Result<(), DriveError> {
        self.send_attached_action(ActionType::ScrollToBottom(ScrollToBottomAction {}))
            .await
    }


    pub async fn new_pane(
        &mut self,
        direction: Option<NavDir>,
        name: Option<String>,
    ) -> Result<(), DriveError> {
        self.send_attached_action(ActionType::NewPane(NewPaneAction {
            direction: direction.map(|d| Direction::from(d) as i32),
            pane_name: name,
            start_suppressed: false,
            near_current_pane: false,
        }))
        .await
    }

    pub async fn close_pane(&mut self, pane_id: u32) -> Result<(), DriveError> {
        self.send_attached_action(ActionType::CloseTerminalPane(CloseTerminalPaneAction {
            pane_id,
        }))
        .await
    }

    pub async fn rename_pane(&mut self, pane_id: u32, name: String) -> Result<(), DriveError> {
        self.send_attached_action(ActionType::RenameTerminalPane(RenameTerminalPaneAction {
            pane_id,
            name: name.as_bytes().iter().map(|&b| u32::from(b)).collect(),
        }))
        .await
    }

    pub async fn new_tab(&mut self, name: Option<String>, cwd: Option<String>) -> Result<(), DriveError> {
        self.send_attached_action(ActionType::NewTab(NewTabAction {
            tiled_layout: None,
            floating_layouts: Vec::new(),
            swap_tiled_layouts: Vec::new(),
            swap_floating_layouts: Vec::new(),
            tab_name: name,
            should_change_focus_to_new_tab: true,
            cwd,
            initial_panes: Vec::new(),
            first_pane_unblock_condition: None,
        }))
        .await
    }

    pub async fn close_tab(&mut self, tab_id: u32) -> Result<(), DriveError> {
        self.send_attached_action(ActionType::CloseTabById(CloseTabByIdAction {
            id: u64::from(tab_id),
        }))
        .await
    }

    pub async fn rename_tab(&mut self, tab_id: u32, name: String) -> Result<(), DriveError> {
        self.send_attached_action(ActionType::RenameTabById(RenameTabByIdAction {
            id: u64::from(tab_id),
            name,
        }))
        .await
    }

    /// Wait for the next rendered frame snapshot or layout update from zellij.
    pub async fn next_event(&mut self) -> Result<DriveEvent, DriveError> {
        loop {
            let Some(msg) = self.frame_reader.read_msg(&mut self.stream).await? else {
                return Ok(DriveEvent::Closed);
            };
            match msg.message {
                Some(S2C::Render(render)) => {
                    let raw_len = render.content.len();
                    if !self.sent_post_attach_prefs {
                        self.sent_post_attach_prefs = true;
                        wire::write_msg(
                            &mut self.stream,
                            &ipc::terminal_resize(
                                u32::from(self.opts.cols),
                                u32::from(self.opts.rows),
                            ),
                        )
                        .await?;
                        if let Some((pane_id, false)) = self.opts.pane_to_focus {
                            wire::write_msg(
                                &mut self.stream,
                                &ipc::attached_action(ActionType::FocusTerminalPaneWithId(
                                    FocusTerminalPaneWithIdAction {
                                        pane_id,
                                        should_float_if_hidden: true,
                                        should_be_in_place_if_hidden: false,
                                    },
                                )),
                            )
                            .await?;
                        }
                        if self.supports_mobile_extensions {
                            wire::write_msg(
                                &mut self.stream,
                                &ipc::attached_action(ActionType::FocusGuestSession(
                                    FocusGuestSessionAction {},
                                )),
                            )
                            .await?;
                            wire::write_msg(
                                &mut self.stream,
                                &ipc::set_mobile_render_preferences(
                                    self.opts.single_pane,
                                    self.opts.fit,
                                ),
                            )
                            .await?;
                        }
                    }
                    let force = !self.has_emitted_frame;
                    let (snapshot, clipboard_writes) = self
                        .term
                        .feed_vt_and_snapshot(render.content.into_bytes(), force)?;
                    if let Some(snapshot) = snapshot {
                        self.has_emitted_frame = true;
                        return Ok(DriveEvent::Frame {
                            snapshot,
                            raw_ansi_len: raw_len,
                            clipboard_writes,
                        });
                    }
                    if !clipboard_writes.is_empty() {
                        return Ok(DriveEvent::ClipboardWrite(clipboard_writes));
                    }
                }
                Some(S2C::MobileState(state)) => {
                    let active_tab_position = state
                        .active_pane
                        .as_ref()
                        .map(|a| a.tab_position)
                        .or_else(|| state.tabs.iter().find(|t| t.active).map(|t| t.position))
                        .unwrap_or(0);
                    let active_pane_id = state
                        .active_pane
                        .as_ref()
                        .filter(|a| !a.is_plugin)
                        .map(|a| a.pane_id);
                    let terminal_panes: Vec<_> =
                        state.panes.into_iter().filter(|p| !p.is_plugin).collect();
                    let tabs: Vec<TabEntry> = state
                        .tabs
                        .into_iter()
                        .map(|t| {
                            let tiled_panes = terminal_panes
                                .iter()
                                .filter(|p| p.tab_position == t.position && !p.is_floating)
                                .count() as u32;
                            let floating_panes = terminal_panes
                                .iter()
                                .filter(|p| p.tab_position == t.position && p.is_floating)
                                .count() as u32;
                            TabEntry {
                                // Placeholder until merged with authoritative `list-tabs --json` IDs.
                                tab_id: t.position,
                                position: t.position,
                                name: t.name,
                                active: t.position == active_tab_position,
                                viewport_cols: self.opts.cols,
                                viewport_rows: self.opts.rows,
                                display_cols: self.opts.cols,
                                display_rows: self.opts.rows,
                                tiled_panes,
                                floating_panes,
                                other_focused_clients: if state.desktop_client_connected {
                                    vec![1]
                                } else {
                                    Vec::new()
                                },
                                has_bell: false,
                            }
                        })
                        .collect();
                    let panes: Vec<PaneEntry> = terminal_panes
                        .into_iter()
                        .map(|p| PaneEntry {
                            id: p.pane_id,
                            tab_id: p.tab_position,
                            tab_position: p.tab_position,
                            tab_name: tabs
                                .iter()
                                .find(|t| t.position == p.tab_position)
                                .map(|t| t.name.clone())
                                .unwrap_or_default(),
                            title: p.title,
                            command: String::new(),
                            cwd: String::new(),
                            x: 0,
                            y: 0,
                            cols: self.opts.cols,
                            rows: self.opts.rows,
                            content_cols: self.opts.cols,
                            content_rows: self.opts.rows,
                            focused: active_pane_id == Some(p.pane_id),
                            floating: p.is_floating,
                            fullscreen: state
                                .render_prefs
                                .as_ref()
                                .is_some_and(|rp| rp.active_pane_is_fullscreen),
                            exited: false,
                            exit_status: None,
                            suppressed: false,
                            cursor: None,
                        })
                        .collect();
                    let (single_pane, fit) = state
                        .render_prefs
                        .as_ref()
                        .map(|rp| (rp.single_pane, rp.fit))
                        .unwrap_or((self.opts.single_pane, self.opts.fit));
                    let desktop_size = state
                        .desktop_size
                        .as_ref()
                        .map(|s| (s.cols as u16, s.rows as u16));
                    self.opts.single_pane = single_pane;
                    self.opts.fit = fit;
                    if let Some((dw, dh)) = desktop_size {
                        if dw > 0 && dh > 0 {
                            self.last_desktop_size = Some((dw, dh));
                        }
                    }
                    self.sync_term_size()?;
                    return Ok(DriveEvent::LayoutChanged(SessionLayoutSnapshot {
                        tabs,
                        panes,
                        active_tab_position,
                        active_pane_id,
                        desktop_client_connected: state.desktop_client_connected,
                        desktop_size,
                        single_pane,
                        fit,
                        tab_ids_authoritative: false,
                    }));
                }
                Some(S2C::LogError(err)) => {
                    let msg = err.lines.join("\n");
                    // Zellij's `route_action` sends `LogError` for non-fatal action replies such as
                    // `"Pane Terminal(N) is already focused"` or `"Pane ... not found"`. Treating
                    // those as fatal stream errors tears down the connection and causes reconnect flapping!
                    if is_non_fatal_action_log_error(&msg) {
                        debug!(error = %msg, "ignoring non-fatal zellij action LogError");
                        continue;
                    }
                    return Err(DriveError::Server(msg));
                }
                Some(S2C::Exit(e)) => {
                    return Err(DriveError::ServerExit(e.exit_reason));
                }
                _ => {}
            }
        }
    }
}

fn desired_term_size(
    fit: bool,
    phone_size: (u16, u16),
    desktop_size: Option<(u16, u16)>,
) -> (u16, u16) {
    if !fit {
        if let Some((dw, dh)) = desktop_size {
            if dw > 0 && dh > 0 {
                return (dw, dh);
            }
        }
    }
    (phone_size.0.max(1), phone_size.1.max(1))
}

fn scroll_wheel_position(cols: u16, rows: u16, col: Option<u16>, row: Option<u16>) -> Position {
    Position {
        line: i32::from(row.unwrap_or(rows / 2)),
        column: u64::from(col.unwrap_or(cols / 2)),
    }
}

/// Distinguish non-fatal action completion diagnostics (which `zellij-server` emits as `LogError`
/// over the attached client's stream) from fatal session/attach rejections.
fn is_non_fatal_action_log_error(msg: &str) -> bool {
    let lower = msg.to_ascii_lowercase();
    lower.contains("already focused")
        || (lower.contains("pane with id") && lower.contains("not found"))
        || lower.contains("could not find pane")
        || (lower.contains("tab with id") && lower.contains("not found"))
        || lower.contains("failed to find tab")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn desired_term_size_tracks_desktop_geometry_when_fit_is_disabled() {
        assert_eq!(desired_term_size(true, (48, 20), Some((160, 50))), (48, 20));
        assert_eq!(desired_term_size(false, (48, 20), Some((160, 50))), (160, 50));
        assert_eq!(desired_term_size(false, (48, 20), None), (48, 20));
    }

    #[test]
    fn scroll_wheel_position_uses_explicit_cell_or_viewport_center() {
        assert_eq!(
            scroll_wheel_position(80, 24, Some(5), Some(3)),
            Position { line: 3, column: 5 }
        );
        assert_eq!(
            scroll_wheel_position(80, 24, None, None),
            Position {
                line: 12,
                column: 40
            }
        );
    }

    #[test]
    fn already_focused_log_error_is_non_fatal() {
        assert!(is_non_fatal_action_log_error(
            "Pane Terminal(179) is already focused"
        ));
        assert!(is_non_fatal_action_log_error(
            "Pane with id Terminal(99) not found"
        ));
        assert!(!is_non_fatal_action_log_error(
            "This session does not allow web connections."
        ));
    }
}
