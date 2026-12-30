//! Connection resilience state machine (`Connecting -> Live -> Stale -> Reconnecting -> Live`),
//! keepalive probing, exponential backoff, external wake triggers (network path change /
//! foreground resume), and latency instrumentation.

use std::sync::Arc;
use std::time::{Duration, Instant};

use tokio::sync::{mpsc, Mutex as AsyncMutex};
use tracing::{info, warn};
use crate::actions::NavDir;
use crate::discovery::{self, MuxKind};
use crate::drive::{
    DriveError, DriveEvent, DriveOpts, DriveSession, MouseButton, MouseKind, SessionLayoutSnapshot,
};
use crate::proto::{BareKey, KeyModifier};
use crate::ssh::{ConnectOpts, SshClient};
use crate::term::GridSnapshot;
use crate::tmux::TmuxDriveSession;
use crate::watch::{WatchError, WatchEvent, WatchSession};
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LinkState {
    Connecting,
    Live,
    Stale,
    Reconnecting,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TransitionReason {
    InitialConnect,
    FirstFrame,
    KeepaliveTimeout,
    StreamClosed,
    WireError,
    NetworkPathChanged,
    ForegroundResume,
    Reconnected,
    BackoffRetry,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StateTransition {
    pub from: LinkState,
    pub to: LinkState,
    pub reason: TransitionReason,
    /// Milliseconds elapsed in `from` state or for the completed connect/reconnect operation.
    pub elapsed_ms: u64,
}

/// Pure state machine tracking connection health and backoff progression.
#[derive(Debug, Clone)]
pub struct LinkStateMachine {
    state: LinkState,
    entered_at: Instant,
    attempt: u32,
    policy: ResiliencePolicy,
    disconnect_started_at: Option<Instant>,
}

#[derive(Debug, Clone)]
pub struct ResiliencePolicy {
    pub keepalive_interval: Duration,
    pub keepalive_timeout: Duration,
    pub initial_backoff: Duration,
    pub max_backoff: Duration,
    /// Optional cap on consecutive reconnect attempts (`None` = retry forever).
    pub max_attempts: Option<u32>,
}

impl Default for ResiliencePolicy {
    fn default() -> Self {
        Self {
            keepalive_interval: Duration::from_secs(12),
            keepalive_timeout: Duration::from_secs(6),
            initial_backoff: Duration::from_millis(200),
            max_backoff: Duration::from_secs(5),
            max_attempts: None,
        }
    }
}

impl LinkStateMachine {
    pub fn new(policy: ResiliencePolicy) -> Self {
        Self {
            state: LinkState::Connecting,
            entered_at: Instant::now(),
            attempt: 0,
            policy,
            disconnect_started_at: Some(Instant::now()),
        }
    }

    pub fn state(&self) -> LinkState {
        self.state
    }

    pub fn attempt(&self) -> u32 {
        self.attempt
    }

    pub fn policy(&self) -> &ResiliencePolicy {
        &self.policy
    }

    pub fn mark_live(&mut self, reason: TransitionReason) -> Option<StateTransition> {
        let now = Instant::now();
        let elapsed_ms = self
            .disconnect_started_at
            .take()
            .map(|t| now.saturating_duration_since(t).as_millis() as u64)
            .unwrap_or_else(|| now.saturating_duration_since(self.entered_at).as_millis() as u64);
        self.attempt = 0;
        self.transition(LinkState::Live, reason, elapsed_ms, now)
    }

    pub fn mark_stale(&mut self, reason: TransitionReason) -> Option<StateTransition> {
        let now = Instant::now();
        if self.disconnect_started_at.is_none() {
            self.disconnect_started_at = Some(now);
        }
        let elapsed_ms = now.saturating_duration_since(self.entered_at).as_millis() as u64;
        self.transition(LinkState::Stale, reason, elapsed_ms, now)
    }

    pub fn begin_reconnect(&mut self, reason: TransitionReason) -> Option<StateTransition> {
        let now = Instant::now();
        if self.disconnect_started_at.is_none() {
            self.disconnect_started_at = Some(now);
        }
        let elapsed_ms = now.saturating_duration_since(self.entered_at).as_millis() as u64;
        self.transition(LinkState::Reconnecting, reason, elapsed_ms, now)
    }

    /// Compute next reconnect backoff delay and increment attempt counter.
    /// Returns `None` if `max_attempts` has been exceeded.
    pub fn next_backoff(&mut self) -> Option<Duration> {
        if let Some(max) = self.policy.max_attempts {
            if self.attempt >= max {
                return None;
            }
        }
        let shift = self.attempt.min(16);
        let mult = 1u32.checked_shl(shift).unwrap_or(u32::MAX);
        let delay = self
            .policy
            .initial_backoff
            .saturating_mul(mult)
            .min(self.policy.max_backoff);
        self.attempt = self.attempt.saturating_add(1);
        Some(delay)
    }

    fn transition(
        &mut self,
        to: LinkState,
        reason: TransitionReason,
        elapsed_ms: u64,
        now: Instant,
    ) -> Option<StateTransition> {
        if self.state == to {
            return None;
        }
        let from = self.state;
        self.state = to;
        self.entered_at = now;
        info!(?from, ?to, ?reason, elapsed_ms, "link state transition");
        Some(StateTransition {
            from,
            to,
            reason,
            elapsed_ms,
        })
    }
}

/// Shared per-host SSH pool slot (`HostClient` and `ResilientDrive` share the same `Arc<SshClient>`).
pub type SharedSshPool = Arc<AsyncMutex<Option<Arc<SshClient>>>>;

/// External trigger from platform lifecycle hooks (`NWPathMonitor`, `scenePhase`, manual retry).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WakeSignal {
    NetworkPathChanged { resolved_host: Option<String> },
    ForegroundResume { resolved_host: Option<String> },
    ForceReconnect { resolved_host: Option<String> },
}

#[derive(Debug, Clone)]
pub enum ResilientWatchEvent {
    State(StateTransition),
    Frame {
        pane_id: u32,
        is_initial: bool,
        snapshot: GridSnapshot,
        /// `Some(ms)` on the first frame after an initial connect or reconnect.
        first_frame_ms: Option<u64>,
    },
    PaneClosed {
        pane_id: u32,
    },
    Error(String),
}

pub struct ResilientWatch {
    connect_opts: ConnectOpts,
    sock_dir: Option<String>,
    session: String,
    pane_id: u32,
    ansi: bool,
    scrollback: Option<u32>,
    geometry: Option<(u16, u16)>,
    sm: LinkStateMachine,
    ssh: Option<Arc<SshClient>>,
    shared_pool: Option<SharedSshPool>,
    watch: Option<WatchSession>,
    wake_rx: mpsc::UnboundedReceiver<WakeSignal>,
    wake_tx: mpsc::UnboundedSender<WakeSignal>,
    pending_events: std::collections::VecDeque<ResilientWatchEvent>,
    connecting_since: Option<Instant>,
    awaiting_initial_frame: bool,
    has_been_live: bool,
}

impl ResilientWatch {
    pub fn new(
        connect_opts: ConnectOpts,
        sock_dir: Option<String>,
        session: impl Into<String>,
        pane_id: u32,
        ansi: bool,
        scrollback: Option<u32>,
        policy: ResiliencePolicy,
    ) -> Self {
        let (wake_tx, wake_rx) = mpsc::unbounded_channel();
        Self {
            connect_opts,
            sock_dir,
            session: session.into(),
            pane_id,
            ansi,
            scrollback,
            geometry: None,
            sm: LinkStateMachine::new(policy),
            ssh: None,
            shared_pool: None,
            watch: None,
            wake_rx,
            wake_tx,
            pending_events: std::collections::VecDeque::new(),
            connecting_since: Some(Instant::now()),
            awaiting_initial_frame: true,
            has_been_live: false,
        }
    }

    pub fn with_shared_pool(mut self, pool: SharedSshPool) -> Self {
        self.shared_pool = Some(pool);
        self
    }

    pub fn wake_handle(&self) -> mpsc::UnboundedSender<WakeSignal> {
        self.wake_tx.clone()
    }

    pub fn state(&self) -> LinkState {
        self.sm.state()
    }

    /// Drive the watch stream forward, transparently handling keepalives, stale detection,
    /// reconnects, and full-snapshot resubscription.
    pub async fn next_event(&mut self) -> Option<ResilientWatchEvent> {
        loop {
            if let Some(ev) = self.pending_events.pop_front() {
                return Some(ev);
            }

            if self.watch.is_none() {
                if !self.connect_or_backoff().await {
                    return None;
                }
                continue;
            }

            let keepalive_interval = self.sm.policy().keepalive_interval;
            let keepalive_timeout = self.sm.policy().keepalive_timeout;

            enum Step {
                Watch(Result<WatchEvent, WatchError>),
                Wake(Option<WakeSignal>),
                KeepaliveTick,
            }

            let step = {
                let watch = self.watch.as_mut().expect("checked is_some");
                tokio::select! {
                    res = watch.next_event() => Step::Watch(res),
                    sig = self.wake_rx.recv() => Step::Wake(sig),
                    () = tokio::time::sleep(keepalive_interval) => Step::KeepaliveTick,
                }
            };

            match step {
                Step::Watch(Ok(WatchEvent::Frame {
                    pane_id,
                    is_initial,
                    snapshot,
                })) => {
                    self.geometry = Some((snapshot.cols, snapshot.rows));
                    let first_frame_ms = if self.awaiting_initial_frame {
                        self.awaiting_initial_frame = false;
                        let ms = self
                            .connecting_since
                            .take()
                            .map(|t| t.elapsed().as_millis() as u64)
                            .unwrap_or(0);
                        let reason = if self.has_been_live {
                            TransitionReason::Reconnected
                        } else {
                            TransitionReason::FirstFrame
                        };
                        self.has_been_live = true;
                        info!(
                            session = %self.session,
                            pane_id,
                            is_initial,
                            first_frame_ms = ms,
                            "watch frame live"
                        );
                        if let Some(tr) = self.sm.mark_live(reason) {
                            self.pending_events.push_back(ResilientWatchEvent::State(tr));
                        }
                        Some(ms)
                    } else {
                        None
                    };
                    self.pending_events.push_back(ResilientWatchEvent::Frame {
                        pane_id,
                        is_initial,
                        snapshot,
                        first_frame_ms,
                    });
                }
                Step::Watch(Ok(WatchEvent::PaneClosed { pane_id })) => {
                    return Some(ResilientWatchEvent::PaneClosed { pane_id });
                }
                Step::Watch(Ok(WatchEvent::Closed)) => {
                    self.trigger_stale(TransitionReason::StreamClosed);
                }
                Step::Watch(Err(err)) => {
                    warn!(session = %self.session, pane_id = self.pane_id, error = %err, "watch stream error");
                    self.pending_events
                        .push_back(ResilientWatchEvent::Error(err.to_string()));
                    self.trigger_stale(TransitionReason::WireError);
                }
                Step::Wake(Some(WakeSignal::NetworkPathChanged { resolved_host })) => {
                    self.apply_resolved_host(resolved_host);
                    self.trigger_stale(TransitionReason::NetworkPathChanged);
                }
                Step::Wake(Some(WakeSignal::ForegroundResume { resolved_host })) => {
                    let host_changed = self.apply_resolved_host(resolved_host);
                    if host_changed {
                        self.trigger_stale(TransitionReason::ForegroundResume);
                    } else {
                        let alive = match &self.ssh {
                            Some(ssh) if !ssh.is_closed() => ssh.ping(keepalive_timeout).await.is_ok(),
                            _ => false,
                        };
                        if !alive {
                            self.trigger_stale(TransitionReason::ForegroundResume);
                        }
                    }
                }
                Step::Wake(Some(WakeSignal::ForceReconnect { resolved_host })) => {
                    self.apply_resolved_host(resolved_host);
                    self.trigger_stale(TransitionReason::NetworkPathChanged);
                }
                Step::Wake(None) => {}
                Step::KeepaliveTick => {
                    let alive = match &self.ssh {
                        Some(ssh) if !ssh.is_closed() => ssh.ping(keepalive_timeout).await.is_ok(),
                        _ => false,
                    };
                    if !alive {
                        warn!(session = %self.session, pane_id = self.pane_id, "watch keepalive missed");
                        self.trigger_stale(TransitionReason::KeepaliveTimeout);
                    }
                }
            }
        }
    }

    fn apply_resolved_host(&mut self, resolved_host: Option<String>) -> bool {
        if let Some(new_host) = resolved_host {
            if !new_host.is_empty() && new_host != self.connect_opts.host {
                info!(old = %self.connect_opts.host, new = %new_host, "roaming watch host updated");
                self.connect_opts.host = new_host;
                return true;
            }
        }
        false
    }

    fn trigger_stale(&mut self, reason: TransitionReason) {
        self.watch = None;
        if let Some(stale) = self.ssh.take() {
            if let Some(pool) = &self.shared_pool {
                if let Ok(mut guard) = pool.try_lock() {
                    if guard.as_ref().is_some_and(|c| Arc::ptr_eq(c, &stale)) {
                        *guard = None;
                    }
                }
            }
        }
        self.awaiting_initial_frame = true;
        self.connecting_since = Some(Instant::now());
        if let Some(tr) = self.sm.mark_stale(reason) {
            self.pending_events.push_back(ResilientWatchEvent::State(tr));
        }
        if let Some(tr) = self.sm.begin_reconnect(reason) {
            self.pending_events.push_back(ResilientWatchEvent::State(tr));
        }
    }

    async fn connect_or_backoff(&mut self) -> bool {
        if self.sm.attempt() > 0 {
            let Some(delay) = self.sm.next_backoff() else {
                return false;
            };
            tokio::select! {
                () = tokio::time::sleep(delay) => {}
                sig = self.wake_rx.recv() => {
                    if let Some(
                        WakeSignal::NetworkPathChanged { resolved_host }
                        | WakeSignal::ForegroundResume { resolved_host }
                        | WakeSignal::ForceReconnect { resolved_host }
                    ) = sig
                    {
                        self.apply_resolved_host(resolved_host);
                    }
                }
            }
        } else {
            // Count the initial attempt for reconnect cycles so failures back off.
            if self.sm.state() == LinkState::Reconnecting && self.sm.next_backoff().is_none() {
                return false;
            }
        }

        let started = Instant::now();
        if self.connecting_since.is_none() {
            self.connecting_since = Some(started);
        }

        let mut used_pooled = false;
        let pooled = if let Some(pool) = &self.shared_pool {
            let guard = pool.lock().await;
            guard.as_ref().filter(|c| !c.is_closed()).cloned()
        } else {
            None
        };

        let ssh_res = match pooled {
            Some(existing) => {
                used_pooled = true;
                Ok(existing)
            }
            None => SshClient::connect(self.connect_opts.clone())
                .await
                .map(Arc::new),
        };
        match ssh_res {
            Ok(ssh) => {
                if let Some(pool) = &self.shared_pool {
                    let mut guard = pool.lock().await;
                    *guard = Some(Arc::clone(&ssh));
                }
                let connect_ms = started.elapsed().as_millis() as u64;
                info!(
                    host = %self.connect_opts.host,
                    session = %self.session,
                    connect_ms,
                    "ssh connected for watch"
                );
                match WatchSession::open(
                    &ssh,
                    self.sock_dir.as_deref(),
                    &self.session,
                    self.pane_id,
                    self.geometry,
                    self.ansi,
                    self.scrollback,
                )
                .await
                {
                    Ok(watch) => {
                        self.geometry = Some(watch.size());
                        self.ssh = Some(ssh);
                        self.watch = Some(watch);
                        self.awaiting_initial_frame = true;
                        true
                    }
                    Err(err) => {
                        if used_pooled {
                            if let Some(pool) = &self.shared_pool {
                                let mut guard = pool.lock().await;
                                if guard.as_ref().is_some_and(|c| Arc::ptr_eq(c, &ssh)) {
                                    *guard = None;
                                }
                            }
                        }
                        warn!(session = %self.session, pane_id = self.pane_id, error = %err, "watch open failed");
                        self.pending_events
                            .push_back(ResilientWatchEvent::Error(err.to_string()));
                        if self.sm.state() == LinkState::Connecting {
                            if let Some(tr) = self.sm.begin_reconnect(TransitionReason::BackoffRetry) {
                                self.pending_events.push_back(ResilientWatchEvent::State(tr));
                            }
                        }
                        if self.sm.attempt() == 0 {
                            let _ = self.sm.next_backoff();
                        }
                        true
                    }
                }
            }
            Err(err) => {
                warn!(host = %self.connect_opts.host, error = %err, "ssh connect failed");
                self.pending_events
                    .push_back(ResilientWatchEvent::Error(err.to_string()));
                if self.sm.state() == LinkState::Connecting {
                    if let Some(tr) = self.sm.begin_reconnect(TransitionReason::BackoffRetry) {
                        self.pending_events.push_back(ResilientWatchEvent::State(tr));
                    }
                }
                if self.sm.attempt() == 0 {
                    let _ = self.sm.next_backoff();
                }
                true
            }
        }
    }
}

#[derive(Debug, Clone)]
pub enum ResilientDriveEvent {
    State(StateTransition),
    Frame {
        snapshot: GridSnapshot,
        raw_ansi_len: usize,
        clipboard_writes: Vec<String>,
        first_frame_ms: Option<u64>,
        key_to_render_ms: Option<u64>,
    },
    ClipboardWrite(Vec<String>),
    LayoutChanged(SessionLayoutSnapshot),
    Error(String),
}

enum BackendSession {
    Zellij(DriveSession),
    Tmux(TmuxDriveSession),
}

impl BackendSession {
    async fn next_event(&mut self) -> Result<DriveEvent, DriveError> {
        match self {
            Self::Zellij(s) => s.next_event().await,
            Self::Tmux(s) => s.next_event().await,
        }
    }

    async fn resize(&mut self, cols: u16, rows: u16) -> Result<(), DriveError> {
        match self {
            Self::Zellij(s) => s.resize(cols, rows).await,
            Self::Tmux(s) => s.resize(cols, rows).await,
        }
    }

    async fn send_text(&mut self, text: &str) -> Result<(), DriveError> {
        match self {
            Self::Zellij(s) => s.send_text(text).await,
            Self::Tmux(s) => s.send_text(text).await,
        }
    }

    async fn paste_text(&mut self, text: &str) -> Result<(), DriveError> {
        match self {
            Self::Zellij(s) => s.paste_text(text).await,
            Self::Tmux(s) => s.paste_text(text).await,
        }
    }

    async fn send_char(&mut self, ch: char, modifiers: &[KeyModifier]) -> Result<(), DriveError> {
        match self {
            Self::Zellij(s) => s.send_char(ch, modifiers).await,
            Self::Tmux(s) => s.send_char(ch, modifiers).await,
        }
    }

    async fn send_bare_key(
        &mut self,
        bare_key: BareKey,
        modifiers: &[KeyModifier],
        raw_bytes: &[u8],
    ) -> Result<(), DriveError> {
        match self {
            Self::Zellij(s) => s.send_bare_key(bare_key, modifiers, raw_bytes).await,
            Self::Tmux(s) => s.send_bare_key(bare_key, modifiers, raw_bytes).await,
        }
    }

    async fn focus_pane(&mut self, pane_id: u32) -> Result<(), DriveError> {
        match self {
            Self::Zellij(s) => s.focus_pane(pane_id).await,
            Self::Tmux(s) => s.focus_pane(pane_id).await,
        }
    }

    fn set_tab_position_hint(&mut self, tab_position: Option<u32>) {
        if let Self::Zellij(s) = self {
            s.set_tab_position_hint(tab_position);
        }
    }

    async fn focus_tab(
        &mut self,
        tab_position: u32,
        zellij_auth_tab_id: Option<u32>,
        raw_tab_id: u32,
    ) -> Result<(), DriveError> {
        match self {
            Self::Zellij(s) => s.focus_tab(tab_position, zellij_auth_tab_id).await,
            Self::Tmux(s) => s.focus_tab(tab_position, raw_tab_id).await,
        }
    }

    async fn new_pane(
        &mut self,
        direction: Option<NavDir>,
        name: Option<String>,
    ) -> Result<(), DriveError> {
        match self {
            Self::Zellij(s) => s.new_pane(direction, name).await,
            Self::Tmux(s) => s.new_pane(direction, name, None).await,
        }
    }

    async fn close_pane(&mut self, pane_id: u32) -> Result<(), DriveError> {
        match self {
            Self::Zellij(s) => s.close_pane(pane_id).await,
            Self::Tmux(s) => s.close_pane(pane_id).await,
        }
    }

    async fn rename_pane(&mut self, pane_id: u32, name: String) -> Result<(), DriveError> {
        match self {
            Self::Zellij(s) => s.rename_pane(pane_id, name).await,
            Self::Tmux(s) => s.rename_pane(pane_id, name).await,
        }
    }

    async fn new_tab(&mut self, name: Option<String>) -> Result<(), DriveError> {
        match self {
            Self::Zellij(s) => s.new_tab(name, None).await,
            Self::Tmux(s) => s.new_tab(name, None).await,
        }
    }

    async fn close_tab(&mut self, tab_id: u32) -> Result<(), DriveError> {
        match self {
            Self::Zellij(s) => s.close_tab(tab_id).await,
            Self::Tmux(s) => s.close_tab(tab_id).await,
        }
    }

    async fn rename_tab(&mut self, tab_id: u32, name: String) -> Result<(), DriveError> {
        match self {
            Self::Zellij(s) => s.rename_tab(tab_id, name).await,
            Self::Tmux(s) => s.rename_tab(tab_id, name).await,
        }
    }

    async fn set_view_prefs(&mut self, single_pane: bool, fit: bool) -> Result<(), DriveError> {
        match self {
            Self::Zellij(s) => s.set_view_prefs(single_pane, fit).await,
            Self::Tmux(s) => s.set_view_prefs(single_pane, fit).await,
        }
    }

    async fn focus_guest_session(&mut self) -> Result<(), DriveError> {
        match self {
            Self::Zellij(s) => s.focus_guest_session().await,
            Self::Tmux(_) => Ok(()),
        }
    }

    async fn focus_host_session(&mut self) -> Result<(), DriveError> {
        match self {
            Self::Zellij(s) => s.focus_host_session().await,
            Self::Tmux(_) => Ok(()),
        }
    }

    async fn toggle_host_fullscreen(&mut self) -> Result<(), DriveError> {
        match self {
            Self::Zellij(s) => s.toggle_host_fullscreen().await,
            Self::Tmux(_) => Ok(()),
        }
    }

    async fn send_mouse_event(
        &mut self,
        kind: MouseKind,
        button: MouseButton,
        col: u16,
        row: u16,
        mod_mask: u8,
    ) -> Result<(), DriveError> {
        match self {
            Self::Zellij(s) => s.send_mouse_event(kind, button, col, row, mod_mask).await,
            Self::Tmux(s) => s.send_mouse_event(kind, button, col, row, mod_mask).await,
        }
    }

    async fn scroll_lines(
        &mut self,
        lines: i32,
        col: Option<u16>,
        row: Option<u16>,
    ) -> Result<(), DriveError> {
        match self {
            Self::Zellij(s) => s.scroll_lines(lines, col, row).await,
            Self::Tmux(s) => s.scroll_lines(lines).await,
        }
    }

    async fn scroll_to_bottom(&mut self) -> Result<(), DriveError> {
        match self {
            Self::Zellij(s) => s.scroll_to_bottom().await,
            Self::Tmux(s) => s.scroll_to_bottom().await,
        }
    }
}

#[derive(Debug, Clone, Copy)]
struct PendingFocus {
    tab_position: Option<u32>,
    pane_id: Option<u32>,
    deadline: Instant,
}

pub struct ResilientDrive {
    connect_opts: ConnectOpts,
    sock_dir: Option<String>,
    session: String,
    mux: MuxKind,
    drive_opts: DriveOpts,
    sm: LinkStateMachine,
    ssh: Option<Arc<SshClient>>,
    shared_pool: Option<SharedSshPool>,
    drive: Option<BackendSession>,
    wake_rx: mpsc::UnboundedReceiver<WakeSignal>,
    wake_tx: mpsc::UnboundedSender<WakeSignal>,
    pending_events: std::collections::VecDeque<ResilientDriveEvent>,
    connecting_since: Option<Instant>,
    last_key_sent_at: Option<Instant>,
    awaiting_initial_frame: bool,
    has_been_live: bool,
    authoritative_tabs: Vec<crate::discovery::TabEntry>,
    authoritative_panes: Vec<crate::discovery::PaneEntry>,
    pending_focus: Option<PendingFocus>,
}
impl ResilientDrive {
    pub fn new(
        connect_opts: ConnectOpts,
        sock_dir: Option<String>,
        session: impl Into<String>,
        drive_opts: DriveOpts,
        policy: ResiliencePolicy,
    ) -> Self {
        let (wake_tx, wake_rx) = mpsc::unbounded_channel();
        Self {
            connect_opts,
            sock_dir,
            session: session.into(),
            mux: MuxKind::Zellij,
            drive_opts,
            sm: LinkStateMachine::new(policy),
            ssh: None,
            shared_pool: None,
            drive: None,
            wake_rx,
            wake_tx,
            pending_events: std::collections::VecDeque::new(),
            connecting_since: Some(Instant::now()),
            last_key_sent_at: None,
            awaiting_initial_frame: true,
            has_been_live: false,
            authoritative_tabs: Vec::new(),
            authoritative_panes: Vec::new(),
            pending_focus: None,
        }
    }

    pub fn with_mux(mut self, mux: MuxKind) -> Self {
        self.mux = mux;
        self
    }

    pub fn with_shared_pool(mut self, pool: SharedSshPool) -> Self {
        self.shared_pool = Some(pool);
        self
    }
    pub fn wake_handle(&self) -> mpsc::UnboundedSender<WakeSignal> {
        self.wake_tx.clone()
    }

    pub fn state(&self) -> LinkState {
        self.sm.state()
    }

    pub async fn resize(&mut self, cols: u16, rows: u16) -> Result<(), DriveError> {
        self.drive_opts.cols = cols.max(1);
        self.drive_opts.rows = rows.max(1);
        if let Some(drive) = &mut self.drive {
            drive.resize(self.drive_opts.cols, self.drive_opts.rows).await?;
        }
        Ok(())
    }

    pub async fn send_text(&mut self, text: &str) -> Result<(), DriveError> {
        if let Some(drive) = &mut self.drive {
            self.last_key_sent_at = Some(Instant::now());
            drive.send_text(text).await?;
        }
        Ok(())
    }

    pub async fn paste_text(&mut self, text: &str) -> Result<(), DriveError> {
        if let Some(drive) = &mut self.drive {
            self.last_key_sent_at = Some(Instant::now());
            drive.paste_text(text).await?;
        }
        Ok(())
    }

    pub async fn send_char(&mut self, ch: char, modifiers: &[KeyModifier]) -> Result<(), DriveError> {
        if let Some(drive) = &mut self.drive {
            self.last_key_sent_at = Some(Instant::now());
            drive.send_char(ch, modifiers).await?;
        }
        Ok(())
    }

    pub async fn send_bare_key(
        &mut self,
        bare_key: BareKey,
        modifiers: &[KeyModifier],
        raw_bytes: &[u8],
    ) -> Result<(), DriveError> {
        if let Some(drive) = &mut self.drive {
            self.last_key_sent_at = Some(Instant::now());
            drive.send_bare_key(bare_key, modifiers, raw_bytes).await?;
        }
        Ok(())
    }

    fn resolve_zellij_tab_id(&self, requested_tab_id: u32) -> Option<u32> {
        self.authoritative_tabs
            .iter()
            .find(|t| t.tab_id == requested_tab_id)
            .map(|t| t.tab_id)
    }

    pub async fn focus_pane(&mut self, pane_id: u32) -> Result<(), DriveError> {
        self.drive_opts.pane_to_focus = Some((pane_id, false));
        let known_tab_pos = self
            .authoritative_panes
            .iter()
            .find(|p| p.id == pane_id)
            .map(|p| p.tab_position);
        if let Some(pos) = known_tab_pos {
            self.drive_opts.tab_position_to_focus = Some(pos);
        }
        if self.mux == MuxKind::Zellij {
            self.pending_focus = Some(PendingFocus {
                tab_position: known_tab_pos,
                pane_id: Some(pane_id),
                deadline: Instant::now() + Duration::from_millis(1200),
            });
        }
        if let Some(drive) = &mut self.drive {
            if let Some(pos) = known_tab_pos {
                drive.set_tab_position_hint(Some(pos));
            }
            drive.focus_pane(pane_id).await?;
            if self.mux == MuxKind::Zellij {
                self.refresh_layout().await;
            }
        }
        Ok(())
    }

    pub async fn focus_tab(&mut self, tab_position: u32, tab_id: u32) -> Result<(), DriveError> {
        self.drive_opts.tab_position_to_focus = Some(tab_position);
        self.drive_opts.pane_to_focus = None;
        let auth_tab_id = if self.mux == MuxKind::Zellij {
            self.pending_focus = Some(PendingFocus {
                tab_position: Some(tab_position),
                pane_id: None,
                deadline: Instant::now() + Duration::from_millis(1200),
            });
            self.resolve_zellij_tab_id(tab_id)
        } else {
            None
        };
        if let Some(drive) = &mut self.drive {
            drive.focus_tab(tab_position, auth_tab_id, tab_id).await?;
            if self.mux == MuxKind::Zellij {
                self.refresh_layout().await;
            }
        }
        Ok(())
    }

    pub async fn focus_guest_session(&mut self) -> Result<(), DriveError> {
        if let Some(drive) = &mut self.drive {
            drive.focus_guest_session().await?;
        }
        Ok(())
    }

    pub async fn focus_host_session(&mut self) -> Result<(), DriveError> {
        if let Some(drive) = &mut self.drive {
            drive.focus_host_session().await?;
        }
        Ok(())
    }

    pub async fn toggle_host_fullscreen(&mut self) -> Result<(), DriveError> {
        if let Some(drive) = &mut self.drive {
            drive.toggle_host_fullscreen().await?;
        }
        Ok(())
    }

    pub async fn send_mouse_event(
        &mut self,
        kind: MouseKind,
        button: MouseButton,
        col: u16,
        row: u16,
        mod_mask: u8,
    ) -> Result<(), DriveError> {
        if let Some(drive) = &mut self.drive {
            drive
                .send_mouse_event(kind, button, col, row, mod_mask)
                .await?;
        }
        Ok(())
    }

    pub async fn scroll_lines(
        &mut self,
        lines: i32,
        col: Option<u16>,
        row: Option<u16>,
    ) -> Result<(), DriveError> {
        if let Some(drive) = &mut self.drive {
            drive.scroll_lines(lines, col, row).await?;
        }
        Ok(())
    }

    pub async fn scroll_to_bottom(&mut self) -> Result<(), DriveError> {
        if let Some(drive) = &mut self.drive {
            drive.scroll_to_bottom().await?;
        }
        Ok(())
    }

    pub async fn new_pane(
        &mut self,
        direction: Option<NavDir>,
        name: Option<String>,
    ) -> Result<(), DriveError> {
        let prev_pane_ids: std::collections::HashSet<u32> =
            self.authoritative_panes.iter().map(|p| p.id).collect();
        let active_tab_before = self.drive_opts.tab_position_to_focus;
        if let Some(drive) = &mut self.drive {
            drive.new_pane(direction, name).await?;
            if self.mux == MuxKind::Zellij {
                self.pending_focus = None;
                self.drive_opts.pane_to_focus = None;
                self.refresh_layout_with_hint(None, Some((active_tab_before, prev_pane_ids)))
                    .await;
            }
        }
        Ok(())
    }

    pub async fn close_pane(&mut self, pane_id: u32) -> Result<(), DriveError> {
        if self.drive_opts.pane_to_focus == Some((pane_id, false)) {
            self.drive_opts.pane_to_focus = None;
            self.pending_focus = None;
        }
        if let Some(drive) = &mut self.drive {
            drive.close_pane(pane_id).await?;
            if self.mux == MuxKind::Zellij {
                for attempt in 0..6 {
                    if attempt > 0 {
                        tokio::time::sleep(Duration::from_millis(40)).await;
                    }
                    self.refresh_layout().await;
                    if !self.authoritative_panes.iter().any(|p| p.id == pane_id) {
                        break;
                    }
                }
            }
        }
        Ok(())
    }

    pub async fn rename_pane(&mut self, pane_id: u32, name: String) -> Result<(), DriveError> {
        if let Some(drive) = &mut self.drive {
            drive.rename_pane(pane_id, name).await?;
            if self.mux == MuxKind::Zellij {
                self.refresh_layout().await;
            }
        }
        Ok(())
    }

    pub async fn new_tab(&mut self, name: Option<String>) -> Result<(), DriveError> {
        let prev_tab_ids: std::collections::HashSet<u32> =
            self.authoritative_tabs.iter().map(|t| t.tab_id).collect();
        if let Some(drive) = &mut self.drive {
            drive.new_tab(name).await?;
            if self.mux == MuxKind::Zellij {
                self.pending_focus = None;
                self.drive_opts.pane_to_focus = None;
                self.drive_opts.tab_position_to_focus = None;
                self.refresh_layout_with_hint(Some(prev_tab_ids), None).await;
            }
        }
        Ok(())
    }

    pub async fn close_tab(&mut self, tab_id: u32) -> Result<(), DriveError> {
        let closing_active = self
            .authoritative_tabs
            .iter()
            .any(|t| t.tab_id == tab_id && Some(t.position) == self.drive_opts.tab_position_to_focus);
        if closing_active {
            self.drive_opts.pane_to_focus = None;
            self.drive_opts.tab_position_to_focus = None;
            self.pending_focus = None;
        }
        if let Some(drive) = &mut self.drive {
            drive.close_tab(tab_id).await?;
            if self.mux == MuxKind::Zellij {
                for attempt in 0..6 {
                    if attempt > 0 {
                        tokio::time::sleep(Duration::from_millis(40)).await;
                    }
                    self.refresh_layout().await;
                    if !self.authoritative_tabs.iter().any(|t| t.tab_id == tab_id) {
                        break;
                    }
                }
            }
        }
        Ok(())
    }

    pub async fn rename_tab(&mut self, tab_id: u32, name: String) -> Result<(), DriveError> {
        if let Some(drive) = &mut self.drive {
            drive.rename_tab(tab_id, name).await?;
            if self.mux == MuxKind::Zellij {
                self.refresh_layout().await;
            }
        }
        Ok(())
    }

    pub async fn set_view_prefs(&mut self, single_pane: bool, fit: bool) -> Result<(), DriveError> {
        self.drive_opts.single_pane = single_pane;
        self.drive_opts.fit = fit;
        if let Some(drive) = &mut self.drive {
            drive.set_view_prefs(single_pane, fit).await?;
            if self.mux == MuxKind::Zellij {
                self.refresh_layout().await;
            }
        }
        Ok(())
    }

    /// Poll current tabs & panes over the shared SSH connection and enqueue a `LayoutChanged` event.
    pub async fn refresh_layout(&mut self) {
        self.refresh_layout_with_hint(None, None).await;
    }

    async fn refresh_layout_with_hint(
        &mut self,
        prev_tab_ids_for_new_tab: Option<std::collections::HashSet<u32>>,
        prev_panes_for_new_pane: Option<(Option<u32>, std::collections::HashSet<u32>)>,
    ) {
        if self.mux == MuxKind::Tmux {
            if let Some(BackendSession::Tmux(tmux)) = &mut self.drive {
                let _ = tmux.refresh_layout().await;
            }
            return;
        }
        let Some(ssh) = &self.ssh else {
            return;
        };
        if let Ok((mut tabs, panes)) =
            discovery::list_session_layout(ssh, self.sock_dir.as_deref(), &self.session).await
        {
            self.authoritative_tabs = tabs.clone();
            self.authoritative_panes = panes.clone();

            if let Some(prev_ids) = prev_tab_ids_for_new_tab {
                if let Some(new_tab) = tabs.iter().find(|t| !prev_ids.contains(&t.tab_id)) {
                    self.drive_opts.tab_position_to_focus = Some(new_tab.position);
                    self.drive_opts.pane_to_focus = None;
                }
            }
            if let Some((tab_hint, prev_ids)) = prev_panes_for_new_pane {
                if let Some(new_pane) = panes.iter().find(|p| {
                    !prev_ids.contains(&p.id)
                        && tab_hint.is_none_or(|pos| p.tab_position == pos)
                }) {
                    self.drive_opts.tab_position_to_focus = Some(new_pane.tab_position);
                    self.drive_opts.pane_to_focus = Some((new_pane.id, false));
                }
            }

            // Note: `zellij action list-tabs` reports `active` for the CLI client / desktop client,
            // NOT necessarily our mobile client when multiple clients are attached. Prefer our
            // tracked `pane_to_focus` or `tab_position_to_focus` whenever it still exists.
            let tracked_pane = self.drive_opts.pane_to_focus.and_then(|(pid, _)| {
                panes.iter().find(|p| p.id == pid)
            });
            let active_tab_position = tracked_pane
                .map(|p| p.tab_position)
                .or_else(|| {
                    self.drive_opts
                        .tab_position_to_focus
                        .filter(|pos| tabs.iter().any(|t| t.position == *pos))
                })
                .or_else(|| tabs.iter().find(|t| t.active).map(|t| t.position))
                .or_else(|| tabs.first().map(|t| t.position))
                .unwrap_or(0);

            // Normalize tab.active to reflect THIS mobile client's active tab.
            for tab in &mut tabs {
                tab.active = tab.position == active_tab_position;
            }
            self.drive_opts.tab_position_to_focus = Some(active_tab_position);

            let active_pane_id = tracked_pane
                .map(|p| p.id)
                .or_else(|| {
                    panes
                        .iter()
                        .find(|p| p.tab_position == active_tab_position && p.focused)
                        .or_else(|| panes.iter().find(|p| p.tab_position == active_tab_position))
                        .map(|p| p.id)
                });
            let active_tab = tabs.iter().find(|t| t.position == active_tab_position);
            let desktop_client_connected = active_tab
                .is_some_and(|t| !t.other_focused_clients.is_empty());
            let desktop_size = active_tab
                .filter(|t| !t.other_focused_clients.is_empty())
                .map(|t| (t.display_cols.max(t.viewport_cols), t.display_rows.max(t.viewport_rows)));
            if let Some(BackendSession::Zellij(zj)) = &mut self.drive {
                let _ = zj.set_desktop_size(desktop_size);
            }
            self.pending_events
                .push_back(ResilientDriveEvent::LayoutChanged(SessionLayoutSnapshot {
                    tabs,
                    panes,
                    active_tab_position,
                    active_pane_id,
                    desktop_client_connected,
                    desktop_size,
                    single_pane: self.drive_opts.single_pane,
                    fit: self.drive_opts.fit,
                    tab_ids_authoritative: true,
                }));
        }
    }

    /// On initial Zellij attach, verify requested `(tab_position, pane_id)` exists.
    /// If the remembered `pane_id` was killed while away, fall back cleanly to the remembered
    /// `tab_position`, or to the server's active tab/pane if that tab is gone too.
    async fn reconcile_initial_zellij_attach(&mut self) {
        let Some(ssh) = &self.ssh else {
            return;
        };
        let Ok((tabs, panes)) =
            discovery::list_session_layout(ssh, self.sock_dir.as_deref(), &self.session).await
        else {
            return;
        };
        self.authoritative_tabs = tabs.clone();
        self.authoritative_panes = panes.clone();

        if let Some((pid, false)) = self.drive_opts.pane_to_focus {
            if let Some(pane) = panes.iter().find(|p| p.id == pid) {
                self.drive_opts.tab_position_to_focus = Some(pane.tab_position);
                if let Some(drive) = &mut self.drive {
                    drive.set_tab_position_hint(Some(pane.tab_position));
                }
            } else {
                // Remembered pane no longer exists — clear it and fall back to remembered tab.
                self.drive_opts.pane_to_focus = None;
                if let Some(pos) = self.drive_opts.tab_position_to_focus {
                    if let Some(tab) = tabs.iter().find(|t| t.position == pos) {
                        if let Some(drive) = &mut self.drive {
                            let _ = drive.focus_tab(pos, Some(tab.tab_id), tab.tab_id).await;
                        }
                    } else {
                        self.drive_opts.tab_position_to_focus = None;
                    }
                }
            }
        } else if let Some(pos) = self.drive_opts.tab_position_to_focus {
            if !tabs.iter().any(|t| t.position == pos) {
                self.drive_opts.tab_position_to_focus = None;
            }
        }

        self.refresh_layout().await;
    }

    pub async fn next_event(&mut self) -> Option<ResilientDriveEvent> {
        loop {
            if let Some(ev) = self.pending_events.pop_front() {
                return Some(ev);
            }

            if self.drive.is_none() {
                if !self.connect_or_backoff().await {
                    return None;
                }
                continue;
            }

            let keepalive_interval = self.sm.policy().keepalive_interval;
            let keepalive_timeout = self.sm.policy().keepalive_timeout;

            enum Step {
                Drive(Result<DriveEvent, DriveError>),
                Wake(Option<WakeSignal>),
                KeepaliveTick,
            }

            let step = {
                let drive = self.drive.as_mut().expect("checked is_some");
                tokio::select! {
                    res = drive.next_event() => Step::Drive(res),
                    sig = self.wake_rx.recv() => Step::Wake(sig),
                    () = tokio::time::sleep(keepalive_interval) => Step::KeepaliveTick,
                }
            };

            match step {
                Step::Drive(Ok(DriveEvent::Frame {
                    snapshot,
                    raw_ansi_len,
                    clipboard_writes,
                })) => {
                    let key_to_render_ms = self
                        .last_key_sent_at
                        .take()
                        .map(|t| t.elapsed().as_millis() as u64);
                    if let Some(ms) = key_to_render_ms {
                        info!(session = %self.session, key_to_render_ms = ms, "drive key->render");
                    }
                    let first_frame_ms = if self.awaiting_initial_frame {
                        self.awaiting_initial_frame = false;
                        let ms = self
                            .connecting_since
                            .take()
                            .map(|t| t.elapsed().as_millis() as u64)
                            .unwrap_or(0);
                        let reason = if self.has_been_live {
                            TransitionReason::Reconnected
                        } else {
                            TransitionReason::FirstFrame
                        };
                        self.has_been_live = true;
                        info!(session = %self.session, first_frame_ms = ms, "drive frame live");
                        if let Some(tr) = self.sm.mark_live(reason) {
                            self.pending_events.push_back(ResilientDriveEvent::State(tr));
                        }
                        Some(ms)
                    } else {
                        None
                    };
                    self.pending_events.push_back(ResilientDriveEvent::Frame {
                        snapshot,
                        raw_ansi_len,
                        clipboard_writes,
                        first_frame_ms,
                        key_to_render_ms,
                    });
                }
                Step::Drive(Ok(DriveEvent::ClipboardWrite(writes))) => {
                    if !writes.is_empty() {
                        self.pending_events
                            .push_back(ResilientDriveEvent::ClipboardWrite(writes));
                    }
                }
                Step::Drive(Ok(DriveEvent::LayoutChanged(mut layout))) => {
                    if self.mux == MuxKind::Zellij {
                        if let Some(pf) = self.pending_focus {
                            let now = Instant::now();
                            let matches_pane = pf
                                .pane_id
                                .is_none_or(|pid| layout.active_pane_id == Some(pid));
                            let matches_tab = pf
                                .tab_position
                                .is_none_or(|pos| layout.active_tab_position == pos);
                            if matches_pane && matches_tab {
                                self.pending_focus = None;
                            } else if now < pf.deadline {
                                // Ignore pre-switch MobileState so we don't clobber an in-flight
                                // focus_tab / focus_pane transition.
                                continue;
                            } else {
                                self.pending_focus = None;
                            }
                        }

                        if !layout.tab_ids_authoritative {
                            if merge_mobile_state_metadata(
                                &mut layout,
                                &self.authoritative_tabs,
                                &self.authoritative_panes,
                            ) {
                                if let Some(pid) = layout.active_pane_id {
                                    self.drive_opts.pane_to_focus = Some((pid, false));
                                }
                                self.drive_opts.tab_position_to_focus =
                                    Some(layout.active_tab_position);
                                self.pending_events
                                    .push_back(ResilientDriveEvent::LayoutChanged(layout));
                            } else {
                                // Tab list changed (added/closed/renamed) — update our active focus
                                // from MobileState and immediately fetch real `tab_id`s via list-tabs.
                                if let Some(pid) = layout.active_pane_id {
                                    self.drive_opts.pane_to_focus = Some((pid, false));
                                }
                                self.drive_opts.tab_position_to_focus =
                                    Some(layout.active_tab_position);
                                self.authoritative_tabs.clear();
                                self.refresh_layout().await;
                            }
                            continue;
                        }
                    }

                    if let Some(pid) = layout.active_pane_id {
                        self.drive_opts.pane_to_focus = Some((pid, false));
                    }
                    self.drive_opts.tab_position_to_focus = Some(layout.active_tab_position);
                    self.pending_events
                        .push_back(ResilientDriveEvent::LayoutChanged(layout));
                }
                Step::Drive(Ok(DriveEvent::Closed)) => {
                    self.trigger_stale(TransitionReason::StreamClosed);
                }
                Step::Drive(Err(err)) => {
                    warn!(session = %self.session, error = %err, "drive stream error");
                    self.pending_events
                        .push_back(ResilientDriveEvent::Error(err.to_string()));
                    self.trigger_stale(TransitionReason::WireError);
                }
                Step::Wake(Some(WakeSignal::NetworkPathChanged { resolved_host })) => {
                    let host_changed = self.apply_resolved_host(resolved_host);
                    if host_changed {
                        self.trigger_stale(TransitionReason::NetworkPathChanged);
                    } else {
                        let alive = match &self.ssh {
                            Some(ssh) if !ssh.is_closed() => ssh.ping(keepalive_timeout).await.is_ok(),
                            _ => false,
                        };
                        if !alive {
                            self.trigger_stale(TransitionReason::NetworkPathChanged);
                        }
                    }
                }
                Step::Wake(Some(WakeSignal::ForegroundResume { resolved_host })) => {
                    let host_changed = self.apply_resolved_host(resolved_host);
                    if host_changed {
                        self.trigger_stale(TransitionReason::ForegroundResume);
                    } else {
                        let alive = match &self.ssh {
                            Some(ssh) if !ssh.is_closed() => ssh.ping(keepalive_timeout).await.is_ok(),
                            _ => false,
                        };
                        if !alive {
                            self.trigger_stale(TransitionReason::ForegroundResume);
                        }
                    }
                }
                Step::Wake(Some(WakeSignal::ForceReconnect { resolved_host })) => {
                    self.apply_resolved_host(resolved_host);
                    self.trigger_stale(TransitionReason::NetworkPathChanged);
                }
                Step::Wake(None) => {}
                Step::KeepaliveTick => {
                    let alive = match &self.ssh {
                        Some(ssh) if !ssh.is_closed() => ssh.ping(keepalive_timeout).await.is_ok(),
                        _ => false,
                    };
                    if !alive {
                        warn!(session = %self.session, "drive keepalive missed");
                        self.trigger_stale(TransitionReason::KeepaliveTimeout);
                    }
                }
            }
        }
    }

    fn apply_resolved_host(&mut self, resolved_host: Option<String>) -> bool {
        if let Some(new_host) = resolved_host {
            if !new_host.is_empty() && new_host != self.connect_opts.host {
                info!(old = %self.connect_opts.host, new = %new_host, "roaming drive host updated");
                self.connect_opts.host = new_host;
                return true;
            }
        }
        false
    }

    fn trigger_stale(&mut self, reason: TransitionReason) {
        self.drive = None;
        if let Some(stale) = self.ssh.take() {
            if let Some(pool) = &self.shared_pool {
                if let Ok(mut guard) = pool.try_lock() {
                    if guard.as_ref().is_some_and(|c| Arc::ptr_eq(c, &stale)) {
                        *guard = None;
                    }
                }
            }
        }
        self.awaiting_initial_frame = true;
        self.connecting_since = Some(Instant::now());
        if let Some(tr) = self.sm.mark_stale(reason) {
            self.pending_events.push_back(ResilientDriveEvent::State(tr));
        }
        if let Some(tr) = self.sm.begin_reconnect(reason) {
            self.pending_events.push_back(ResilientDriveEvent::State(tr));
        }
    }

    async fn connect_or_backoff(&mut self) -> bool {
        if self.sm.attempt() > 0 {
            let Some(delay) = self.sm.next_backoff() else {
                return false;
            };
            tokio::select! {
                () = tokio::time::sleep(delay) => {}
                sig = self.wake_rx.recv() => {
                    if let Some(
                        WakeSignal::NetworkPathChanged { resolved_host }
                        | WakeSignal::ForegroundResume { resolved_host }
                        | WakeSignal::ForceReconnect { resolved_host }
                    ) = sig
                    {
                        self.apply_resolved_host(resolved_host);
                    }
                }
            }
        } else if self.sm.state() == LinkState::Reconnecting && self.sm.next_backoff().is_none() {
            return false;
        }

        let started = Instant::now();
        if self.connecting_since.is_none() {
            self.connecting_since = Some(started);
        }

        let mut used_pooled = false;
        let pooled = if let Some(pool) = &self.shared_pool {
            let guard = pool.lock().await;
            guard.as_ref().filter(|c| !c.is_closed()).cloned()
        } else {
            None
        };

        let ssh_res = match pooled {
            Some(existing) => {
                used_pooled = true;
                Ok(existing)
            }
            None => SshClient::connect(self.connect_opts.clone())
                .await
                .map(Arc::new),
        };
        match ssh_res {
            Ok(ssh) => {
                if let Some(pool) = &self.shared_pool {
                    let mut guard = pool.lock().await;
                    *guard = Some(Arc::clone(&ssh));
                }
                let connect_ms = started.elapsed().as_millis() as u64;
                info!(
                    host = %self.connect_opts.host,
                    session = %self.session,
                    connect_ms,
                    "ssh connected for drive"
                );
                let attach_res = match self.mux {
                    MuxKind::Zellij => DriveSession::attach(
                        &ssh,
                        self.sock_dir.as_deref(),
                        &self.session,
                        self.drive_opts.clone(),
                    )
                    .await
                    .map(BackendSession::Zellij),
                    MuxKind::Tmux => {
                        TmuxDriveSession::attach(&ssh, &self.session, self.drive_opts.clone())
                            .await
                            .map(BackendSession::Tmux)
                    }
                };
                match attach_res {
                    Ok(drive) => {
                        self.ssh = Some(ssh);
                        self.drive = Some(drive);
                        self.awaiting_initial_frame = true;
                        if self.mux == MuxKind::Zellij {
                            self.reconcile_initial_zellij_attach().await;
                        }
                        true
                    }
                    Err(err) => {
                        if used_pooled {
                            if let Some(pool) = &self.shared_pool {
                                let mut guard = pool.lock().await;
                                if guard.as_ref().is_some_and(|c| Arc::ptr_eq(c, &ssh)) {
                                    *guard = None;
                                }
                            }
                        }
                        warn!(session = %self.session, error = %err, "drive attach failed");
                        self.pending_events
                            .push_back(ResilientDriveEvent::Error(err.to_string()));
                        if self.sm.state() == LinkState::Connecting {
                            if let Some(tr) = self.sm.begin_reconnect(TransitionReason::BackoffRetry) {
                                self.pending_events.push_back(ResilientDriveEvent::State(tr));
                            }
                        }
                        if self.sm.attempt() == 0 {
                            let _ = self.sm.next_backoff();
                        }
                        true
                    }
                }
            }
            Err(err) => {
                warn!(host = %self.connect_opts.host, error = %err, "ssh connect failed");
                self.pending_events
                    .push_back(ResilientDriveEvent::Error(err.to_string()));
                if self.sm.state() == LinkState::Connecting {
                    if let Some(tr) = self.sm.begin_reconnect(TransitionReason::BackoffRetry) {
                        self.pending_events.push_back(ResilientDriveEvent::State(tr));
                    }
                }
                if self.sm.attempt() == 0 {
                    let _ = self.sm.next_backoff();
                }
                true
            }
        }
    }
}

/// Merge authoritative `list-tabs --json` / `list-panes --all --json` metadata into a
/// `MobileState` snapshot when the tab list structure still matches. Returns `false` if tabs
/// were added, removed, or renamed so the caller can trigger a fresh `list_session_layout`.
fn merge_mobile_state_metadata(
    layout: &mut SessionLayoutSnapshot,
    auth_tabs: &[crate::discovery::TabEntry],
    auth_panes: &[crate::discovery::PaneEntry],
) -> bool {
    if auth_tabs.len() != layout.tabs.len() || auth_tabs.is_empty() {
        return false;
    }
    for (mobile_tab, auth_tab) in layout.tabs.iter().zip(auth_tabs.iter()) {
        if mobile_tab.position != auth_tab.position || mobile_tab.name != auth_tab.name {
            return false;
        }
    }
    for (mobile_tab, auth_tab) in layout.tabs.iter_mut().zip(auth_tabs.iter()) {
        mobile_tab.tab_id = auth_tab.tab_id;
        mobile_tab.viewport_cols = auth_tab.viewport_cols;
        mobile_tab.viewport_rows = auth_tab.viewport_rows;
        mobile_tab.display_cols = auth_tab.display_cols;
        mobile_tab.display_rows = auth_tab.display_rows;
        mobile_tab.other_focused_clients = auth_tab.other_focused_clients.clone();
        mobile_tab.has_bell = auth_tab.has_bell;
        if mobile_tab.tiled_panes == 0 && auth_tab.tiled_panes > 0 {
            mobile_tab.tiled_panes = auth_tab.tiled_panes;
        }
    }
    if !layout.panes.is_empty() && layout.panes.len() != auth_panes.len() {
        return false;
    }
    for pane in &mut layout.panes {
        if let Some(tab) = layout.tabs.iter().find(|t| t.position == pane.tab_position) {
            pane.tab_id = tab.tab_id;
        }
        let Some(auth_pane) = auth_panes.iter().find(|p| p.id == pane.id) else {
            return false;
        };
        pane.command = auth_pane.command.clone();
        pane.cwd = auth_pane.cwd.clone();
        pane.x = auth_pane.x;
        pane.y = auth_pane.y;
        pane.cols = auth_pane.cols;
        pane.rows = auth_pane.rows;
        pane.content_cols = auth_pane.content_cols;
        pane.content_rows = auth_pane.content_rows;
    }
    layout.tab_ids_authoritative = true;
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn merge_mobile_state_preserves_monotonic_tab_ids_and_rejects_structural_change() {
        let auth_tabs = vec![
            crate::discovery::TabEntry {
                tab_id: 0,
                position: 0,
                name: "main".into(),
                active: true,
                viewport_cols: 120,
                viewport_rows: 40,
                display_cols: 120,
                display_rows: 40,
                tiled_panes: 1,
                floating_panes: 0,
                other_focused_clients: vec![2],
                has_bell: false,
            },
            crate::discovery::TabEntry {
                tab_id: 42,
                position: 1,
                name: "work".into(),
                active: false,
                viewport_cols: 120,
                viewport_rows: 40,
                display_cols: 120,
                display_rows: 40,
                tiled_panes: 2,
                floating_panes: 0,
                other_focused_clients: vec![],
                has_bell: true,
            },
        ];
        let mut mobile = SessionLayoutSnapshot {
            tabs: vec![
                crate::discovery::TabEntry {
                    tab_id: 0,
                    position: 0,
                    name: "main".into(),
                    active: false,
                    viewport_cols: 48,
                    viewport_rows: 20,
                    display_cols: 48,
                    display_rows: 20,
                    tiled_panes: 1,
                    floating_panes: 0,
                    other_focused_clients: vec![],
                    has_bell: false,
                },
                crate::discovery::TabEntry {
                    tab_id: 1, // synthetic position from MobileState!
                    position: 1,
                    name: "work".into(),
                    active: true,
                    viewport_cols: 48,
                    viewport_rows: 20,
                    display_cols: 48,
                    display_rows: 20,
                    tiled_panes: 2,
                    floating_panes: 0,
                    other_focused_clients: vec![],
                    has_bell: false,
                },
            ],
            panes: vec![],
            active_tab_position: 1,
            active_pane_id: Some(9),
            desktop_client_connected: true,
            desktop_size: Some((120, 40)),
            single_pane: true,
            fit: true,
            tab_ids_authoritative: false,
        };

        assert!(merge_mobile_state_metadata(&mut mobile, &auth_tabs, &[]));
        assert!(mobile.tab_ids_authoritative);
        assert_eq!(mobile.tabs[1].tab_id, 42);
        assert!(mobile.tabs[1].has_bell);
        assert_eq!(mobile.tabs[0].other_focused_clients, vec![2]);

        // Tab count mismatch must reject merge so ResilientDrive fetches real tab_ids.
        mobile.tabs.pop();
        mobile.tab_ids_authoritative = false;
        assert!(!merge_mobile_state_metadata(&mut mobile, &auth_tabs, &[]));
    }

    #[test]
    fn merge_mobile_state_copies_pane_coordinates_and_rejects_pane_count_change() {
        let auth_tabs = vec![crate::discovery::TabEntry {
            tab_id: 10,
            position: 0,
            name: "work".into(),
            active: true,
            viewport_cols: 200,
            viewport_rows: 48,
            display_cols: 200,
            display_rows: 48,
            tiled_panes: 2,
            floating_panes: 0,
            other_focused_clients: vec![],
            has_bell: false,
        }];
        let auth_panes = vec![
            crate::discovery::PaneEntry {
                id: 1,
                tab_id: 10,
                tab_position: 0,
                tab_name: "work".into(),
                title: "nvim".into(),
                command: "nvim".into(),
                cwd: "/tmp".into(),
                x: 0,
                y: 1,
                cols: 100,
                rows: 48,
                content_cols: 98,
                content_rows: 46,
                focused: true,
                floating: false,
                fullscreen: false,
                exited: false,
                exit_status: None,
                suppressed: false,
                cursor: None,
            },
            crate::discovery::PaneEntry {
                id: 2,
                tab_id: 10,
                tab_position: 0,
                tab_name: "work".into(),
                title: "claude".into(),
                command: "claude".into(),
                cwd: "/tmp".into(),
                x: 100,
                y: 1,
                cols: 100,
                rows: 48,
                content_cols: 98,
                content_rows: 46,
                focused: false,
                floating: false,
                fullscreen: false,
                exited: false,
                exit_status: None,
                suppressed: false,
                cursor: None,
            },
        ];
        let mut mobile = SessionLayoutSnapshot {
            tabs: vec![crate::discovery::TabEntry {
                tab_id: 0,
                position: 0,
                name: "work".into(),
                active: true,
                viewport_cols: 48,
                viewport_rows: 20,
                display_cols: 48,
                display_rows: 20,
                tiled_panes: 2,
                floating_panes: 0,
                other_focused_clients: vec![],
                has_bell: false,
            }],
            panes: vec![
                crate::discovery::PaneEntry {
                    id: 1,
                    tab_id: 0,
                    tab_position: 0,
                    tab_name: "work".into(),
                    title: "nvim".into(),
                    command: String::new(),
                    cwd: String::new(),
                    x: 0,
                    y: 0,
                    cols: 48,
                    rows: 20,
                    content_cols: 48,
                    content_rows: 20,
                    focused: true,
                    floating: false,
                    fullscreen: false,
                    exited: false,
                    exit_status: None,
                    suppressed: false,
                    cursor: None,
                },
                crate::discovery::PaneEntry {
                    id: 2,
                    tab_id: 0,
                    tab_position: 0,
                    tab_name: "work".into(),
                    title: "claude".into(),
                    command: String::new(),
                    cwd: String::new(),
                    x: 0,
                    y: 0,
                    cols: 48,
                    rows: 20,
                    content_cols: 48,
                    content_rows: 20,
                    focused: false,
                    floating: false,
                    fullscreen: false,
                    exited: false,
                    exit_status: None,
                    suppressed: false,
                    cursor: None,
                },
            ],
            active_tab_position: 0,
            active_pane_id: Some(1),
            desktop_client_connected: false,
            desktop_size: None,
            single_pane: true,
            fit: true,
            tab_ids_authoritative: false,
        };

        assert!(merge_mobile_state_metadata(&mut mobile, &auth_tabs, &auth_panes));
        assert_eq!((mobile.panes[0].x, mobile.panes[0].y, mobile.panes[0].cols), (0, 1, 100));
        assert_eq!((mobile.panes[1].x, mobile.panes[1].y, mobile.panes[1].cols), (100, 1, 100));

        // Removing a pane must reject merge so surviving panes refresh their expanded geometry.
        mobile.panes.pop();
        mobile.tab_ids_authoritative = false;
        assert!(!merge_mobile_state_metadata(&mut mobile, &auth_tabs, &auth_panes));
    }

    #[test]
    fn state_machine_follows_expected_lifecycle_and_backoff_cap() {
        let policy = ResiliencePolicy {
            initial_backoff: Duration::from_millis(100),
            max_backoff: Duration::from_millis(500),
            max_attempts: Some(4),
            ..Default::default()
        };
        let mut sm = LinkStateMachine::new(policy);
        assert_eq!(sm.state(), LinkState::Connecting);

        let tr = sm.mark_live(TransitionReason::FirstFrame).unwrap();
        assert_eq!((tr.from, tr.to), (LinkState::Connecting, LinkState::Live));
        assert!(sm.mark_live(TransitionReason::FirstFrame).is_none());

        let tr = sm.mark_stale(TransitionReason::KeepaliveTimeout).unwrap();
        assert_eq!((tr.from, tr.to), (LinkState::Live, LinkState::Stale));

        let tr = sm.begin_reconnect(TransitionReason::KeepaliveTimeout).unwrap();
        assert_eq!((tr.from, tr.to), (LinkState::Stale, LinkState::Reconnecting));

        assert_eq!(sm.next_backoff(), Some(Duration::from_millis(100)));
        assert_eq!(sm.next_backoff(), Some(Duration::from_millis(200)));
        assert_eq!(sm.next_backoff(), Some(Duration::from_millis(400)));
        assert_eq!(sm.next_backoff(), Some(Duration::from_millis(500)));
        assert_eq!(sm.next_backoff(), None);

        let tr = sm.mark_live(TransitionReason::Reconnected).unwrap();
        assert_eq!((tr.from, tr.to), (LinkState::Reconnecting, LinkState::Live));
        assert_eq!(sm.attempt(), 0);
        assert_eq!(sm.next_backoff(), Some(Duration::from_millis(100)));
    }
}
