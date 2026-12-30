//! Tmux discovery, session/pane actions, and `tmux -CC` control-mode driver.
//!
//! No host-side daemon or install beyond `tmux` is required: control mode runs over a standard
//! streaming SSH exec channel (`tmux -CC attach-session -t <session>`), decodes `%output` octal
//! escapes directly into `libghostty-vt` (`TerminalActor`), encodes keyboard input via
//! `send-keys -H`, and exposes first-class window (tab) and pane CRUD.

use std::collections::VecDeque;

use russh::client::Msg;
use russh::ChannelStream;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tracing::debug;

use crate::actions::NavDir;
use crate::discovery::{shell_quote, DiscoveryError, PaneEntry, TabEntry};
use crate::drive::{
    DriveError, DriveEvent, DriveOpts, MouseButton, MouseKind, SessionLayoutSnapshot,
};
use crate::proto::{BareKey, KeyModifier};
use crate::ssh::SshClient;
use crate::term::TerminalActor;
const TMUX_SEP: &str = "|||";

const WINDOWS_FMT: &str =
    "#{window_id}|||#{window_index}|||#{window_name}|||#{window_active}|||#{window_width}|||#{window_height}|||#{window_panes}|||#{window_bell_flag}";

const PANES_FMT: &str = "#{pane_id}|||#{window_id}|||#{window_index}|||#{window_name}|||#{pane_title}|||#{pane_current_command}|||#{pane_current_path}|||#{pane_width}|||#{pane_height}|||#{pane_active}|||#{window_zoomed_flag}|||#{pane_dead}|||#{pane_dead_status}|||#{cursor_x}|||#{cursor_y}|||#{pane_left}|||#{pane_top}";
/// Parse a tmux id like `@3` or `%12` into its integer value.
pub fn parse_tmux_id(raw: &str, prefix: char) -> Option<u32> {
    raw.trim().strip_prefix(prefix)?.parse::<u32>().ok()
}

/// Parse output of `tmux list-windows -t <sess> -F <WINDOWS_FMT>`.
pub fn parse_tmux_windows(stdout: &str) -> Vec<TabEntry> {
    stdout
        .lines()
        .enumerate()
        .filter_map(|(idx, line)| {
            let line = line.trim_end_matches('\r');
            let cols: Vec<&str> = if line.contains(TMUX_SEP) {
                line.split(TMUX_SEP).collect()
            } else {
                line.split('\t').collect()
            };
            if cols.len() < 8 {
                return None;
            }
            let tab_id = parse_tmux_id(cols[0], '@')?;
            // Preserve 0-based position even when `base-index 1` is set in tmux.conf.
            let _window_index: u32 = cols[1].parse().unwrap_or(idx as u32);
            let name = cols[2].to_owned();
            let active = cols[3] == "1";
            let width = cols[4].parse::<u16>().unwrap_or(80);
            let height = cols[5].parse::<u16>().unwrap_or(24);
            let pane_count = cols[6].parse::<u32>().unwrap_or(1);
            let has_bell = cols[7] == "1";
            Some(TabEntry {
                tab_id,
                position: idx as u32,
                name,
                active,
                viewport_cols: width,
                viewport_rows: height,
                display_cols: width,
                display_rows: height,
                tiled_panes: pane_count,
                floating_panes: 0,
                other_focused_clients: Vec::new(),
                has_bell,
            })
        })
        .collect()
}

/// Parse output of `tmux list-panes -s -t <sess> -F <PANES_FMT>`.
/// When `windows` is provided, `tab_position` is mapped to the 0-based index of the matching window
/// so `base-index 1` sessions align cleanly with `TabEntry.position`.
pub fn parse_tmux_panes(stdout: &str, windows: Option<&[TabEntry]>) -> Vec<PaneEntry> {
    stdout
        .lines()
        .filter_map(|line| {
            let line = line.trim_end_matches('\r');
            if line.is_empty() {
                return None;
            }
            let cols: Vec<&str> = if line.contains(TMUX_SEP) {
                line.split(TMUX_SEP).collect()
            } else {
                line.split('\t').collect()
            };
            if cols.len() < 15 {
                return None;
            }
            let id = parse_tmux_id(cols[0], '%')?;
            let tab_id = parse_tmux_id(cols[1], '@')?;
            let raw_win_idx = cols[2].parse::<u32>().unwrap_or(0);
            let tab_position = windows
                .and_then(|ws| ws.iter().find(|w| w.tab_id == tab_id).map(|w| w.position))
                .unwrap_or(raw_win_idx);
            let tab_name = cols[3].to_owned();
            let title = cols[4].to_owned();
            let command = cols[5].to_owned();
            let cwd = cols[6].to_owned();
            let width = cols[7].parse::<u16>().unwrap_or(80);
            let height = cols[8].parse::<u16>().unwrap_or(24);
            let focused = cols[9] == "1";
            let fullscreen = cols[10] == "1";
            let exited = cols[11] == "1";
            let exit_status = if exited {
                cols[12].parse::<i32>().ok()
            } else {
                None
            };
            let cursor = match (cols[13].parse::<u16>(), cols[14].parse::<u16>()) {
                (Ok(x), Ok(y)) => Some((y, x)),
                _ => None,
            };
            let x = cols.get(15).and_then(|s| s.parse::<u16>().ok()).unwrap_or(0);
            let y = cols.get(16).and_then(|s| s.parse::<u16>().ok()).unwrap_or(0);
            Some(PaneEntry {
                id,
                tab_id,
                tab_position,
                tab_name,
                title,
                command,
                cwd,
                x,
                y,
                cols: width,
                rows: height,
                content_cols: width,
                content_rows: height,
                focused,
                floating: false,
                fullscreen,
                exited,
                exit_status,
                suppressed: false,
                cursor,
            })
        })
        .collect()
}

pub async fn list_windows(ssh: &SshClient, session: &str) -> Result<Vec<TabEntry>, DiscoveryError> {
    let cmd = format!(
        "tmux list-windows -t {} -F {}",
        shell_quote(session),
        shell_quote(WINDOWS_FMT)
    );
    let out = ssh.exec(&cmd).await?;
    if out.exit_status != 0 {
        return Err(DiscoveryError::CommandFailed {
            status: out.exit_status,
            stderr: out.stderr.trim().to_owned(),
        });
    }
    Ok(parse_tmux_windows(&out.stdout))
}

pub async fn list_panes(ssh: &SshClient, session: &str) -> Result<Vec<PaneEntry>, DiscoveryError> {
    let (windows, panes) = list_session_layout(ssh, session).await?;
    let _ = windows;
    Ok(panes)
}

pub async fn list_session_layout(
    ssh: &SshClient,
    session: &str,
) -> Result<(Vec<TabEntry>, Vec<PaneEntry>), DiscoveryError> {
    let win_cmd = format!(
        "tmux list-windows -t {} -F {}",
        shell_quote(session),
        shell_quote(WINDOWS_FMT)
    );
    let pane_cmd = format!(
        "tmux list-panes -s -t {} -F {}",
        shell_quote(session),
        shell_quote(PANES_FMT)
    );
    let (win_out, pane_out) = tokio::try_join!(ssh.exec(&win_cmd), ssh.exec(&pane_cmd))?;
    if win_out.exit_status != 0 {
        return Err(DiscoveryError::CommandFailed {
            status: win_out.exit_status,
            stderr: win_out.stderr.trim().to_owned(),
        });
    }
    if pane_out.exit_status != 0 {
        return Err(DiscoveryError::CommandFailed {
            status: pane_out.exit_status,
            stderr: pane_out.stderr.trim().to_owned(),
        });
    }
    let windows = parse_tmux_windows(&win_out.stdout);
    let panes = parse_tmux_panes(&pane_out.stdout, Some(&windows));
    Ok((windows, panes))
}

pub async fn create_session(ssh: &SshClient, name: &str) -> Result<(), DiscoveryError> {
    let cmd = format!("tmux new-session -d -s {}", shell_quote(name));
    let out = ssh.exec(&cmd).await?;
    if out.exit_status != 0 {
        return Err(DiscoveryError::CommandFailed {
            status: out.exit_status,
            stderr: out.stderr.trim().to_owned(),
        });
    }
    Ok(())
}

pub async fn run_command(
    ssh: &SshClient,
    session: &str,
    name: Option<&str>,
    cwd: Option<&str>,
    command: &[String],
) -> Result<(), DiscoveryError> {
    let mut cmd = format!("tmux new-window -t {}", shell_quote(session));
    if let Some(n) = name {
        cmd.push_str(&format!(" -n {}", shell_quote(n)));
    }
    if let Some(dir) = cwd {
        cmd.push_str(&format!(" -c {}", shell_quote(dir)));
    }

    if !command.is_empty() {
        let joined: Vec<String> = command.iter().map(|a| shell_quote(a)).collect();
        cmd.push(' ');
        cmd.push_str(&shell_quote(&joined.join(" ")));
    }
    let out = ssh.exec(&cmd).await?;
    if out.exit_status != 0 {
        return Err(DiscoveryError::CommandFailed {
            status: out.exit_status,
            stderr: out.stderr.trim().to_owned(),
        });
    }
    Ok(())
}
/// Capture short plain-text screen previews for multiple tmux panes in a single batched SSH exec.
pub async fn capture_pane_previews(
    ssh: &SshClient,
    pane_ids: &[u32],
    max_lines: usize,
) -> Result<std::collections::HashMap<u32, String>, DiscoveryError> {
    if pane_ids.is_empty() {
        return Ok(std::collections::HashMap::new());
    }
    let mut script = String::new();
    for &id in pane_ids {
        use std::fmt::Write;
        let _ = write!(
            &mut script,
            "printf '===PANE:{id}===\\n'; tmux capture-pane -p -t %{id} 2>/dev/null || true; printf '\\n'; "
        );
    }
    let cmd = format!("sh -c {}", shell_quote(&script));
    let out = ssh.exec(&cmd).await?;
    Ok(crate::discovery::parse_pane_previews(&out.stdout, max_lines))
}

/// Unescape tmux control-mode `%output` octal sequences (`\NNN`) into `out`.
/// Tmux escapes bytes < 32 and `\` (0o134) as 3-digit octal sequences.
pub fn unescape_tmux_output_into(s: &str, out: &mut Vec<u8>) {
    let bytes = s.as_bytes();
    out.reserve(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'\\' && i + 3 < bytes.len() {
            let d0 = bytes[i + 1];
            let d1 = bytes[i + 2];
            let d2 = bytes[i + 3];
            if (b'0'..=b'7').contains(&d0)
                && (b'0'..=b'7').contains(&d1)
                && (b'0'..=b'7').contains(&d2)
            {
                let val = ((d0 - b'0') << 6) | ((d1 - b'0') << 3) | (d2 - b'0');
                out.push(val);
                i += 4;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
}

pub fn unescape_tmux_output(s: &str) -> Vec<u8> {
    let mut out = Vec::with_capacity(s.len());
    unescape_tmux_output_into(s, &mut out);
    out
}

/// Encode raw bytes as space-separated 2-digit uppercase hex tokens for `tmux send-keys -H`.
pub fn encode_send_keys_hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 3);
    for (idx, b) in bytes.iter().enumerate() {
        if idx > 0 {
            out.push(' ');
        }
        use std::fmt::Write;
        let _ = write!(&mut out, "{b:02X}");
    }
    out
}

/// Encode a character + modifiers into VT bytes suitable for `tmux send-keys -H`.
pub fn encode_char_vt(ch: char, modifiers: &[KeyModifier]) -> Vec<u8> {
    let has_ctrl = modifiers.contains(&KeyModifier::Ctrl);
    let has_alt = modifiers.contains(&KeyModifier::Alt);
    let mut out = Vec::with_capacity(6);
    if has_alt {
        out.push(0x1b);
    }
    if has_ctrl {
        let b = ch as u32;
        if (b'a' as u32..=b'z' as u32).contains(&b) {
            out.push((b - b'a' as u32 + 1) as u8);
        } else if (b'A' as u32..=b'Z' as u32).contains(&b) {
            out.push((b - b'A' as u32 + 1) as u8);
        } else if ch == ' ' || ch == '@' {
            out.push(0x00);
        } else if ch == '[' {
            out.push(0x1b);
        } else if ch == '\\' {
            out.push(0x1c);
        } else if ch == ']' {
            out.push(0x1d);
        } else if ch == '^' {
            out.push(0x1e);
        } else if ch == '_' {
            out.push(0x1f);
        } else {
            let mut buf = [0u8; 4];
            out.extend_from_slice(ch.encode_utf8(&mut buf).as_bytes());
        }
    } else {
        let mut buf = [0u8; 4];
        out.extend_from_slice(ch.encode_utf8(&mut buf).as_bytes());
    }
    out
}

/// Encode a special key + modifiers into VT bytes suitable for `tmux send-keys -H`.
pub fn encode_bare_key_vt(
    bare_key: BareKey,
    modifiers: &[KeyModifier],
    raw_bytes: &[u8],
) -> Vec<u8> {
    let has_shift = modifiers.contains(&KeyModifier::Shift);
    let has_alt = modifiers.contains(&KeyModifier::Alt);
    let has_ctrl = modifiers.contains(&KeyModifier::Ctrl);
    let mod_param = 1
        + u8::from(has_shift)
        + if has_alt { 2 } else { 0 }
        + if has_ctrl { 4 } else { 0 };

    if mod_param > 1 {
        let csi_letter = match bare_key {
            BareKey::Up => Some(b'A'),
            BareKey::Down => Some(b'B'),
            BareKey::Right => Some(b'C'),
            BareKey::Left => Some(b'D'),
            BareKey::Home => Some(b'H'),
            BareKey::End => Some(b'F'),
            _ => None,
        };
        if let Some(letter) = csi_letter {
            return format!("\x1b[1;{mod_param}{}", letter as char).into_bytes();
        }
        let tilde_num = match bare_key {
            BareKey::Delete => Some(3),
            BareKey::PageUp => Some(5),
            BareKey::PageDown => Some(6),
            _ => None,
        };
        if let Some(num) = tilde_num {
            return format!("\x1b[{num};{mod_param}~").into_bytes();
        }
        if bare_key == BareKey::Tab && has_shift {
            return b"\x1b[Z".to_vec();
        }
        if has_alt {
            let mut out = Vec::with_capacity(1 + raw_bytes.len());
            out.push(0x1b);
            out.extend_from_slice(raw_bytes);
            return out;
        }
    }

    if !raw_bytes.is_empty() {
        return raw_bytes.to_vec();
    }
    match bare_key {
        BareKey::Esc => b"\x1b".to_vec(),
        BareKey::Tab => b"\t".to_vec(),
        BareKey::Enter => b"\r".to_vec(),
        BareKey::Backspace => b"\x7f".to_vec(),
        BareKey::Delete => b"\x1b[3~".to_vec(),
        BareKey::Up => b"\x1b[A".to_vec(),
        BareKey::Down => b"\x1b[B".to_vec(),
        BareKey::Right => b"\x1b[C".to_vec(),
        BareKey::Left => b"\x1b[D".to_vec(),
        BareKey::Home => b"\x1b[H".to_vec(),
        BareKey::End => b"\x1b[F".to_vec(),
        BareKey::PageUp => b"\x1b[5~".to_vec(),
        BareKey::PageDown => b"\x1b[6~".to_vec(),
        _ => Vec::new(),
    }
}

/// Encode a mouse event as an SGR (1006) escape sequence (`\x1b[<cb;col+1;row+1M/m`).
/// `mod_mask`: bit 0 = Ctrl (1), bit 1 = Alt (2), bit 2 = Shift (4).
pub fn encode_sgr_mouse(
    kind: MouseKind,
    button: MouseButton,
    col: u16,
    row: u16,
    mod_mask: u8,
) -> Vec<u8> {
    let mut cb: u8 = match button {
        MouseButton::Left => 0,
        MouseButton::Middle => 1,
        MouseButton::Right => 2,
    };
    if mod_mask & 4 != 0 {
        cb |= 4;
    }
    if mod_mask & 2 != 0 {
        cb |= 8;
    }
    if mod_mask & 1 != 0 {
        cb |= 16;
    }
    if kind == MouseKind::Motion {
        cb |= 32;
    }
    let suffix = if kind == MouseKind::Release { 'm' } else { 'M' };
    format!(
        "\x1b[<{cb};{};{}{suffix}",
        u32::from(col) + 1,
        u32::from(row) + 1
    )
    .into_bytes()
}

/// Escape a string as a single tmux control-mode command argument.
fn tmux_quote(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        match ch {
            '\\' | '"' | '$' | '`' => {
                out.push('\\');
                out.push(ch);
            }
            '\n' | '\r' => out.push(' '),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CcLine {
    Begin { ts: u64, num: u64, flags: u64 },
    End { ts: u64, num: u64, flags: u64 },
    Error { ts: u64, num: u64, flags: u64 },
    Output { pane_id: u32, bytes: Vec<u8> },
    LayoutChange,
    WindowChanged,
    Exit,
    Data(String),
}

/// Parse a single stdout line from `tmux -CC`.
pub fn parse_cc_line(raw: &str) -> CcLine {
    let line = raw.trim_end_matches(&['\r', '\n'][..]);
    if let Some(rest) = line.strip_prefix("%begin ") {
        if let Some((ts, num, flags)) = parse_triple_u64(rest) {
            return CcLine::Begin { ts, num, flags };
        }
    } else if let Some(rest) = line.strip_prefix("%end ") {
        if let Some((ts, num, flags)) = parse_triple_u64(rest) {
            return CcLine::End { ts, num, flags };
        }
    } else if let Some(rest) = line.strip_prefix("%error ") {
        if let Some((ts, num, flags)) = parse_triple_u64(rest) {
            return CcLine::Error { ts, num, flags };
        }
    } else if let Some(rest) = line.strip_prefix("%output ") {
        if let Some((pane_tok, payload)) = rest.split_once(' ') {
            if let Some(pane_id) = parse_tmux_id(pane_tok, '%') {
                return CcLine::Output {
                    pane_id,
                    bytes: unescape_tmux_output(payload),
                };
            }
        }
    } else if line.starts_with("%layout-change")
        || line.starts_with("%window-add")
        || line.starts_with("%window-close")
        || line.starts_with("%unlinked-window-add")
        || line.starts_with("%unlinked-window-close")
        || line.starts_with("%window-renamed")
        || line.starts_with("%unlinked-window-renamed")
        || line.starts_with("%pane-mode-changed")
    {
        return CcLine::LayoutChange;
    } else if line.starts_with("%session-window-changed")
        || line.starts_with("%window-pane-changed")
        || line.starts_with("%session-changed")
    {
        return CcLine::WindowChanged;
    } else if line == "%exit" || line.starts_with("%exit ") {
        return CcLine::Exit;
    }
    CcLine::Data(line.to_owned())
}

fn parse_triple_u64(s: &str) -> Option<(u64, u64, u64)> {
    let mut parts = s.split_whitespace();
    let a = parts.next()?.parse().ok()?;
    let b = parts.next()?.parse().ok()?;
    let c = parts.next()?.parse().ok()?;
    Some((a, b, c))
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum PendingCmd {
    /// Synthetic `%begin..%end` banner emitted by tmux immediately upon `-CC` attach.
    InitialBanner,
    ListWindows,
    ListPanes {
        recapture_if_changed: bool,
        enforce_single_pane: bool,
    },
    CapturePane(u32),
    QueryCursor(u32),
    Ignore,
}

struct ActiveBlock {
    cmd: PendingCmd,
    lines: Vec<String>,
}

const MAX_COALESCED_OUTPUT_BYTES: usize = 256 * 1024;

/// Drain any additional complete `%output ` lines already buffered in `reader` so bursts from
/// a single SSH packet coalesce into one `libghostty-vt` snapshot with zero artificial delay.
async fn drain_buffered_tmux_outputs<R: tokio::io::AsyncRead + Unpin>(
    reader: &mut BufReader<R>,
    line_buf: &mut String,
    active_pane_id: u32,
    batch: &mut Vec<u8>,
) -> Result<(), DriveError> {
    while batch.len() < MAX_COALESCED_OUTPUT_BYTES {
        let buf = reader.buffer();
        if !buf.starts_with(b"%output ") || !buf.contains(&b'\n') {
            break;
        }
        line_buf.clear();
        let n = reader
            .read_line(line_buf)
            .await
            .map_err(|e| DriveError::Server(format!("tmux read failed: {e}")))?;
        if n == 0 {
            break;
        }
        let line = line_buf.trim_end_matches(&['\r', '\n'][..]);
        if let Some(rest) = line.strip_prefix("%output ") {
            if let Some((pane_tok, payload)) = rest.split_once(' ') {
                if parse_tmux_id(pane_tok, '%') == Some(active_pane_id) {
                    unescape_tmux_output_into(payload, batch);
                }
            }
        }
    }
    Ok(())
}

const TMUX_DCS_PREFIX: &[u8] = b"\x1bPtmux;";

#[derive(Debug, Default)]
enum TmuxDcsState {
    #[default]
    Ground,
    MatchPrefix(usize),
    InPassthrough { saw_esc: bool },
}

/// Streaming unwrapper for `\x1bPtmux;...\x1b\\` DCS passthrough envelopes emitted by `$TMUX`-aware
/// programs (e.g. nvim, Claude Code, osc52 scripts), restoring doubled `\x1b\x1b` back to `\x1b`
/// so `libghostty-vt` parses embedded OSC 52 / OSC 8 sequences cleanly even across chunk splits.
#[derive(Debug, Default)]
struct TmuxDcsUnwrapper {
    state: TmuxDcsState,
}

impl TmuxDcsUnwrapper {
    fn feed(&mut self, input: Vec<u8>) -> Vec<u8> {
        if matches!(self.state, TmuxDcsState::Ground)
            && !input.windows(2).any(|w| w == b"\x1bP")
            && !input.ends_with(b"\x1b")
        {
            return input;
        }
        let mut out = Vec::with_capacity(input.len());
        for b in input {
            self.push_byte(b, &mut out);
        }
        out
    }

    fn push_byte(&mut self, b: u8, out: &mut Vec<u8>) {
        loop {
            match self.state {
                TmuxDcsState::Ground => {
                    if b == TMUX_DCS_PREFIX[0] {
                        self.state = TmuxDcsState::MatchPrefix(1);
                    } else {
                        out.push(b);
                    }
                    return;
                }
                TmuxDcsState::MatchPrefix(n) => {
                    if b == TMUX_DCS_PREFIX[n] {
                        if n + 1 == TMUX_DCS_PREFIX.len() {
                            self.state = TmuxDcsState::InPassthrough { saw_esc: false };
                        } else {
                            self.state = TmuxDcsState::MatchPrefix(n + 1);
                        }
                        return;
                    }
                    out.extend_from_slice(&TMUX_DCS_PREFIX[..n]);
                    self.state = TmuxDcsState::Ground;
                }
                TmuxDcsState::InPassthrough { saw_esc } => {
                    if saw_esc {
                        if b == 0x1b {
                            out.push(0x1b);
                            self.state = TmuxDcsState::InPassthrough { saw_esc: false };
                        } else if b == b'\\' {
                            self.state = TmuxDcsState::Ground;
                        } else {
                            out.push(0x1b);
                            out.push(b);
                            self.state = TmuxDcsState::InPassthrough { saw_esc: false };
                        }
                    } else if b == 0x1b {
                        self.state = TmuxDcsState::InPassthrough { saw_esc: true };
                    } else {
                        out.push(b);
                    }
                    return;
                }
            }
        }
    }

    fn reset(&mut self) {
        self.state = TmuxDcsState::Ground;
    }
}

/// Live `tmux -CC` control-mode session feeding `%output` and `capture-pane` into `libghostty-vt`.
pub struct TmuxDriveSession {
    reader: BufReader<tokio::io::ReadHalf<ChannelStream<Msg>>>,
    writer: tokio::io::WriteHalf<ChannelStream<Msg>>,
    session: String,
    term: TerminalActor,
    opts: DriveOpts,
    pending_cmds: VecDeque<PendingCmd>,
    active_block: Option<ActiveBlock>,
    pending_events: VecDeque<DriveEvent>,
    windows: Vec<TabEntry>,
    panes: Vec<PaneEntry>,
    active_window_id: Option<u32>,
    active_pane_id: Option<u32>,
    active_pane_zoomed: bool,
    captured_pane_id: Option<u32>,
    scroll_offset: u32,
    desktop_client_connected: bool,
    desktop_size: Option<(u16, u16)>,
    initial_target: Option<(Option<u32>, Option<u32>)>,
    mouse_tracking: bool,
    dcs_unwrapper: TmuxDcsUnwrapper,
    line_buf: String,
}
impl TmuxDriveSession {
    pub async fn attach(
        ssh: &SshClient,
        session: &str,
        opts: DriveOpts,
    ) -> Result<Self, DriveError> {
        // `tmux -C` is non-PTY control mode (no `tcgetattr` on stdin, identical `%output`/`%begin` protocol).
        let cmd = format!("tmux -C attach-session -t {}", shell_quote(session));
        let stream = ssh.open_exec_stream(&cmd).await?;
        let (read_half, write_half) = tokio::io::split(stream);
        let term = TerminalActor::spawn(opts.cols, opts.rows)?;

        let mut pending_cmds = VecDeque::new();
        // `tmux -CC` always emits an initial empty `%begin ... %end` block on attach.
        pending_cmds.push_back(PendingCmd::InitialBanner);

        let initial_target = if opts.pane_to_focus.is_some() || opts.tab_position_to_focus.is_some()
        {
            Some((opts.tab_position_to_focus, opts.pane_to_focus.map(|(id, _)| id)))
        } else {
            None
        };

        let mut sess = Self {
            reader: BufReader::new(read_half),
            writer: write_half,
            session: session.to_owned(),
            term,
            opts: opts.clone(),
            pending_cmds,
            active_block: None,
            pending_events: VecDeque::new(),
            windows: Vec::new(),
            panes: Vec::new(),
            active_window_id: None,
            active_pane_id: None,
            active_pane_zoomed: false,
            captured_pane_id: None,
            scroll_offset: 0,
            desktop_client_connected: false,
            desktop_size: None,
            initial_target,
            mouse_tracking: false,
            dcs_unwrapper: TmuxDcsUnwrapper::default(),
            line_buf: String::with_capacity(4096),
        };
        // 1. Set client viewport size.
        sess.enqueue_cmd(
            format!("refresh-client -C {}x{}", opts.cols, opts.rows),
            PendingCmd::Ignore,
        )
        .await?;

        // 2. Query windows + panes first so initial_target resolves cleanly with graceful fallback
        // if a remembered pane_id or tab_position was killed while disconnected.
        sess.query_layout(true, true).await?;
        debug!(%session, cols = opts.cols, rows = opts.rows, "attached tmux -CC drive client");
        Ok(sess)
    }

    fn has_pending_layout_query(&self) -> bool {
        self.pending_cmds
            .iter()
            .any(|c| matches!(c, PendingCmd::ListWindows | PendingCmd::ListPanes { .. }))
    }

    async fn enqueue_cmd(&mut self, cmd: String, pending: PendingCmd) -> Result<(), DriveError> {
        self.pending_cmds.push_back(pending);
        let mut payload = cmd;
        payload.push('\n');
        self.writer
            .write_all(payload.as_bytes())
            .await
            .map_err(|e| DriveError::Server(format!("tmux write failed: {e}")))?;
        self.writer
            .flush()
            .await
            .map_err(|e| DriveError::Server(format!("tmux flush failed: {e}")))?;
        Ok(())
    }

    async fn query_layout(
        &mut self,
        recapture_if_changed: bool,
        enforce_single_pane: bool,
    ) -> Result<(), DriveError> {
        self.enqueue_cmd(
            format!(
                "list-windows -t {} -F {}",
                tmux_quote(&self.session),
                tmux_quote(WINDOWS_FMT)
            ),
            PendingCmd::ListWindows,
        )
        .await?;
        self.enqueue_cmd(
            format!(
                "list-panes -s -t {} -F {}",
                tmux_quote(&self.session),
                tmux_quote(PANES_FMT)
            ),
            PendingCmd::ListPanes {
                recapture_if_changed,
                enforce_single_pane,
            },
        )
        .await?;
        Ok(())
    }

    async fn capture_active_pane(&mut self, pane_id: u32) -> Result<(), DriveError> {
        let capture_cmd = if self.scroll_offset > 0 {
            let rows = i64::from(self.opts.rows.max(1));
            let off = i64::from(self.scroll_offset);
            let start = -off;
            let end = rows - 1 - off;
            format!("capture-pane -p -e -t %{pane_id} -S {start} -E {end}")
        } else {
            format!("capture-pane -p -e -t %{pane_id}")
        };
        self.enqueue_cmd(capture_cmd, PendingCmd::CapturePane(pane_id))
            .await?;
        self.enqueue_cmd(
            format!(
                "display-message -p -t %{pane_id} \"#{{cursor_x}} #{{cursor_y}} #{{cursor_flag}} #{{mouse_any_flag}}\""
            ),
            PendingCmd::QueryCursor(pane_id),
        )
        .await?;
        Ok(())
    }
    pub fn size(&self) -> (u16, u16) {
        (self.opts.cols, self.opts.rows)
    }

    pub async fn resize(&mut self, cols: u16, rows: u16) -> Result<(), DriveError> {
        let cols = cols.max(1);
        let rows = rows.max(1);
        self.opts.cols = cols;
        self.opts.rows = rows;
        self.term.resize(cols, rows)?;
        if self.opts.fit {
            self.enqueue_cmd(
                format!("refresh-client -C {cols}x{rows}"),
                PendingCmd::Ignore,
            )
            .await?;
        }
        Ok(())
    }

    pub async fn send_text(&mut self, text: &str) -> Result<(), DriveError> {
        if text.is_empty() {
            return Ok(());
        }
        let Some(pane_id) = self.active_pane_id else {
            return Ok(());
        };
        if self.scroll_offset > 0 {
            self.scroll_offset = 0;
            self.capture_active_pane(pane_id).await?;
        }
        let bytes: Vec<u8> = text
            .bytes()
            .map(|b| if b == b'\n' { b'\r' } else { b })
            .collect();
        self.send_raw_bytes(pane_id, &bytes).await
    }
    /// Paste text into the active tmux pane.
    /// Single-line pastes write raw bytes directly so panes without bracketed-paste mode
    /// echo cleanly; multi-line pastes use XTerm bracketed paste (`\x1b[200~...\x1b[201~`).
    pub async fn paste_text(&mut self, text: &str) -> Result<(), DriveError> {
        if text.is_empty() {
            return Ok(());
        }
        let Some(pane_id) = self.active_pane_id else {
            return Ok(());
        };
        if self.scroll_offset > 0 {
            self.scroll_offset = 0;
            self.capture_active_pane(pane_id).await?;
        }
        if text.contains('\n') || text.contains('\r') {
            let mut framed = Vec::with_capacity(text.len() + 16);
            framed.extend_from_slice(b"\x1b[200~");
            framed.extend_from_slice(text.as_bytes());
            framed.extend_from_slice(b"\x1b[201~");
            self.send_raw_bytes(pane_id, &framed).await
        } else {
            self.send_raw_bytes(pane_id, text.as_bytes()).await
        }
    }

    pub async fn send_char(&mut self, ch: char, modifiers: &[KeyModifier]) -> Result<(), DriveError> {
        let Some(pane_id) = self.active_pane_id else {
            return Ok(());
        };
        if self.scroll_offset > 0 {
            self.scroll_offset = 0;
            self.capture_active_pane(pane_id).await?;
        }
        let bytes = encode_char_vt(ch, modifiers);
        self.send_raw_bytes(pane_id, &bytes).await
    }

    pub async fn send_bare_key(
        &mut self,
        bare_key: BareKey,
        modifiers: &[KeyModifier],
        raw_bytes: &[u8],
    ) -> Result<(), DriveError> {
        let Some(pane_id) = self.active_pane_id else {
            return Ok(());
        };
        if self.scroll_offset > 0 {
            self.scroll_offset = 0;
            self.capture_active_pane(pane_id).await?;
        }
        let bytes = encode_bare_key_vt(bare_key, modifiers, raw_bytes);
        self.send_raw_bytes(pane_id, &bytes).await
    }
    async fn send_raw_bytes(&mut self, pane_id: u32, bytes: &[u8]) -> Result<(), DriveError> {
        if bytes.is_empty() {
            return Ok(());
        }
        // Chunk hex sends to stay well under tmux's command line limit.
        for chunk in bytes.chunks(128) {
            let hex = encode_send_keys_hex(chunk);
            self.enqueue_cmd(
                format!("send-keys -H -t %{pane_id} {hex}"),
                PendingCmd::Ignore,
            )
            .await?;
        }
        Ok(())
    }

    pub async fn focus_pane(&mut self, pane_id: u32) -> Result<(), DriveError> {
        self.scroll_offset = 0;
        self.active_pane_id = None;
        self.captured_pane_id = None;
        self.enqueue_cmd(format!("select-window -t %{pane_id}"), PendingCmd::Ignore)
            .await?;
        self.enqueue_cmd(format!("select-pane -t %{pane_id}"), PendingCmd::Ignore)
            .await?;
        self.query_layout(true, true).await
    }

    pub async fn focus_tab(&mut self, tab_position: u32, tab_id: u32) -> Result<(), DriveError> {
        self.scroll_offset = 0;
        self.active_pane_id = None;
        self.captured_pane_id = None;
        let resolved_wid = if self.windows.iter().any(|w| w.tab_id == tab_id) {
            tab_id
        } else if let Some(win) = self.windows.iter().find(|w| w.position == tab_position) {
            win.tab_id
        } else {
            tab_id
        };
        self.enqueue_cmd(
            format!("select-window -t @{resolved_wid}"),
            PendingCmd::Ignore,
        )
        .await?;
        self.query_layout(true, true).await
    }
    pub async fn new_pane(
        &mut self,
        direction: Option<NavDir>,
        name: Option<String>,
        cwd: Option<String>,
    ) -> Result<(), DriveError> {
        let target = self
            .active_pane_id
            .map(|id| format!("-t %{id}"))
            .unwrap_or_else(|| format!("-t {}", tmux_quote(&self.session)));
        let split_flag = match direction {
            Some(NavDir::Left | NavDir::Right) => "-h",
            _ => "-v",
        };
        let mut cmd = format!("split-window {split_flag} {target}");
        if let Some(dir) = cwd {
            cmd.push_str(&format!(" -c {}", tmux_quote(&dir)));
        }
        self.enqueue_cmd(cmd, PendingCmd::Ignore).await?;
        if let Some(title) = name {
            self.enqueue_cmd(
                format!("select-pane -T {}", tmux_quote(&title)),
                PendingCmd::Ignore,
            )
            .await?;
        }
        self.captured_pane_id = None;
        self.query_layout(true, true).await
    }

    pub async fn close_pane(&mut self, pane_id: u32) -> Result<(), DriveError> {
        self.enqueue_cmd(format!("kill-pane -t %{pane_id}"), PendingCmd::Ignore)
            .await?;
        self.captured_pane_id = None;
        self.query_layout(true, false).await
    }

    pub async fn rename_pane(&mut self, pane_id: u32, name: String) -> Result<(), DriveError> {
        self.enqueue_cmd(
            format!("select-pane -t %{pane_id} -T {}", tmux_quote(&name)),
            PendingCmd::Ignore,
        )
        .await?;
        self.query_layout(false, false).await
    }

    pub async fn new_tab(
        &mut self,
        name: Option<String>,
        cwd: Option<String>,
    ) -> Result<(), DriveError> {
        let mut cmd = format!("new-window -t {}", tmux_quote(&self.session));
        if let Some(n) = name {
            cmd.push_str(&format!(" -n {}", tmux_quote(&n)));
        }
        if let Some(dir) = cwd {
            cmd.push_str(&format!(" -c {}", tmux_quote(&dir)));
        }
        self.enqueue_cmd(cmd, PendingCmd::Ignore).await?;
        self.captured_pane_id = None;
        self.query_layout(true, true).await
    }

    pub async fn close_tab(&mut self, tab_id: u32) -> Result<(), DriveError> {
        self.enqueue_cmd(format!("kill-window -t @{tab_id}"), PendingCmd::Ignore)
            .await?;
        self.captured_pane_id = None;
        self.query_layout(true, false).await
    }

    pub async fn rename_tab(&mut self, tab_id: u32, name: String) -> Result<(), DriveError> {
        self.enqueue_cmd(
            format!("rename-window -t @{tab_id} {}", tmux_quote(&name)),
            PendingCmd::Ignore,
        )
        .await?;
        self.query_layout(false, false).await
    }

    pub async fn set_view_prefs(&mut self, single_pane: bool, fit: bool) -> Result<(), DriveError> {
        self.opts.single_pane = single_pane;
        self.opts.fit = fit;
        if let Some(pane_id) = self.active_pane_id {
            let active_win_panes = self
                .active_window_id
                .map(|wid| self.panes.iter().filter(|p| p.tab_id == wid).count())
                .unwrap_or(1);
            if active_win_panes > 1 && self.active_pane_zoomed != single_pane {
                self.enqueue_cmd(format!("resize-pane -Z -t %{pane_id}"), PendingCmd::Ignore)
                    .await?;
                self.active_pane_zoomed = single_pane;
            }
        }
        if fit {
            self.term.resize(self.opts.cols, self.opts.rows)?;
            self.enqueue_cmd(
                format!("refresh-client -C {}x{}", self.opts.cols, self.opts.rows),
                PendingCmd::Ignore,
            )
            .await?;
        } else if let Some((dw, dh)) = self.desktop_size {
            self.term.resize(dw.max(1), dh.max(1))?;
            self.enqueue_cmd(format!("refresh-client -C {dw}x{dh}"), PendingCmd::Ignore)
                .await?;
        }
        self.captured_pane_id = None;
        self.query_layout(true, false).await
    }

    pub async fn refresh_layout(&mut self) -> Result<(), DriveError> {
        self.query_layout(false, false).await
    }
    pub async fn send_mouse_event(
        &mut self,
        kind: MouseKind,
        button: MouseButton,
        col: u16,
        row: u16,
        mod_mask: u8,
    ) -> Result<(), DriveError> {
        let Some(pane_id) = self.active_pane_id else {
            return Ok(());
        };
        if !self.mouse_tracking || self.scroll_offset > 0 {
            return Ok(());
        }
        let bytes = encode_sgr_mouse(kind, button, col, row, mod_mask);
        self.send_raw_bytes(pane_id, &bytes).await
    }

    /// Scroll the active tmux pane by `lines` (> 0 = up into scrollback, < 0 = down toward live).
    /// Uses `capture-pane -S -offset -E (rows - 1 - offset)` so scrolling works cleanly over
    /// non-PTY control mode (`tmux -C`) without requiring an attached copy-mode client.
    pub async fn scroll_lines(&mut self, lines: i32) -> Result<(), DriveError> {
        if lines == 0 {
            return Ok(());
        }
        let Some(pane_id) = self.active_pane_id else {
            return Ok(());
        };
        if lines > 0 {
            self.scroll_offset = self
                .scroll_offset
                .saturating_add(lines as u32)
                .min(10_000);
        } else {
            self.scroll_offset = self
                .scroll_offset
                .saturating_sub(lines.unsigned_abs());
        }
        self.capture_active_pane(pane_id).await
    }

    /// Snap back to live bottom of tmux scrollback and re-capture the active pane.
    pub async fn scroll_to_bottom(&mut self) -> Result<(), DriveError> {
        let Some(pane_id) = self.active_pane_id else {
            return Ok(());
        };
        self.scroll_offset = 0;
        self.capture_active_pane(pane_id).await
    }
    fn current_layout_snapshot(&self) -> SessionLayoutSnapshot {
        let active_tab_position = self
            .windows
            .iter()
            .find(|w| w.active)
            .map(|w| w.position)
            .unwrap_or(0);
        SessionLayoutSnapshot {
            tabs: self.windows.clone(),
            panes: self.panes.clone(),
            active_tab_position,
            active_pane_id: self.active_pane_id,
            desktop_client_connected: self.desktop_client_connected,
            desktop_size: self.desktop_size,
            single_pane: self.opts.single_pane,
            fit: self.opts.fit,
            tab_ids_authoritative: true,
        }
    }

    pub async fn next_event(&mut self) -> Result<DriveEvent, DriveError> {
        loop {
            if let Some(ev) = self.pending_events.pop_front() {
                return Ok(ev);
            }
            self.line_buf.clear();
            let n = self
                .reader
                .read_line(&mut self.line_buf)
                .await
                .map_err(|e| DriveError::Server(format!("tmux read failed: {e}")))?;
            if n == 0 {
                return Ok(DriveEvent::Closed);
            }

            let parsed = parse_cc_line(&self.line_buf);
            match parsed {
                CcLine::Begin { .. } => {
                    let cmd = self
                        .pending_cmds
                        .pop_front()
                        .unwrap_or(PendingCmd::Ignore);
                    self.active_block = Some(ActiveBlock {
                        cmd,
                        lines: Vec::new(),
                    });
                }
                CcLine::End { .. } => {
                    if let Some(block) = self.active_block.take() {
                        self.handle_completed_block(block, false).await?;
                    }
                }
                CcLine::Error { .. } => {
                    if let Some(block) = self.active_block.take() {
                        self.handle_completed_block(block, true).await?;
                    }
                }
                CcLine::Output { pane_id, mut bytes } => {
                    // Freeze viewport while user is reading tmux scrollback; live bytes resume at offset 0.
                    if self.active_pane_id == Some(pane_id) && self.scroll_offset == 0 {
                        drain_buffered_tmux_outputs(
                            &mut self.reader,
                            &mut self.line_buf,
                            pane_id,
                            &mut bytes,
                        )
                        .await?;
                        let raw_len = bytes.len();
                        let bytes = self.dcs_unwrapper.feed(bytes);
                        let (snapshot, clipboard_writes) =
                            self.term.feed_vt_and_snapshot(bytes, false)?;
                        if let Some(snapshot) = snapshot {
                            self.mouse_tracking = snapshot.mouse_tracking;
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
                }
                CcLine::LayoutChange => {
                    if self.active_block.is_none() && !self.has_pending_layout_query() {
                        self.query_layout(false, false).await?;
                    }
                }
                CcLine::WindowChanged => {
                    if self.active_block.is_none() && !self.has_pending_layout_query() {
                        self.query_layout(true, false).await?;
                    }
                }
                CcLine::Exit => return Ok(DriveEvent::Closed),
                CcLine::Data(line) => {
                    if let Some(block) = &mut self.active_block {
                        block.lines.push(line);
                    }
                }
            }
        }
    }

    async fn handle_completed_block(
        &mut self,
        block: ActiveBlock,
        is_error: bool,
    ) -> Result<(), DriveError> {
        if is_error {
            debug!(cmd = ?block.cmd, lines = ?block.lines, "tmux -CC command error");
            return Ok(());
        }
        let body = block.lines.join("\n");
        match block.cmd {
            PendingCmd::InitialBanner | PendingCmd::Ignore => {}
            PendingCmd::ListWindows => {
                self.windows = parse_tmux_windows(&body);
                self.active_window_id = self
                    .windows
                    .iter()
                    .find(|w| w.active)
                    .or_else(|| self.windows.first())
                    .map(|w| w.tab_id);
            }
            PendingCmd::ListPanes {
                recapture_if_changed,
                enforce_single_pane,
            } => {
                self.panes = parse_tmux_panes(&body, Some(&self.windows));

                // Resolve initial attach target once we know which panes/windows actually exist.
                if let Some((req_tab, req_pane)) = self.initial_target.take() {
                    if let Some(pid) = req_pane.filter(|pid| self.panes.iter().any(|p| p.id == *pid))
                    {
                        self.enqueue_cmd(format!("select-window -t %{pid}"), PendingCmd::Ignore)
                            .await?;
                        self.enqueue_cmd(format!("select-pane -t %{pid}"), PendingCmd::Ignore)
                            .await?;
                        self.captured_pane_id = None;
                        self.query_layout(true, true).await?;
                        return Ok(());
                    }
                    if let Some(win) =
                        req_tab.and_then(|pos| self.windows.iter().find(|w| w.position == pos))
                    {
                        let wid = win.tab_id;
                        if self.active_window_id != Some(wid) {
                            self.enqueue_cmd(
                                format!("select-window -t @{wid}"),
                                PendingCmd::Ignore,
                            )
                            .await?;
                            self.captured_pane_id = None;
                            self.query_layout(true, true).await?;
                            return Ok(());
                        }
                    }
                }

                let active_win = self.active_window_id.or_else(|| {
                    self.windows
                        .iter()
                        .find(|w| w.active)
                        .map(|w| w.tab_id)
                });
                let active_pane = active_win
                    .and_then(|wid| {
                        self.panes
                            .iter()
                            .find(|p| p.tab_id == wid && p.focused)
                            .or_else(|| self.panes.iter().find(|p| p.tab_id == wid))
                    })
                    .or_else(|| self.panes.iter().find(|p| p.focused))
                    .or_else(|| self.panes.first());

                if let Some(pane) = active_pane {
                    let pid = pane.id;
                    let wid = pane.tab_id;
                    let pane_changed = self.active_pane_id != Some(pid);
                    self.active_window_id = Some(wid);
                    self.active_pane_id = Some(pid);
                    self.active_pane_zoomed = pane.fullscreen;

                    let panes_in_win = self.panes.iter().filter(|p| p.tab_id == wid).count();
                    if enforce_single_pane
                        && panes_in_win > 1
                        && self.active_pane_zoomed != self.opts.single_pane
                    {
                        self.enqueue_cmd(format!("resize-pane -Z -t %{pid}"), PendingCmd::Ignore)
                            .await?;
                        self.active_pane_zoomed = self.opts.single_pane;
                        self.captured_pane_id = None;
                        self.query_layout(true, false).await?;
                        return Ok(());
                    }

                    if self.captured_pane_id != Some(pid) || (recapture_if_changed && pane_changed)
                    {
                        self.captured_pane_id = Some(pid);
                        self.capture_active_pane(pid).await?;
                    }
                }
                self.pending_events
                    .push_back(DriveEvent::LayoutChanged(self.current_layout_snapshot()));
            }
            PendingCmd::CapturePane(pane_id) => {
                if self.active_pane_id == Some(pane_id) {
                    self.dcs_unwrapper.reset();
                    let mut vt = Vec::with_capacity(body.len() + 64);
                    // Reset screen, clear scrollback-visible viewport, home cursor, write captured rows.
                    vt.extend_from_slice(b"\x1bc");
                    for (idx, line) in block.lines.iter().enumerate() {
                        if idx > 0 {
                            vt.extend_from_slice(b"\r\n");
                        }
                        vt.extend_from_slice(line.as_bytes());
                    }
                    self.term.feed_vt(vt)?;
                }
            }
            PendingCmd::QueryCursor(pane_id) => {
                if self.active_pane_id == Some(pane_id) {
                    let mut parts = body.split_whitespace();
                    let cx = parts.next().and_then(|s| s.parse::<u16>().ok()).unwrap_or(0);
                    let cy = parts.next().and_then(|s| s.parse::<u16>().ok()).unwrap_or(0);
                    let visible = self.scroll_offset == 0 && parts.next().is_none_or(|s| s != "0");
                    let mouse_any = parts.next().is_some_and(|s| s == "1");
                    let vis_seq = if visible { "\x1b[?25h" } else { "\x1b[?25l" };
                    let mouse_seq = if mouse_any { "\x1b[?1000;1006h" } else { "" };
                    let cup = format!("{mouse_seq}\x1b[{};{}H{vis_seq}", cy + 1, cx + 1);
                    let raw_len = cup.len();
                    let (snapshot, clipboard_writes) =
                        self.term.feed_vt_and_snapshot(cup.into_bytes(), true)?;
                    if let Some(snapshot) = snapshot {
                        self.mouse_tracking = snapshot.mouse_tracking;
                        self.pending_events.push_back(DriveEvent::Frame {
                            snapshot,
                            raw_ansi_len: raw_len,
                            clipboard_writes,
                        });
                    } else if !clipboard_writes.is_empty() {
                        self.pending_events
                            .push_back(DriveEvent::ClipboardWrite(clipboard_writes));
                    }
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unescape_tmux_output_decodes_octal_ansi_and_backslash() {
        let raw = r"\033[31mhi\015\012path\134ok";
        let decoded = unescape_tmux_output(raw);
        assert_eq!(decoded, b"\x1b[31mhi\r\npath\\ok");
    }

    #[test]
    fn dcs_unwrapper_extracts_osc52_across_chunks_and_preserves_normal_ansi() {
        let mut u = TmuxDcsUnwrapper::default();
        let a = u.feed(b"hi\x1bPtm".to_vec());
        let b = u.feed(b"ux;\x1b\x1b]52;c;aGVsbG8=\x07\x1b\\\x1b[0m!".to_vec());
        let mut combined = a;
        combined.extend_from_slice(&b);
        assert_eq!(combined, b"hi\x1b]52;c;aGVsbG8=\x07\x1b[0m!");

        // ST-terminated inner OSC 52 inside DCS passthrough
        let st = u.feed(b"\x1bPtmux;\x1b\x1b]52;c;d29ybGQ=\x1b\x1b\\\x1b\\".to_vec());
        assert_eq!(st, b"\x1b]52;c;d29ybGQ=\x1b\\");
    }

    #[test]
    fn parse_tmux_windows_and_panes_normalize_base_index_one() {
        let win_out = "@1\t1\tmain\t1\t120\t40\t2\t0\n@4\t2\tagents\t0\t120\t40\t1\t1\n";
        let wins = parse_tmux_windows(win_out);
        assert_eq!(wins.len(), 2);
        assert_eq!((wins[0].tab_id, wins[0].position, wins[0].name.as_str(), wins[0].active), (1, 0, "main", true));
        assert_eq!((wins[1].tab_id, wins[1].position, wins[1].has_bell), (4, 1, true));

        let pane_out = "%0\t@1\t1\tmain\tbash\tzsh\t/home/erik\t60\t40\t1\t0\t0\t\t5\t2\t0\t0\n\
                        %1\t@1\t1\tmain\tvim\tnvim\t/home/erik\t59\t40\t0\t0\t0\t\t0\t0\t61\t0\n\
                        %2\t@4\t2\tagents\tworking: claude\tclaude\t/home/erik/dev\t120\t40\t1\t1\t0\t\t0\t10\n";
        let panes = parse_tmux_panes(pane_out, Some(&wins));
        assert_eq!(panes.len(), 3);
        assert_eq!((panes[0].id, panes[0].tab_id, panes[0].tab_position, panes[0].x, panes[0].y), (0, 1, 0, 0, 0));
        assert_eq!(panes[0].cursor, Some((2, 5)));
        assert_eq!((panes[1].id, panes[1].x, panes[1].y, panes[1].cols, panes[1].rows), (1, 61, 0, 59, 40));
        assert_eq!((panes[2].id, panes[2].tab_id, panes[2].tab_position, panes[2].fullscreen, panes[2].x, panes[2].y), (2, 4, 1, true, 0, 0));
        assert_eq!(
            crate::agents::classify_pane_status(&panes[2]),
            crate::agents::AgentStatus::Working
        );
    }

    #[test]
    fn parse_cc_lines_handles_framing_output_and_notifications() {
        assert_eq!(
            parse_cc_line("%begin 1700000000 42 1\n"),
            CcLine::Begin {
                ts: 1700000000,
                num: 42,
                flags: 1
            }
        );
        assert_eq!(
            parse_cc_line("%output %12 hello\\015\\012\n"),
            CcLine::Output {
                pane_id: 12,
                bytes: b"hello\r\n".to_vec()
            }
        );
        assert_eq!(
            parse_cc_line("%layout-change @1 abc1,80x24,0,0,0\n"),
            CcLine::LayoutChange
        );
        assert_eq!(
            parse_cc_line("%window-pane-changed @1 %5\n"),
            CcLine::WindowChanged
        );
        assert_eq!(
            parse_cc_line("%end 1700000000 42 1\n"),
            CcLine::End {
                ts: 1700000000,
                num: 42,
                flags: 1
            }
        );
        assert_eq!(parse_cc_line("%exit\n"), CcLine::Exit);
    }

    #[test]
    fn encode_send_keys_hex_and_ctrl_keys() {
        assert_eq!(encode_send_keys_hex(b"hi\r"), "68 69 0D");
        assert_eq!(encode_char_vt('c', &[KeyModifier::Ctrl]), vec![0x03]);
        assert_eq!(encode_char_vt('x', &[KeyModifier::Alt]), vec![0x1b, b'x']);
        assert_eq!(
            encode_bare_key_vt(BareKey::Up, &[KeyModifier::Ctrl], b"\x1b[A"),
            b"\x1b[1;5A"
        );
    }

    #[test]
    fn encode_sgr_mouse_formats_press_release_motion_and_modifiers() {
        assert_eq!(
            encode_sgr_mouse(MouseKind::Press, MouseButton::Left, 0, 0, 0),
            b"\x1b[<0;1;1M"
        );
        assert_eq!(
            encode_sgr_mouse(MouseKind::Release, MouseButton::Left, 12, 6, 0),
            b"\x1b[<0;13;7m"
        );
        assert_eq!(
            encode_sgr_mouse(MouseKind::Press, MouseButton::Right, 4, 2, 1 | 4),
            b"\x1b[<22;5;3M"
        );
        assert_eq!(
            encode_sgr_mouse(MouseKind::Motion, MouseButton::Left, 9, 3, 0),
            b"\x1b[<32;10;4M"
        );
    }

    #[tokio::test]
    async fn buffered_tmux_outputs_coalesce_without_consuming_control_lines() {
        let stream = concat!(
            "%output %5 line1\\015\\012\n",
            "%output %9 ignored-pane\n",
            "%output %5 line2\\015\\012\n",
            "%layout-change @1 abc\n"
        );
        let mut reader = BufReader::new(stream.as_bytes());
        let mut line_buf = String::new();
        reader.read_line(&mut line_buf).await.unwrap();
        let CcLine::Output { pane_id, mut bytes } = parse_cc_line(&line_buf) else {
            panic!("expected first output line");
        };
        assert_eq!(pane_id, 5);
        drain_buffered_tmux_outputs(&mut reader, &mut line_buf, pane_id, &mut bytes)
            .await
            .unwrap();
        assert_eq!(bytes, b"line1\r\nline2\r\n");

        line_buf.clear();
        reader.read_line(&mut line_buf).await.unwrap();
        assert_eq!(parse_cc_line(&line_buf), CcLine::LayoutChange);
    }
}
