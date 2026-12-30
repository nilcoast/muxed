//! UniFFI facade for `zjm-core` targeting Swift (iOS) and Kotlin (Android).
//!
//! Snapshots cross FFI as a flat binary buffer (`GridBuffer`) so Metal / Compose Canvas can
//! read cells in a single pass without per-cell FFI allocations.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex};

static FFI_RUNTIME: LazyLock<tokio::runtime::Runtime> = LazyLock::new(|| {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .thread_name("zjm-ffi-rt")
        .build()
        .expect("failed to build zjm-ffi tokio runtime")
});
use russh::keys::{Algorithm, PrivateKey};
use tokio::sync::{mpsc, Mutex as AsyncMutex};
use zjm_core::actions::{self, NavDir, PaneAction};
use zjm_core::agents::{self, AgentPreset, AgentStatus, DeepLink, LaunchTarget};
use zjm_core::discovery::{self, MuxKind, PaneEntry, SessionEntry, TabEntry};
use zjm_core::drive::{DriveOpts, MouseButton, MouseKind, SessionLayoutSnapshot};
use zjm_core::predict::LocalEcho;
use zjm_core::proto::{BareKey, KeyModifier};
use zjm_core::resilience::{
    LinkState, ResiliencePolicy, ResilientDrive, ResilientDriveEvent, SharedSshPool, WakeSignal,
};
use zjm_core::ssh::{ConnectOpts, SshClient};
use zjm_core::term::{attr_flags, GridLink, GridSnapshot};
use zjm_core::tmux;
uniffi::setup_scaffolding!();

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum FfiError {
    #[error("ssh error: {msg}")]
    Ssh { msg: String },
    #[error("host key mismatch (expected {expected}, got {actual})")]
    HostKeyMismatch { expected: String, actual: String },
    #[error("discovery error: {msg}")]
    Discovery { msg: String },
    #[error("drive error: {msg}")]
    Drive { msg: String },
    #[error("action error: {msg}")]
    Action { msg: String },
    #[error("key error: {msg}")]
    Key { msg: String },
}

impl From<zjm_core::ssh::SshError> for FfiError {
    fn from(err: zjm_core::ssh::SshError) -> Self {
        match err {
            zjm_core::ssh::SshError::HostKeyMismatch {
                expected, actual, ..
            } => Self::HostKeyMismatch { expected, actual },
            other => Self::Ssh {
                msg: other.to_string(),
            },
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct HostConfig {
    pub host: String,
    pub port: u16,
    pub user: String,
    /// Optional OpenSSH PEM private key from Keychain/Keystore.
    pub key_pem: Option<String>,
    /// Optional passphrase for an encrypted private key.
    pub key_passphrase: Option<String>,
    /// Optional SSH password (supports password + keyboard-interactive auth).
    pub password: Option<String>,
    /// Optional TOFU-pinned SHA-256 host key fingerprint (`SHA256:...`).
    pub expected_host_key_sha256: Option<String>,
    /// Optional explicit zellij socket dir override (normally `None` to auto-resolve).
    pub sock_dir: Option<String>,
}

impl HostConfig {
    fn to_connect_opts(&self) -> ConnectOpts {
        let mut opts = ConnectOpts::new(&self.host, &self.user);
        opts.port = self.port;
        opts.key_pem = self.key_pem.clone();
        opts.key_passphrase = self.key_passphrase.clone();
        opts.password = self.password.clone();
        opts.expected_host_key_sha256 = self.expected_host_key_sha256.clone();
        opts
    }
}
#[derive(Debug, Clone, uniffi::Record)]
pub struct GeneratedKeypair {
    pub private_key_openssh: String,
    pub public_key_openssh: String,
    pub fingerprint_sha256: String,
}

/// Generate a fresh ed25519 SSH keypair for storage in iOS Keychain / Android Keystore.
/// Returns the OpenSSH private key PEM, authorized_keys public key line, and SHA-256 fingerprint.
#[uniffi::export]
pub fn generate_ed25519_keypair(comment: String) -> Result<GeneratedKeypair, FfiError> {
    let mut rng = rand::rng();
    let key = PrivateKey::random(&mut rng, Algorithm::Ed25519).map_err(|e| FfiError::Key {
        msg: e.to_string(),
    })?;
    let private_key_openssh = key
        .to_openssh(russh::keys::ssh_key::LineEnding::LF)
        .map_err(|e| FfiError::Key { msg: e.to_string() })?
        .to_string();
    let mut pub_key = key.public_key().clone();
    pub_key.set_comment(comment);
    let public_key_openssh = pub_key.to_openssh().map_err(|e| FfiError::Key {
        msg: e.to_string(),
    })?;
    let fingerprint_sha256 = pub_key
        .fingerprint(russh::keys::HashAlg::Sha256)
        .to_string();
    Ok(GeneratedKeypair {
        private_key_openssh,
        public_key_openssh,
        fingerprint_sha256,
    })
}

/// Validate an imported OpenSSH/PEM private key (optionally encrypted with `passphrase`)
/// and return its public key SHA-256 fingerprint (`SHA256:...`).
#[uniffi::export]
pub fn validate_private_key(
    private_key_pem: String,
    passphrase: Option<String>,
) -> Result<String, FfiError> {
    let key = russh::keys::decode_secret_key(&private_key_pem, passphrase.as_deref()).map_err(
        |e| FfiError::Key {
            msg: e.to_string(),
        },
    )?;
    Ok(key
        .public_key()
        .fingerprint(russh::keys::HashAlg::Sha256)
        .to_string())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum FfiMuxKind {
    Zellij,
    Tmux,
}

impl From<MuxKind> for FfiMuxKind {
    fn from(m: MuxKind) -> Self {
        match m {
            MuxKind::Zellij => Self::Zellij,
            MuxKind::Tmux => Self::Tmux,
        }
    }
}

impl From<FfiMuxKind> for MuxKind {
    fn from(m: FfiMuxKind) -> Self {
        match m {
            FfiMuxKind::Zellij => Self::Zellij,
            FfiMuxKind::Tmux => Self::Tmux,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiSession {
    pub name: String,
    pub mux: FfiMuxKind,
    pub window_count: Option<u32>,
    pub attached: bool,
}

impl From<SessionEntry> for FfiSession {
    fn from(s: SessionEntry) -> Self {
        Self {
            name: s.name,
            mux: s.mux.into(),
            window_count: s.window_count,
            attached: s.attached,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiSessionLayout {
    pub generation: u64,
    pub tabs: Vec<FfiTab>,
    pub panes: Vec<FfiPane>,
    pub active_tab_position: u32,
    pub active_pane_id: Option<u32>,
    pub desktop_client_connected: bool,
    pub desktop_cols: Option<u16>,
    pub desktop_rows: Option<u16>,
    pub single_pane: bool,
    pub fit: bool,
}

fn pack_layout(layout: &SessionLayoutSnapshot, generation: u64) -> FfiSessionLayout {
    FfiSessionLayout {
        generation,
        tabs: layout.tabs.iter().cloned().map(FfiTab::from).collect(),
        panes: layout.panes.iter().cloned().map(FfiPane::from).collect(),
        active_tab_position: layout.active_tab_position,
        active_pane_id: layout.active_pane_id,
        desktop_client_connected: layout.desktop_client_connected,
        desktop_cols: layout.desktop_size.map(|(c, _)| c),
        desktop_rows: layout.desktop_size.map(|(_, r)| r),
        single_pane: layout.single_pane,
        fit: layout.fit,
    }
}
#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiTab {
    pub tab_id: u32,
    pub position: u32,
    pub name: String,
    pub active: bool,
    pub viewport_cols: u16,
    pub viewport_rows: u16,
    pub tiled_panes: u32,
    pub floating_panes: u32,
    pub is_shared: bool,
    pub has_bell: bool,
}

impl From<TabEntry> for FfiTab {
    fn from(t: TabEntry) -> Self {
        Self {
            tab_id: t.tab_id,
            position: t.position,
            name: t.name,
            active: t.active,
            viewport_cols: t.viewport_cols,
            viewport_rows: t.viewport_rows,
            tiled_panes: t.tiled_panes,
            floating_panes: t.floating_panes,
            is_shared: !t.other_focused_clients.is_empty(),
            has_bell: t.has_bell,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiAgentStatus {
    Working,
    Waiting,
    Done,
    ExitedOk,
    ExitedError,
    Unknown,
}

impl From<AgentStatus> for FfiAgentStatus {
    fn from(s: AgentStatus) -> Self {
        match s {
            AgentStatus::Working => Self::Working,
            AgentStatus::Waiting => Self::Waiting,
            AgentStatus::Done => Self::Done,
            AgentStatus::ExitedOk => Self::ExitedOk,
            AgentStatus::ExitedError => Self::ExitedError,
            AgentStatus::Unknown => Self::Unknown,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiAgentPreset {
    pub name: String,
    pub cwd: Option<String>,
    pub cmd: Vec<String>,
    pub target_session: String,
    pub creates_session: bool,
}

impl From<AgentPreset> for FfiAgentPreset {
    fn from(p: AgentPreset) -> Self {
        let (target_session, creates_session) = match p.target {
            LaunchTarget::Session(s) => (s, false),
            LaunchTarget::NewSession(s) => (s, true),
        };
        Self {
            name: p.name,
            cwd: p.cwd,
            cmd: p.cmd,
            target_session,
            creates_session,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiDeepLink {
    pub host: String,
    pub session: String,
    pub pane_id: Option<u32>,
}

#[uniffi::export]
pub fn parse_zjm_deep_link(url: String) -> Option<FfiDeepLink> {
    agents::parse_deep_link(&url).map(|DeepLink { host, session, pane_id }| FfiDeepLink {
        host,
        session,
        pane_id,
    })
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiPane {
    pub id: u32,
    pub tab_id: u32,
    pub tab_position: u32,
    pub tab_name: String,
    pub title: String,
    pub command: String,
    pub cwd: String,
    pub x: u16,
    pub y: u16,
    pub frame_cols: u16,
    pub frame_rows: u16,
    pub cols: u16,
    pub rows: u16,
    pub focused: bool,
    pub floating: bool,
    pub exited: bool,
    pub exit_status: Option<i32>,
    pub agent_status: FfiAgentStatus,
}

impl From<PaneEntry> for FfiPane {
    fn from(p: PaneEntry) -> Self {
        let agent_status = agents::classify_pane_status(&p).into();
        Self {
            id: p.id,
            tab_id: p.tab_id,
            tab_position: p.tab_position,
            tab_name: p.tab_name,
            title: p.title,
            command: p.command,
            cwd: p.cwd,
            x: p.x,
            y: p.y,
            frame_cols: p.cols,
            frame_rows: p.rows,
            cols: p.content_cols,
            rows: p.content_rows,
            focused: p.focused,
            floating: p.floating,
            exited: p.exited,
            exit_status: p.exit_status,
            agent_status,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiLinkState {
    Connecting,
    Live,
    Stale,
    Reconnecting,
}

impl From<LinkState> for FfiLinkState {
    fn from(s: LinkState) -> Self {
        match s {
            LinkState::Connecting => Self::Connecting,
            LinkState::Live => Self::Live,
            LinkState::Stale => Self::Stale,
            LinkState::Reconnecting => Self::Reconnecting,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiWakeSignal {
    NetworkPathChanged,
    ForegroundResume,
    ForceReconnect,
}

impl FfiWakeSignal {
    fn into_core(self, resolved_host: Option<String>) -> WakeSignal {
        match self {
            FfiWakeSignal::NetworkPathChanged => WakeSignal::NetworkPathChanged { resolved_host },
            FfiWakeSignal::ForegroundResume => WakeSignal::ForegroundResume { resolved_host },
            FfiWakeSignal::ForceReconnect => WakeSignal::ForceReconnect { resolved_host },
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiMouseEventType {
    Press,
    Release,
    Motion,
}

impl From<FfiMouseEventType> for MouseKind {
    fn from(v: FfiMouseEventType) -> Self {
        match v {
            FfiMouseEventType::Press => Self::Press,
            FfiMouseEventType::Release => Self::Release,
            FfiMouseEventType::Motion => Self::Motion,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiMouseButton {
    Left,
    Middle,
    Right,
}

impl From<FfiMouseButton> for MouseButton {
    fn from(v: FfiMouseButton) -> Self {
        match v {
            FfiMouseButton::Left => Self::Left,
            FfiMouseButton::Middle => Self::Middle,
            FfiMouseButton::Right => Self::Right,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiSpecialKey {
    Esc,
    Tab,
    Enter,
    Backspace,
    Delete,
    Up,
    Down,
    Left,
    Right,
    Home,
    End,
    PageUp,
    PageDown,
}

fn map_special_key(key: FfiSpecialKey) -> (BareKey, &'static [u8]) {
    match key {
        FfiSpecialKey::Esc => (BareKey::Esc, b"\x1b"),
        FfiSpecialKey::Tab => (BareKey::Tab, b"\t"),
        FfiSpecialKey::Enter => (BareKey::Enter, b"\r"),
        FfiSpecialKey::Backspace => (BareKey::Backspace, b"\x7f"),
        FfiSpecialKey::Delete => (BareKey::Delete, b"\x1b[3~"),
        FfiSpecialKey::Up => (BareKey::Up, b"\x1b[A"),
        FfiSpecialKey::Down => (BareKey::Down, b"\x1b[B"),
        FfiSpecialKey::Right => (BareKey::Right, b"\x1b[C"),
        FfiSpecialKey::Left => (BareKey::Left, b"\x1b[D"),
        FfiSpecialKey::Home => (BareKey::Home, b"\x1b[H"),
        FfiSpecialKey::End => (BareKey::End, b"\x1b[F"),
        FfiSpecialKey::PageUp => (BareKey::PageUp, b"\x1b[5~"),
        FfiSpecialKey::PageDown => (BareKey::PageDown, b"\x1b[6~"),
    }
}

fn modifiers_from_mask(mask: u8) -> Vec<KeyModifier> {
    let mut mods = Vec::new();
    if mask & 1 != 0 {
        mods.push(KeyModifier::Ctrl);
    }
    if mask & 2 != 0 {
        mods.push(KeyModifier::Alt);
    }
    if mask & 4 != 0 {
        mods.push(KeyModifier::Shift);
    }
    if mask & 8 != 0 {
        mods.push(KeyModifier::Super);
    }
    mods
}

/// Flat packed grid buffer for zero-overhead FFI rendering (Metal / Compose Canvas).
///
/// Binary layout of `cells_packed` (little-endian, 16 bytes per cell, row-major `rows * cols`):
/// - `[0..4]`  `u32`: `text_offset` into `text_utf8`
/// - `[4..6]`  `u16`: `text_len` (bytes in `text_utf8`; 0 = space)
/// - `[6..8]`  `u16`: `flags` (`attr_flags::*`: bit 0 bold, 1 italic, 2 faint, 3 blink,
///   4 inverse, 5 invisible, 6 strikethrough, 7 overline, 8 underline-single, 9 double,
///   10 curly, 11 wide-lead, 12 wide-tail, 13 hyperlink)
/// - `[8..12]` `u32`: `fg_rgba` (`0xRRGGBBAA`, AA=0xFF)
/// - `[12..16]` `u32`: `bg_rgba` (`0xRRGGBBAA`, AA=0xFF)
#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiGridLink {
    pub uri: String,
    pub row: u16,
    pub start_col: u16,
    pub end_col: u16,
}

impl From<&GridLink> for FfiGridLink {
    fn from(link: &GridLink) -> Self {
        Self {
            uri: link.uri.clone(),
            row: link.row,
            start_col: link.start_col,
            end_col: link.end_col,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct GridBuffer {
    pub generation: u64,
    pub cols: u16,
    pub rows: u16,
    pub default_fg_rgba: u32,
    pub default_bg_rgba: u32,
    pub cursor_visible: bool,
    pub cursor_col: u16,
    pub cursor_row: u16,
    /// True when the active pane currently has terminal mouse tracking enabled.
    pub mouse_reporting: bool,
    pub links: Vec<FfiGridLink>,
    pub cells_packed: Vec<u8>,
    pub text_utf8: Vec<u8>,
}

fn pack_rgba(r: u8, g: u8, b: u8) -> u32 {
    (u32::from(r) << 24) | (u32::from(g) << 16) | (u32::from(b) << 8) | 0xFF
}

pub fn pack_snapshot(snap: &GridSnapshot, generation: u64) -> GridBuffer {
    let cell_count = snap.cells.len();
    let mut cells_packed = Vec::with_capacity(cell_count * 16);
    let mut text_utf8 = Vec::with_capacity(cell_count * 2);

    for cell in &snap.cells {
        let is_blank = cell.text.is_empty() || cell.text == " ";
        let (text_offset, text_len) = if is_blank || (cell.flags & attr_flags::WIDE_TAIL) != 0 {
            (0u32, 0u16)
        } else {
            let offset = text_utf8.len() as u32;
            let bytes = cell.text.as_bytes();
            let len = u16::try_from(bytes.len()).unwrap_or(u16::MAX);
            text_utf8.extend_from_slice(&bytes[..usize::from(len)]);
            (offset, len)
        };
        let fg_rgba = pack_rgba(cell.fg.r, cell.fg.g, cell.fg.b);
        let bg_rgba = pack_rgba(cell.bg.r, cell.bg.g, cell.bg.b);

        cells_packed.extend_from_slice(&text_offset.to_le_bytes());
        cells_packed.extend_from_slice(&text_len.to_le_bytes());
        cells_packed.extend_from_slice(&cell.flags.to_le_bytes());
        cells_packed.extend_from_slice(&fg_rgba.to_le_bytes());
        cells_packed.extend_from_slice(&bg_rgba.to_le_bytes());
    }

    let (cursor_visible, cursor_col, cursor_row) = match snap.cursor {
        Some(c) => (c.visible, c.col, c.row),
        None => (false, 0, 0),
    };

    GridBuffer {
        generation,
        cols: snap.cols,
        rows: snap.rows,
        default_fg_rgba: pack_rgba(snap.default_fg.r, snap.default_fg.g, snap.default_fg.b),
        default_bg_rgba: pack_rgba(snap.default_bg.r, snap.default_bg.g, snap.default_bg.b),
        cursor_visible,
        cursor_col,
        cursor_row,
        mouse_reporting: snap.mouse_tracking,
        links: snap.links.iter().map(FfiGridLink::from).collect(),
        cells_packed,
        text_utf8,
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct HostSnapshot {
    pub host_key_sha256: Option<String>,
    pub sessions: Vec<FfiSession>,
}

/// Control connection to a single tailnet host for discovery and launching panes.
#[derive(uniffi::Object)]
pub struct HostClient {
    config: Arc<Mutex<HostConfig>>,
    ssh: SharedSshPool,
}

impl HostClient {
    fn config_snapshot(&self) -> HostConfig {
        self.config
            .lock()
            .expect("HostClient config mutex poisoned")
            .clone()
    }

    /// Acquire or establish a shared `Arc<SshClient>`, releasing the pool lock before returning
    /// so concurrent SSH channels (`list_tabs`, `list_panes`, `DriveHandle`) never serialize.
    async fn ensure_connected(&self) -> Result<(Arc<SshClient>, HostConfig), FfiError> {
        let cfg = self.config_snapshot();
        {
            let guard = self.ssh.lock().await;
            if let Some(client) = &*guard {
                if !client.is_closed() {
                    return Ok((Arc::clone(client), cfg));
                }
            }
        }
        let mut guard = self.ssh.lock().await;
        if let Some(client) = &*guard {
            if !client.is_closed() {
                return Ok((Arc::clone(client), cfg));
            }
        }
        let client = Arc::new(SshClient::connect(cfg.to_connect_opts()).await?);
        *guard = Some(Arc::clone(&client));
        Ok((client, cfg))
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl HostClient {
    #[uniffi::constructor]
    pub fn new(config: HostConfig) -> Arc<Self> {
        Arc::new(Self {
            config: Arc::new(Mutex::new(config)),
            ssh: Arc::new(AsyncMutex::new(None)),
        })
    }

    /// Update the resolved target host/IP (e.g. after LAN ↔ Tailscale roaming).
    /// Drops the pooled SSH connection if the target changed.
    pub async fn update_resolved_host(&self, resolved_host: String) {
        let changed = {
            let mut cfg = self
                .config
                .lock()
                .expect("HostClient config mutex poisoned");
            if !resolved_host.is_empty() && cfg.host != resolved_host {
                cfg.host = resolved_host;
                true
            } else {
                false
            }
        };
        if changed {
            let mut guard = self.ssh.lock().await;
            guard.take();
        }
    }

    /// Update the TOFU pinned host key and drop any stale cached SSH connection.
    pub async fn update_expected_host_key(&self, expected_host_key_sha256: Option<String>) {
        {
            let mut cfg = self
                .config
                .lock()
                .expect("HostClient config mutex poisoned");
            cfg.expected_host_key_sha256 = expected_host_key_sha256;
        }
        let mut guard = self.ssh.lock().await;
        guard.take();
    }

    /// Connect (or reuse existing SSH connection) and return observed host-key SHA-256 fingerprint.
    pub async fn connect(&self) -> Result<Option<String>, FfiError> {
        let (client, _) = self.ensure_connected().await?;
        Ok(client.server_host_key_sha256().map(str::to_owned))
    }

    /// Auto-discover both Zellij and Tmux sessions in a single SSH round-trip.
    pub async fn list_sessions(&self) -> Result<HostSnapshot, FfiError> {
        let (client, cfg) = self.ensure_connected().await?;
        let fp = client.server_host_key_sha256().map(str::to_owned);
        let sessions = discovery::list_all_sessions(&client, cfg.sock_dir.as_deref())
            .await
            .map_err(|e| FfiError::Discovery { msg: e.to_string() })?;
        Ok(HostSnapshot {
            host_key_sha256: fp,
            sessions: sessions.into_iter().map(FfiSession::from).collect(),
        })
    }

    pub async fn create_session(&self, name: String, mux: FfiMuxKind) -> Result<(), FfiError> {
        let (client, cfg) = self.ensure_connected().await?;
        match MuxKind::from(mux) {
            MuxKind::Zellij => {
                discovery::create_zellij_session(&client, cfg.sock_dir.as_deref(), &name).await
            }
            MuxKind::Tmux => tmux::create_session(&client, &name).await,
        }
        .map_err(|e| FfiError::Action { msg: e.to_string() })
    }

    pub async fn list_tabs(
        &self,
        session: String,
        mux: FfiMuxKind,
    ) -> Result<Vec<FfiTab>, FfiError> {
        let (client, cfg) = self.ensure_connected().await?;
        let tabs = match MuxKind::from(mux) {
            MuxKind::Zellij => discovery::list_tabs(&client, cfg.sock_dir.as_deref(), &session).await,
            MuxKind::Tmux => tmux::list_windows(&client, &session).await,
        }
        .map_err(|e| FfiError::Discovery { msg: e.to_string() })?;
        Ok(tabs.into_iter().map(FfiTab::from).collect())
    }

    pub async fn list_panes(
        &self,
        session: String,
        mux: FfiMuxKind,
        fast: bool,
    ) -> Result<Vec<FfiPane>, FfiError> {
        let (client, cfg) = self.ensure_connected().await?;
        let panes = match MuxKind::from(mux) {
            MuxKind::Zellij => {
                if fast {
                    discovery::list_panes_fast(&client, cfg.sock_dir.as_deref(), &session).await
                } else {
                    discovery::list_panes(&client, cfg.sock_dir.as_deref(), &session).await
                }
            }
            MuxKind::Tmux => tmux::list_panes(&client, &session).await,
        }
        .map_err(|e| FfiError::Discovery { msg: e.to_string() })?;
        Ok(panes.into_iter().map(FfiPane::from).collect())
    }

    /// Fetch short plain-text screen previews (last `max_lines` non-empty lines) for the given pane IDs.
    /// Used by the Exposé-style pane selector overlay when switching tabs.
    pub async fn fetch_pane_previews(
        &self,
        session: String,
        mux: FfiMuxKind,
        pane_ids: Vec<u32>,
        max_lines: u16,
    ) -> Result<std::collections::HashMap<u32, String>, FfiError> {
        let (client, cfg) = self.ensure_connected().await?;
        let lines = usize::from(max_lines.max(1));
        match MuxKind::from(mux) {
            MuxKind::Zellij => {
                discovery::dump_pane_previews(
                    &client,
                    cfg.sock_dir.as_deref(),
                    &session,
                    &pane_ids,
                    lines,
                )
                .await
            }
            MuxKind::Tmux => tmux::capture_pane_previews(&client, &pane_ids, lines).await,
        }
        .map_err(|e| FfiError::Discovery { msg: e.to_string() })
    }

    pub async fn run_command(
        &self,
        session: String,
        mux: FfiMuxKind,
        name: Option<String>,
        cwd: Option<String>,
        command: Vec<String>,
    ) -> Result<(), FfiError> {
        let (client, cfg) = self.ensure_connected().await?;
        match MuxKind::from(mux) {
            MuxKind::Zellij => {
                discovery::run_command(
                    &client,
                    cfg.sock_dir.as_deref(),
                    &session,
                    name.as_deref(),
                    cwd.as_deref(),
                    &command,
                )
                .await
            }
            MuxKind::Tmux => {
                tmux::run_command(
                    &client,
                    &session,
                    name.as_deref(),
                    cwd.as_deref(),
                    &command,
                )
                .await
            }
        }
        .map_err(|e| FfiError::Discovery { msg: e.to_string() })
    }

    pub async fn list_presets(&self) -> Result<Vec<FfiAgentPreset>, FfiError> {
        let (client, _) = self.ensure_connected().await?;
        let presets = agents::load_remote_presets(&client)
            .await
            .map_err(|e| FfiError::Discovery { msg: e.to_string() })?;
        Ok(presets.into_iter().map(FfiAgentPreset::from).collect())
    }

    pub async fn launch_preset(
        &self,
        preset: FfiAgentPreset,
        session_override: Option<String>,
        mux: FfiMuxKind,
    ) -> Result<String, FfiError> {
        let (client, cfg) = self.ensure_connected().await?;
        let target = if preset.creates_session {
            LaunchTarget::NewSession(preset.target_session)
        } else {
            LaunchTarget::Session(preset.target_session)
        };
        let p = AgentPreset {
            name: preset.name,
            cwd: preset.cwd,
            cmd: preset.cmd,
            target,
        };
        agents::launch_preset_in_mux(
            &client,
            cfg.sock_dir.as_deref(),
            &p,
            session_override.as_deref(),
            mux.into(),
        )
        .await
        .map_err(|e| FfiError::Action { msg: e.to_string() })
    }

    pub async fn write_chars_to_pane(
        &self,
        session: String,
        pane_id: u32,
        chars: String,
    ) -> Result<(), FfiError> {
        let (client, cfg) = self.ensure_connected().await?;
        actions::send_action(
            &client,
            cfg.sock_dir.as_deref(),
            &session,
            pane_id,
            &PaneAction::WriteChars(chars),
        )
        .await
        .map_err(|e| FfiError::Action { msg: e.to_string() })
    }

    pub async fn scroll_pane(
        &self,
        session: String,
        pane_id: u32,
        lines_delta: i32,
    ) -> Result<(), FfiError> {
        let (client, cfg) = self.ensure_connected().await?;
        let action = if lines_delta > 0 {
            PaneAction::HalfPageUp
        } else {
            PaneAction::HalfPageDown
        };
        actions::send_action(
            &client,
            cfg.sock_dir.as_deref(),
            &session,
            pane_id,
            &action,
        )
        .await
        .map_err(|e| FfiError::Action { msg: e.to_string() })
    }

    pub async fn focus_pane(&self, session: String, pane_id: u32) -> Result<(), FfiError> {
        let (client, cfg) = self.ensure_connected().await?;
        actions::send_action(
            &client,
            cfg.sock_dir.as_deref(),
            &session,
            pane_id,
            &PaneAction::Focus,
        )
        .await
        .map_err(|e| FfiError::Action { msg: e.to_string() })
    }

    pub async fn move_focus(&self, session: String, direction: u8) -> Result<(), FfiError> {
        let (client, cfg) = self.ensure_connected().await?;
        let dir = match direction {
            0 => NavDir::Left,
            1 => NavDir::Right,
            2 => NavDir::Up,
            _ => NavDir::Down,
        };
        actions::send_action(
            &client,
            cfg.sock_dir.as_deref(),
            &session,
            0,
            &PaneAction::MoveFocus(dir),
        )
        .await
        .map_err(|e| FfiError::Action { msg: e.to_string() })
    }

    /// Open a unified `DriveHandle` sharing this `HostClient`'s pooled SSH connection.
    #[allow(clippy::too_many_arguments)]
    pub fn open_drive(
        &self,
        session: String,
        mux: FfiMuxKind,
        cols: u16,
        rows: u16,
        tab_position: Option<u32>,
        pane_id: Option<u32>,
        single_pane: bool,
    ) -> Arc<DriveHandle> {
        DriveHandle::start_with_pool(
            self.config_snapshot(),
            Some(Arc::clone(&self.ssh)),
            session,
            mux,
            cols,
            rows,
            tab_position,
            pane_id,
            single_pane,
        )
    }
    pub async fn disconnect(&self) {
        let mut guard = self.ssh.lock().await;
        if let Some(client) = guard.take() {
            let _ = client.disconnect().await;
        }
    }

    /// Upload raw bytes (e.g. photo/screenshot from iOS PhotosPicker) to `~/.cache/zj-mobile/uploads/<filename>`
    /// over SSH and return the resolved remote path so it can be pasted into a coding agent prompt.
    pub async fn upload_file(&self, filename: String, data: Vec<u8>) -> Result<String, FfiError> {
        let (client, _) = self.ensure_connected().await?;
        client.upload_file(&filename, &data).await.map_err(Into::into)
    }

    /// Download raw bytes of a remote file over SSH (expanding leading `~/`, capped at `max_bytes`)
    /// for in-app image preview.
    pub async fn download_file(
        &self,
        remote_path: String,
        max_bytes: u64,
    ) -> Result<Vec<u8>, FfiError> {
        let (client, _) = self.ensure_connected().await?;
        client
            .download_file(&remote_path, max_bytes as usize)
            .await
            .map_err(Into::into)
    }
}

fn nav_dir_from_u8(dir: u8) -> NavDir {
    match dir {
        0 => NavDir::Left,
        1 => NavDir::Right,
        2 => NavDir::Up,
        _ => NavDir::Down,
    }
}

enum DriveCmd {
    Resize { cols: u16, rows: u16 },
    SendText(String),
    PasteText(String),
    SendChar { ch: char, mod_mask: u8 },
    SendSpecial { key: FfiSpecialKey, mod_mask: u8 },
    FocusPane(u32),
    FocusTab { tab_position: u32, tab_id: u32 },
    NewPane { direction: Option<u8>, name: Option<String> },
    ClosePane(u32),
    RenamePane { pane_id: u32, name: String },
    NewTab { name: Option<String> },
    CloseTab(u32),
    RenameTab { tab_id: u32, name: String },
    SetViewPrefs { single_pane: bool, fit: bool },
    RefreshLayout,
    FocusGuestSession,
    FocusHostSession,
    ToggleHostFullscreen,
    SendMouse {
        event_type: FfiMouseEventType,
        button: FfiMouseButton,
        col: u16,
        row: u16,
        mod_mask: u8,
    },
    ScrollLines {
        lines: i32,
        col: Option<u16>,
        row: Option<u16>,
    },
    ScrollToBottom,
}

struct DriveSharedState {
    link_state: FfiLinkState,
    last_error: Option<String>,
    closed: bool,
    latest_snapshot: Option<GridSnapshot>,
    latest_layout: Option<FfiSessionLayout>,
    local_echo: LocalEcho,
    clipboard_queue: Vec<String>,
}

/// Poll-based unified Drive handle supporting both Zellij and Tmux with input queue,
/// local echo prediction, OSC 52 clipboard, dynamic resize, and native tab/pane CRUD.
#[derive(uniffi::Object)]
pub struct DriveHandle {
    state: Arc<Mutex<DriveSharedState>>,
    generation: Arc<AtomicU64>,
    layout_generation: Arc<AtomicU64>,
    wake_tx: mpsc::UnboundedSender<WakeSignal>,
    cmd_tx: mpsc::UnboundedSender<DriveCmd>,
    task: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

#[uniffi::export]
impl DriveHandle {
    #[uniffi::constructor]
    #[allow(clippy::too_many_arguments)]
    pub fn start(
        config: HostConfig,
        session: String,
        mux: FfiMuxKind,
        cols: u16,
        rows: u16,
        tab_position: Option<u32>,
        pane_id: Option<u32>,
        single_pane: bool,
    ) -> Arc<Self> {
        Self::start_with_pool(
            config,
            None,
            session,
            mux,
            cols,
            rows,
            tab_position,
            pane_id,
            single_pane,
        )
    }

    pub fn generation(&self) -> u64 {
        self.generation.load(Ordering::Acquire)
    }

    pub fn layout_generation(&self) -> u64 {
        self.layout_generation.load(Ordering::Acquire)
    }

    pub fn layout_snapshot(&self) -> Option<FfiSessionLayout> {
        self.state.lock().ok().and_then(|s| s.latest_layout.clone())
    }

    pub fn link_state(&self) -> FfiLinkState {
        self.state
            .lock()
            .map(|s| s.link_state)
            .unwrap_or(FfiLinkState::Stale)
    }

    pub fn last_error(&self) -> Option<String> {
        self.state.lock().ok().and_then(|s| s.last_error.clone())
    }

    pub fn is_closed(&self) -> bool {
        self.state.lock().map(|s| s.closed).unwrap_or(true)
    }

    pub fn poll_grid(&self, last_seen_gen: u64) -> Option<GridBuffer> {
        let cur_gen = self.generation.load(Ordering::Acquire);
        if cur_gen <= last_seen_gen {
            return None;
        }
        let guard = self.state.lock().ok()?;
        let snap = guard.latest_snapshot.as_ref()?;
        Some(pack_snapshot(snap, self.generation.load(Ordering::Acquire)))
    }

    /// Pop the next OSC 52 clipboard write received from the terminal, if any.
    pub fn take_clipboard_text(&self) -> Option<String> {
        let mut s = self.state.lock().ok()?;
        if s.clipboard_queue.is_empty() {
            None
        } else {
            Some(s.clipboard_queue.remove(0))
        }
    }

    /// Copy plain text of the current viewport (used by native selection / "Copy Screen").
    pub fn viewport_plain_text(&self) -> String {
        self.state
            .lock()
            .ok()
            .and_then(|s| s.latest_snapshot.as_ref().map(GridSnapshot::plain_text))
            .unwrap_or_default()
    }

    pub fn resize(&self, cols: u16, rows: u16) {
        let _ = self.cmd_tx.send(DriveCmd::Resize { cols, rows });
    }

    pub fn send_text(&self, text: String) {
        self.apply_local_echo(&text);

        let _ = self.cmd_tx.send(DriveCmd::SendText(text));
    }
    /// Paste text atomically with immediate local echo for single-line pastes and
    /// bracketed-paste protection for multi-line pastes.
    pub fn paste_text(&self, text: String) {
        if !text.contains('\n') && !text.contains('\r') && text.len() <= 256 {
            self.apply_local_echo(&text);
        }
        let _ = self.cmd_tx.send(DriveCmd::PasteText(text));
    }
    pub fn send_char(&self, ch: String, mod_mask: u8) {
        if let Some(c) = ch.chars().next() {
            if mod_mask == 0 {
                self.apply_local_echo(&ch);
            } else {
                self.clear_local_echo();
            }
            let _ = self.cmd_tx.send(DriveCmd::SendChar { ch: c, mod_mask });
        }
    }

    pub fn send_special_key(&self, key: FfiSpecialKey, mod_mask: u8) {
        if mod_mask == 0 && key == FfiSpecialKey::Backspace {
            self.apply_local_echo("\x7f");
        } else {
            self.clear_local_echo();
        }
        let _ = self.cmd_tx.send(DriveCmd::SendSpecial { key, mod_mask });
    }

    pub fn focus_pane(&self, pane_id: u32) {
        self.clear_local_echo();
        let _ = self.cmd_tx.send(DriveCmd::FocusPane(pane_id));
    }

    pub fn focus_tab(&self, tab_position: u32, tab_id: u32) {
        self.clear_local_echo();
        let _ = self.cmd_tx.send(DriveCmd::FocusTab {
            tab_position,
            tab_id,
        });
    }

    pub fn new_pane(&self, direction: Option<u8>, name: Option<String>) {
        let _ = self.cmd_tx.send(DriveCmd::NewPane { direction, name });
    }

    pub fn close_pane(&self, pane_id: u32) {
        let _ = self.cmd_tx.send(DriveCmd::ClosePane(pane_id));
    }

    pub fn rename_pane(&self, pane_id: u32, name: String) {
        let _ = self.cmd_tx.send(DriveCmd::RenamePane { pane_id, name });
    }

    pub fn new_tab(&self, name: Option<String>) {
        let _ = self.cmd_tx.send(DriveCmd::NewTab { name });
    }

    pub fn close_tab(&self, tab_id: u32) {
        let _ = self.cmd_tx.send(DriveCmd::CloseTab(tab_id));
    }

    pub fn rename_tab(&self, tab_id: u32, name: String) {
        let _ = self.cmd_tx.send(DriveCmd::RenameTab { tab_id, name });
    }

    pub fn set_view_prefs(&self, single_pane: bool, fit: bool) {
        let _ = self
            .cmd_tx
            .send(DriveCmd::SetViewPrefs { single_pane, fit });
    }

    pub fn refresh_layout(&self) {
        let _ = self.cmd_tx.send(DriveCmd::RefreshLayout);
    }

    pub fn focus_guest_session(&self) {
        let _ = self.cmd_tx.send(DriveCmd::FocusGuestSession);
    }

    pub fn focus_host_session(&self) {
        let _ = self.cmd_tx.send(DriveCmd::FocusHostSession);
    }

    pub fn toggle_host_fullscreen(&self) {
        let _ = self.cmd_tx.send(DriveCmd::ToggleHostFullscreen);
    }

    /// True when the latest rendered frame reports an active terminal mouse tracking mode.
    pub fn mouse_reporting(&self) -> bool {
        self.state
            .lock()
            .ok()
            .and_then(|s| s.latest_snapshot.as_ref().map(|snap| snap.mouse_tracking))
            .unwrap_or(false)
    }

    /// Send a terminal mouse event at 0-based `(col, row)` viewport cell coordinates.
    pub fn send_mouse(
        &self,
        event_type: FfiMouseEventType,
        button: FfiMouseButton,
        col: u16,
        row: u16,
        mod_mask: u8,
    ) {
        let _ = self.cmd_tx.send(DriveCmd::SendMouse {
            event_type,
            button,
            col,
            row,
            mod_mask,
        });
    }

    /// Scroll the pane at optional 0-based `(col, row)` viewport cell coordinates by `lines`
    /// (> 0 = up into scrollback, < 0 = down toward live).
    pub fn scroll_lines(&self, lines: i32, col: Option<u16>, row: Option<u16>) {
        let _ = self
            .cmd_tx
            .send(DriveCmd::ScrollLines { lines, col, row });
    }

    /// Snap the active pane back to the live bottom of scrollback.
    pub fn scroll_to_bottom(&self) {
        let _ = self.cmd_tx.send(DriveCmd::ScrollToBottom);
    }

    pub fn wake(&self, signal: FfiWakeSignal) {
        let _ = self.wake_tx.send(signal.into_core(None));
    }

    pub fn wake_with_host(&self, signal: FfiWakeSignal, resolved_host: Option<String>) {
        let _ = self.wake_tx.send(signal.into_core(resolved_host));
    }

    pub fn stop(&self) {
        if let Ok(mut guard) = self.task.lock() {
            if let Some(h) = guard.take() {
                h.abort();
            }
        }
        if let Ok(mut s) = self.state.lock() {
            s.closed = true;
        }
    }
}

impl DriveHandle {
    #[allow(clippy::too_many_arguments)]
    fn start_with_pool(
        config: HostConfig,
        pool: Option<SharedSshPool>,
        session: String,
        mux: FfiMuxKind,
        cols: u16,
        rows: u16,
        tab_position: Option<u32>,
        pane_id: Option<u32>,
        single_pane: bool,
    ) -> Arc<Self> {
        let mut opts = DriveOpts::new(cols, rows);
        opts.tab_position_to_focus = tab_position;
        opts.pane_to_focus = pane_id.map(|id| (id, false));
        opts.single_pane = single_pane;
        opts.fit = true;

        let mut rd = ResilientDrive::new(
            config.to_connect_opts(),
            config.sock_dir,
            session,
            opts,
            ResiliencePolicy::default(),
        )
        .with_mux(mux.into());
        if let Some(pool) = pool {
            rd = rd.with_shared_pool(pool);
        }
        let wake_tx = rd.wake_handle();
        let (cmd_tx, mut cmd_rx) = mpsc::unbounded_channel::<DriveCmd>();
        let state = Arc::new(Mutex::new(DriveSharedState {
            link_state: FfiLinkState::Connecting,
            last_error: None,
            closed: false,
            latest_snapshot: None,
            latest_layout: None,
            local_echo: LocalEcho::new(),
            clipboard_queue: Vec::new(),
        }));
        let generation = Arc::new(AtomicU64::new(0));
        let layout_generation = Arc::new(AtomicU64::new(0));

        let state_bg = Arc::clone(&state);
        let gen_bg = Arc::clone(&generation);
        let layout_gen_bg = Arc::clone(&layout_generation);
        let handle = FFI_RUNTIME.spawn(async move {
            loop {
                tokio::select! {
                    ev = rd.next_event() => {
                        let Some(ev) = ev else { break };
                        match ev {
                            ResilientDriveEvent::State(tr) => {
                                if let Ok(mut s) = state_bg.lock() {
                                    s.link_state = tr.to.into();
                                }
                            }
                            ResilientDriveEvent::Frame {
                                mut snapshot,
                                clipboard_writes,
                                ..
                            } => {
                                if let Ok(mut s) = state_bg.lock() {
                                    s.local_echo.reconcile(&mut snapshot);
                                    s.latest_snapshot = Some(snapshot);
                                    s.last_error = None;
                                    if !clipboard_writes.is_empty() {
                                        s.clipboard_queue.extend(clipboard_writes);
                                    }
                                    gen_bg.fetch_add(1, Ordering::Release);
                                }
                            }
                            ResilientDriveEvent::ClipboardWrite(writes) => {
                                if !writes.is_empty() {
                                    if let Ok(mut s) = state_bg.lock() {
                                        s.clipboard_queue.extend(writes);
                                    }
                                }
                            }
                            ResilientDriveEvent::LayoutChanged(layout) => {
                                let next_layout_gen =
                                    layout_gen_bg.fetch_add(1, Ordering::AcqRel) + 1;
                                let packed = pack_layout(&layout, next_layout_gen);
                                if let Ok(mut s) = state_bg.lock() {
                                    s.latest_layout = Some(packed);
                                }
                            }
                            ResilientDriveEvent::Error(err) => {
                                if let Ok(mut s) = state_bg.lock() {
                                    s.last_error = Some(err);
                                }
                            }
                        }
                    }
                    cmd = cmd_rx.recv() => {
                        let Some(cmd) = cmd else { break };
                        let res = match cmd {
                            DriveCmd::Resize { cols, rows } => rd.resize(cols, rows).await,
                            DriveCmd::SendText(text) => rd.send_text(&text).await,
                            DriveCmd::PasteText(text) => rd.paste_text(&text).await,
                            DriveCmd::SendChar { ch, mod_mask } => {
                                let mods = modifiers_from_mask(mod_mask);
                                rd.send_char(ch, &mods).await
                            }
                            DriveCmd::SendSpecial { key, mod_mask } => {
                                let (bare, raw) = map_special_key(key);
                                let mods = modifiers_from_mask(mod_mask);
                                rd.send_bare_key(bare, &mods, raw).await
                            }
                            DriveCmd::FocusPane(pane_id) => rd.focus_pane(pane_id).await,
                            DriveCmd::FocusTab { tab_position, tab_id } => {
                                rd.focus_tab(tab_position, tab_id).await
                            }
                            DriveCmd::NewPane { direction, name } => {
                                rd.new_pane(direction.map(nav_dir_from_u8), name).await
                            }
                            DriveCmd::ClosePane(pane_id) => rd.close_pane(pane_id).await,
                            DriveCmd::RenamePane { pane_id, name } => {
                                rd.rename_pane(pane_id, name).await
                            }
                            DriveCmd::NewTab { name } => rd.new_tab(name).await,
                            DriveCmd::CloseTab(tab_id) => rd.close_tab(tab_id).await,
                            DriveCmd::RenameTab { tab_id, name } => {
                                rd.rename_tab(tab_id, name).await
                            }
                            DriveCmd::SetViewPrefs { single_pane, fit } => {
                                rd.set_view_prefs(single_pane, fit).await
                            }
                            DriveCmd::RefreshLayout => {
                                rd.refresh_layout().await;
                                Ok(())
                            }
                            DriveCmd::FocusGuestSession => rd.focus_guest_session().await,
                            DriveCmd::FocusHostSession => rd.focus_host_session().await,
                            DriveCmd::ToggleHostFullscreen => rd.toggle_host_fullscreen().await,
                            DriveCmd::SendMouse {
                                event_type,
                                button,
                                col,
                                row,
                                mod_mask,
                            } => {
                                rd.send_mouse_event(
                                    event_type.into(),
                                    button.into(),
                                    col,
                                    row,
                                    mod_mask,
                                )
                                .await
                            }
                            DriveCmd::ScrollLines { lines, col, row } => {
                                rd.scroll_lines(lines, col, row).await
                            }
                            DriveCmd::ScrollToBottom => rd.scroll_to_bottom().await,
                        };
                        if let Err(err) = res {
                            if let Ok(mut s) = state_bg.lock() {
                                s.last_error = Some(err.to_string());
                            }
                        }
                    }
                }
            }
            if let Ok(mut s) = state_bg.lock() {
                s.closed = true;
            }
        });

        Arc::new(Self {
            state,
            generation,
            layout_generation,
            wake_tx,
            cmd_tx,
            task: Mutex::new(Some(handle)),
        })
    }
    fn clear_local_echo(&self) {
        if let Ok(mut s) = self.state.lock() {
            s.local_echo.clear();
        }
    }

    fn apply_local_echo(&self, text: &str) {
        if let Ok(mut s) = self.state.lock() {
            let DriveSharedState {
                latest_snapshot,
                local_echo,
                ..
            } = &mut *s;
            if let Some(snap) = latest_snapshot.as_mut() {
                if local_echo.predict(snap, text) {
                    self.generation.fetch_add(1, Ordering::Release);
                }
            }
        }
    }
}

impl Drop for DriveHandle {
    fn drop(&mut self) {
        self.stop();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use zjm_core::term::{CellSnapshot, CursorSnapshot, RgbColor};

    #[test]
    fn pack_snapshot_encodes_16_byte_cells_and_utf8_table() {
        let snap = GridSnapshot {
            cols: 2,
            rows: 1,
            default_fg: RgbColor { r: 220, g: 220, b: 220 },
            default_bg: RgbColor { r: 20, g: 22, b: 28 },
            cursor: Some(CursorSnapshot {
                col: 1,
                row: 0,
                visible: true,
            }),
            mouse_tracking: true,
            links: vec![GridLink {
                uri: "https://example.com".into(),
                row: 0,
                start_col: 0,
                end_col: 0,
            }],
            cells: vec![
                CellSnapshot {
                    text: "A".into(),
                    fg: RgbColor { r: 255, g: 128, b: 0 },
                    bg: RgbColor { r: 10, g: 20, b: 30 },
                    flags: attr_flags::BOLD,
                },
                CellSnapshot {
                    text: " ".into(),
                    fg: RgbColor { r: 220, g: 220, b: 220 },
                    bg: RgbColor { r: 20, g: 22, b: 28 },
                    flags: 0,
                },
            ],
        };

        let buf = pack_snapshot(&snap, 42);
        assert_eq!(buf.generation, 42);
        assert_eq!(buf.cells_packed.len(), 32);
        assert_eq!(buf.text_utf8, b"A");
        // Cell 0: offset 0, len 1, flags BOLD, fg 0xFF8000FF, bg 0x0A141EFF
        assert_eq!(u32::from_le_bytes(buf.cells_packed[0..4].try_into().unwrap()), 0);
        assert_eq!(u16::from_le_bytes(buf.cells_packed[4..6].try_into().unwrap()), 1);
        assert_eq!(u16::from_le_bytes(buf.cells_packed[6..8].try_into().unwrap()), attr_flags::BOLD);
        assert_eq!(u32::from_le_bytes(buf.cells_packed[8..12].try_into().unwrap()), 0xFF80_00FF);
        assert_eq!(u32::from_le_bytes(buf.cells_packed[12..16].try_into().unwrap()), 0x0A14_1EFF);
        // Cell 1 (space): len 0
        assert_eq!(u16::from_le_bytes(buf.cells_packed[20..22].try_into().unwrap()), 0);
        assert_eq!(buf.links.len(), 1);
        assert_eq!(buf.links[0].uri, "https://example.com");
    }

    #[test]
    fn generate_ed25519_keypair_round_trips() {
        let kp = generate_ed25519_keypair("zjm-test".into()).expect("keygen");
        assert!(kp.private_key_openssh.contains("BEGIN OPENSSH PRIVATE KEY"));
        assert!(kp.public_key_openssh.starts_with("ssh-ed25519 "));
        assert!(kp.fingerprint_sha256.starts_with("SHA256:"));
    }

    #[test]
    fn pack_layout_preserves_tabs_panes_and_view_prefs() {
        let layout = SessionLayoutSnapshot {
            tabs: vec![TabEntry {
                tab_id: 7,
                position: 0,
                name: "main".into(),
                active: true,
                viewport_cols: 120,
                viewport_rows: 40,
                display_cols: 120,
                display_rows: 40,
                tiled_panes: 2,
                floating_panes: 0,
                other_focused_clients: vec![1],
                has_bell: false,
            }],
            panes: vec![PaneEntry {
                id: 12,
                tab_id: 7,
                tab_position: 0,
                tab_name: "main".into(),
                title: "working: claude".into(),
                command: "claude".into(),
                cwd: "/tmp".into(),
                x: 60,
                y: 0,
                cols: 60,
                rows: 24,
                content_cols: 60,
                content_rows: 24,
                focused: true,
                floating: false,
                fullscreen: true,
                exited: false,
                exit_status: None,
                suppressed: false,
                cursor: Some((0, 0)),
            }],
            active_tab_position: 0,
            active_pane_id: Some(12),
            desktop_client_connected: true,
            desktop_size: Some((120, 40)),
            single_pane: true,
            fit: false,
            tab_ids_authoritative: true,
        };
        let packed = pack_layout(&layout, 9);
        assert_eq!(packed.generation, 9);
        assert_eq!(packed.tabs.len(), 1);
        assert_eq!(packed.panes.len(), 1);
        assert_eq!(packed.active_pane_id, Some(12));
        assert!(packed.desktop_client_connected);
        assert_eq!((packed.desktop_cols, packed.desktop_rows), (Some(120), Some(40)));
        assert!(packed.single_pane && !packed.fit);
        assert_eq!(packed.panes[0].agent_status, FfiAgentStatus::Working);
        assert_eq!(
            (
                packed.panes[0].x,
                packed.panes[0].y,
                packed.panes[0].frame_cols,
                packed.panes[0].frame_rows
            ),
            (60, 0, 60, 24)
        );
    }
}
