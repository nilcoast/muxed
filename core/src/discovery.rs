//! Session, tab, and pane discovery via SSH exec and `zellij action list-panes` / `list-tabs`.
//!
//! Parsers ported from `zellij-native/touchd/src/zellij/list_panes.rs` and extended with
//! `list-tabs --json` and socket-dir session listing.

use serde::{Deserialize, Serialize};
use thiserror::Error;

use crate::ssh::{SshClient, SshError};

#[derive(Debug, Error)]
pub enum DiscoveryError {
    #[error("ssh error: {0}")]
    Ssh(#[from] SshError),
    #[error("remote command failed (status {status}): {stderr}")]
    CommandFailed { status: u32, stderr: String },
    #[error("failed to parse json: {0}")]
    Json(#[from] serde_json::Error),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum MuxKind {
    Zellij,
    Tmux,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionEntry {
    pub name: String,
    pub mux: MuxKind,
    pub window_count: Option<u32>,
    pub attached: bool,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TabEntry {
    pub tab_id: u32,
    pub position: u32,
    pub name: String,
    pub active: bool,
    pub viewport_cols: u16,
    pub viewport_rows: u16,
    pub display_cols: u16,
    pub display_rows: u16,
    pub tiled_panes: u32,
    pub floating_panes: u32,
    pub other_focused_clients: Vec<u16>,
    pub has_bell: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PaneEntry {
    pub id: u32,
    pub tab_id: u32,
    pub tab_position: u32,
    pub tab_name: String,
    pub title: String,
    pub command: String,
    pub cwd: String,
    pub x: u16,
    pub y: u16,
    pub cols: u16,
    pub rows: u16,
    pub content_cols: u16,
    pub content_rows: u16,
    pub focused: bool,
    pub floating: bool,
    pub fullscreen: bool,
    pub exited: bool,
    pub exit_status: Option<i32>,
    pub suppressed: bool,
    /// `(row, col)` (0-indexed). Zellij reports `[x, y]`; internally we use `(row, col)`.
    pub cursor: Option<(u16, u16)>,
}

/// Parse `zellij list-sessions --no-formatting` or `ls -1 <sock_dir>` output into active
/// Zellij sessions, excluding exited sessions and non-session sockets (`web_server_bus`, `.desk`).
pub fn parse_session_list(stdout: &str) -> Vec<SessionEntry> {
    stdout
        .lines()
        .filter_map(|raw| {
            let line = raw.trim();
            if line.is_empty()
                || line.starts_with("No active zellij sessions")
                || line.contains("(EXITED")
            {
                return None;
            }
            let name = line
                .split_once(" [Created ")
                .map(|(n, _)| n.trim())
                .unwrap_or(line);
            if name.is_empty()
                || name == "web_server_bus"
                || name.starts_with('.')
            {
                return None;
            }
            Some(SessionEntry {
                name: name.to_owned(),
                mux: MuxKind::Zellij,
                window_count: None,
                attached: false,
            })
        })
        .collect()
}

/// Parse `tmux list-sessions -F '#{session_name}\t#{session_windows}\t#{session_attached}'`
/// (using literal `\t` or ASCII tab separator).
pub fn parse_tmux_sessions(stdout: &str) -> Vec<SessionEntry> {
    stdout
        .lines()
        .filter_map(|line| {
            let line = line.trim();
            if line.is_empty() {
                return None;
            }
            let cols: Vec<&str> = if line.contains("|||") {
                line.split("|||").collect()
            } else {
                line.split('\t').collect()
            };
            let name = cols.first()?.trim();
            if name.is_empty() {
                return None;
            }
            let window_count = cols.get(1).and_then(|s| s.trim().parse::<u32>().ok());
            let attached = cols
                .get(2)
                .and_then(|s| s.trim().parse::<u32>().ok())
                .is_some_and(|n| n > 0);
            Some(SessionEntry {
                name: name.to_owned(),
                mux: MuxKind::Tmux,
                window_count,
                attached,
            })
        })
        .collect()
}

/// Parse combined `===ZELLIJ===` and `===TMUX===` sections emitted by `list_all_sessions`.
pub fn parse_combined_sessions(stdout: &str) -> Vec<SessionEntry> {
    let mut zellij_buf = String::new();
    let mut tmux_buf = String::new();
    enum Section {
        None,
        Zellij,
        Tmux,
    }
    let mut section = Section::None;
    for line in stdout.lines() {
        match line.trim() {
            "===ZELLIJ===" => section = Section::Zellij,
            "===TMUX===" => section = Section::Tmux,
            _ => match section {
                Section::Zellij => {
                    zellij_buf.push_str(line);
                    zellij_buf.push('\n');
                }
                Section::Tmux => {
                    tmux_buf.push_str(line);
                    tmux_buf.push('\n');
                }
                Section::None => {}
            },
        }
    }
    let mut out = parse_session_list(&zellij_buf);
    out.extend(parse_tmux_sessions(&tmux_buf));
    out
}

/// Parse `zellij -s <sess> action list-panes --all --json`.
/// Filters to terminal panes only (plugin panes are chrome and not watchable).
pub fn parse_panes_json(json: &str) -> Result<Vec<PaneEntry>, DiscoveryError> {
    let raws: Vec<RawPane> = serde_json::from_str(json)?;
    Ok(raws
        .into_iter()
        .filter(|raw| !raw.is_plugin)
        .map(|raw| PaneEntry {
            id: raw.id,
            tab_id: raw.tab_id,
            tab_position: raw.tab_position,
            tab_name: raw.tab_name,
            title: raw.title,
            command: raw
                .terminal_command
                .or(raw.pane_command)
                .unwrap_or_default(),
            cwd: raw.pane_cwd.unwrap_or_default(),
            x: raw.pane_x,
            y: raw.pane_y,
            cols: raw.pane_columns,
            rows: raw.pane_rows,
            content_cols: raw.pane_content_columns.unwrap_or(raw.pane_columns),
            content_rows: raw.pane_content_rows.unwrap_or(raw.pane_rows),
            focused: raw.is_focused,
            floating: raw.is_floating,
            fullscreen: raw.is_fullscreen,
            exited: raw.exited,
            exit_status: raw.exit_status,
            suppressed: raw.is_suppressed,
            cursor: raw.cursor_coordinates_in_pane.map(|(x, y)| (y, x)),
        })
        .collect())
}

#[derive(Deserialize)]
struct RawPane {
    id: u32,
    #[serde(default)]
    is_plugin: bool,
    #[serde(default)]
    title: String,
    #[serde(default)]
    tab_id: u32,
    #[serde(default)]
    tab_position: u32,
    #[serde(default)]
    tab_name: String,
    #[serde(default)]
    terminal_command: Option<String>,
    #[serde(default)]
    pane_command: Option<String>,
    #[serde(default)]
    pane_cwd: Option<String>,
    #[serde(default)]
    pane_x: u16,
    #[serde(default)]
    pane_y: u16,
    #[serde(default)]
    pane_columns: u16,
    #[serde(default)]
    pane_rows: u16,
    #[serde(default)]
    pane_content_columns: Option<u16>,
    #[serde(default)]
    pane_content_rows: Option<u16>,
    #[serde(default)]
    is_focused: bool,
    #[serde(default)]
    is_floating: bool,
    #[serde(default)]
    is_fullscreen: bool,
    #[serde(default)]
    exited: bool,
    #[serde(default)]
    exit_status: Option<i32>,
    #[serde(default)]
    is_suppressed: bool,
    #[serde(default)]
    cursor_coordinates_in_pane: Option<(u16, u16)>,
}

/// Fast-poll parser for `zellij action list-panes -t -s -g`.
/// Columns are separated by two or more spaces; lines with unexpected field counts are skipped.
pub fn parse_panes_table(text: &str) -> Vec<PaneEntry> {
    text.lines()
        .skip(1)
        .filter_map(|line| {
            let fields: Vec<&str> = line
                .split("  ")
                .filter(|f| !f.is_empty())
                .map(str::trim)
                .collect();
            let [tab_id, tab_pos, tab_name, pane_id, kind, title, focused, floating, exited, x_str, y_str, rows, cols] =
                fields[..]
            else {
                return None;
            };
            if kind != "terminal" {
                return None;
            }
            let x: u16 = x_str.parse().ok()?;
            let y: u16 = y_str.parse().ok()?;
            let cols: u16 = cols.parse().ok()?;
            let rows: u16 = rows.parse().ok()?;
            Some(PaneEntry {
                id: pane_id.strip_prefix("terminal_")?.parse().ok()?,
                tab_id: tab_id.parse().ok()?,
                tab_position: tab_pos.parse().ok()?,
                tab_name: tab_name.to_owned(),
                title: title.to_owned(),
                command: String::new(),
                cwd: String::new(),
                x,
                y,
                cols,
                rows,
                content_cols: cols,
                content_rows: rows,
                focused: focused == "true",
                floating: floating == "true",
                fullscreen: false,
                exited: exited == "true",
                exit_status: None,
                suppressed: false,
                cursor: None,
            })
        })
        .collect()
}

/// Parse `zellij -s <sess> action list-tabs --json`.
pub fn parse_tabs_json(json: &str) -> Result<Vec<TabEntry>, DiscoveryError> {
    let raws: Vec<RawTab> = serde_json::from_str(json)?;
    Ok(raws
        .into_iter()
        .map(|raw| TabEntry {
            tab_id: raw.tab_id,
            position: raw.position,
            name: raw.name,
            active: raw.active,
            viewport_cols: raw.viewport_columns,
            viewport_rows: raw.viewport_rows,
            display_cols: raw.display_area_columns,
            display_rows: raw.display_area_rows,
            tiled_panes: raw.selectable_tiled_panes_count,
            floating_panes: raw.selectable_floating_panes_count,
            other_focused_clients: raw.other_focused_clients,
            has_bell: raw.has_bell_notification || raw.is_flashing_bell,
        })
        .collect())
}

#[derive(Deserialize)]
struct RawTab {
    #[serde(default)]
    tab_id: u32,
    #[serde(default)]
    position: u32,
    #[serde(default)]
    name: String,
    #[serde(default)]
    active: bool,
    #[serde(default)]
    viewport_columns: u16,
    #[serde(default)]
    viewport_rows: u16,
    #[serde(default)]
    display_area_columns: u16,
    #[serde(default)]
    display_area_rows: u16,
    #[serde(default)]
    selectable_tiled_panes_count: u32,
    #[serde(default)]
    selectable_floating_panes_count: u32,
    #[serde(default)]
    other_focused_clients: Vec<u16>,
    #[serde(default)]
    has_bell_notification: bool,
    #[serde(default)]
    is_flashing_bell: bool,
}

fn zellij_env_prefix(sock_dir: Option<&str>) -> String {
    sock_dir
        .map(|d| {
            // `sock_dir` points to `<base>/contract_version_1`; zellij CLI expects `<base>`.
            let base = d.strip_suffix("/contract_version_1").unwrap_or(d);
            format!("ZELLIJ_SOCKET_DIR={} ", shell_quote(base))
        })
        .unwrap_or_default()
}

pub fn shell_quote(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('\'');
    for ch in s.chars() {
        if ch == '\'' {
            out.push_str("'\\''");
        } else {
            out.push(ch);
        }
    }
    out.push('\'');
    out
}

pub async fn list_sessions(
    ssh: &SshClient,
    sock_dir: Option<&str>,
) -> Result<Vec<SessionEntry>, DiscoveryError> {
    let dir = ssh.resolve_socket_dir(sock_dir).await?;
    let prefix = zellij_env_prefix(sock_dir);
    let cmd = format!(
        "sh -c 'if command -v zellij >/dev/null 2>&1; then {prefix}zellij list-sessions --no-formatting 2>/dev/null || true; else ls -1 \"$1\" 2>/dev/null || true; fi' _ {}",
        shell_quote(&dir)
    );
    let out = ssh.exec(&cmd).await?;
    if out.exit_status != 0 {
        return Err(DiscoveryError::CommandFailed {
            status: out.exit_status,
            stderr: out.stderr.trim().to_owned(),
        });
    }
    Ok(parse_session_list(&out.stdout))
}

/// Auto-discover both Zellij and Tmux sessions in a single SSH exec round-trip.
pub async fn list_all_sessions(
    ssh: &SshClient,
    sock_dir: Option<&str>,
) -> Result<Vec<SessionEntry>, DiscoveryError> {
    let cmd = if let Some(dir) = sock_dir {
        let trimmed = dir.trim_end_matches('/');
        let base = trimmed.strip_suffix("/contract_version_1").unwrap_or(trimmed);
        let sock_path = format!("{base}/contract_version_1");
        format!(
            r##"sh -c 'printf "===ZELLIJ===\n"; if command -v zellij >/dev/null 2>&1; then ZELLIJ_SOCKET_DIR="$1" zellij list-sessions --no-formatting 2>/dev/null || true; else ls -1 "$2" 2>/dev/null || true; fi; printf "===TMUX===\n"; command -v tmux >/dev/null 2>&1 && tmux list-sessions -F "#{{session_name}}|||#{{session_windows}}|||#{{session_attached}}" 2>/dev/null || true' _ {} {}"##,
            shell_quote(base),
            shell_quote(&sock_path)
        )
    } else {
        r##"sh -c 'base="${ZELLIJ_SOCKET_DIR:-${XDG_RUNTIME_DIR:-/tmp/zellij-$(id -u)}/zellij}"; printf "===ZELLIJ===\n"; if command -v zellij >/dev/null 2>&1; then zellij list-sessions --no-formatting 2>/dev/null || true; else ls -1 "$base/contract_version_1" 2>/dev/null || true; fi; printf "===TMUX===\n"; command -v tmux >/dev/null 2>&1 && tmux list-sessions -F "#{session_name}|||#{session_windows}|||#{session_attached}" 2>/dev/null || true'"##.to_owned()
    };
    let out = ssh.exec(&cmd).await?;
    if out.exit_status != 0 {
        return Err(DiscoveryError::CommandFailed {
            status: out.exit_status,
            stderr: out.stderr.trim().to_owned(),
        });
    }
    Ok(parse_combined_sessions(&out.stdout))
}

/// Fetch Zellij tabs and panes concurrently over the shared `SshClient`.
pub async fn list_session_layout(
    ssh: &SshClient,
    sock_dir: Option<&str>,
    session: &str,
) -> Result<(Vec<TabEntry>, Vec<PaneEntry>), DiscoveryError> {
    tokio::try_join!(
        list_tabs(ssh, sock_dir, session),
        list_panes(ssh, sock_dir, session)
    )
}

/// Create a new background Zellij session (`zellij attach --create-background <name>`).
pub async fn create_zellij_session(
    ssh: &SshClient,
    sock_dir: Option<&str>,
    name: &str,
) -> Result<(), DiscoveryError> {
    let prefix = zellij_env_prefix(sock_dir);
    let cmd = format!(
        "{prefix}zellij attach --create-background {}",
        shell_quote(name)
    );
    let out = ssh.exec(&cmd).await?;
    if out.exit_status != 0 {
        return Err(DiscoveryError::CommandFailed {
            status: out.exit_status,
            stderr: out.stderr.trim().to_owned(),
        });
    }

    Ok(())
}
/// Capture short plain-text screen previews (last `max_lines` non-empty lines) for the requested
/// Zellij terminal pane IDs in a single batched SSH exec round-trip (used by the Exposé pane overview).
pub async fn dump_pane_previews(
    ssh: &SshClient,
    sock_dir: Option<&str>,
    session: &str,
    pane_ids: &[u32],
    max_lines: usize,
) -> Result<std::collections::HashMap<u32, String>, DiscoveryError> {
    if pane_ids.is_empty() {
        return Ok(std::collections::HashMap::new());
    }
    let prefix = zellij_env_prefix(sock_dir);
    let sess_q = shell_quote(session);
    let mut script = String::new();
    for &id in pane_ids {
        use std::fmt::Write;
        let _ = write!(
            &mut script,
            "printf '===PANE:{id}===\\n'; {prefix}zellij -s {sess_q} action dump-screen -p terminal_{id} 2>/dev/null || true; printf '\\n'; "
        );
    }
    let cmd = format!("sh -c {}", shell_quote(&script));
    let out = ssh.exec(&cmd).await?;
    Ok(parse_pane_previews(&out.stdout, max_lines))
}

/// Parse tagged `===PANE:<id>===` blocks into trimmed tail previews per pane id.
pub fn parse_pane_previews(
    stdout: &str,
    max_lines: usize,
) -> std::collections::HashMap<u32, String> {
    let mut map = std::collections::HashMap::new();
    let mut current_id: Option<u32> = None;
    let mut buf: Vec<&str> = Vec::new();

    let flush = |id: Option<u32>,
                 lines: &mut Vec<&str>,
                 map: &mut std::collections::HashMap<u32, String>| {
        if let Some(pid) = id {
            let trimmed: Vec<&str> = lines
                .iter()
                .map(|l| l.trim_end())
                .filter(|l| !l.trim().is_empty())
                .collect();
            let keep = max_lines.max(1);
            let start = trimmed.len().saturating_sub(keep);
            map.insert(pid, trimmed[start..].join("\n"));
        }
        lines.clear();
    };

    for line in stdout.lines() {
        if let Some(rest) = line.strip_prefix("===PANE:") {
            if let Some(id_str) = rest.strip_suffix("===") {
                if let Ok(id) = id_str.parse::<u32>() {
                    flush(current_id, &mut buf, &mut map);
                    current_id = Some(id);
                    continue;
                }
            }
        }
        if current_id.is_some() {
            buf.push(line);
        }
    }
    flush(current_id, &mut buf, &mut map);
    map
}
pub async fn list_panes(
    ssh: &SshClient,
    sock_dir: Option<&str>,
    session: &str,
) -> Result<Vec<PaneEntry>, DiscoveryError> {
    let prefix = zellij_env_prefix(sock_dir);
    let cmd = format!(
        "{prefix}zellij -s {} action list-panes --all --json",
        shell_quote(session)
    );
    let out = ssh.exec(&cmd).await?;
    if out.exit_status != 0 {
        return Err(DiscoveryError::CommandFailed {
            status: out.exit_status,
            stderr: out.stderr.trim().to_owned(),
        });
    }
    parse_panes_json(&out.stdout)
}

pub async fn list_panes_fast(
    ssh: &SshClient,
    sock_dir: Option<&str>,
    session: &str,
) -> Result<Vec<PaneEntry>, DiscoveryError> {
    let prefix = zellij_env_prefix(sock_dir);
    let cmd = format!(
        "{prefix}zellij -s {} action list-panes -t -s -g",
        shell_quote(session)
    );
    let out = ssh.exec(&cmd).await?;
    if out.exit_status != 0 {
        return Err(DiscoveryError::CommandFailed {
            status: out.exit_status,
            stderr: out.stderr.trim().to_owned(),
        });
    }
    Ok(parse_panes_table(&out.stdout))
}

pub async fn list_tabs(
    ssh: &SshClient,
    sock_dir: Option<&str>,
    session: &str,
) -> Result<Vec<TabEntry>, DiscoveryError> {
    let prefix = zellij_env_prefix(sock_dir);
    let cmd = format!(
        "{prefix}zellij -s {} action list-tabs --json",
        shell_quote(session)
    );
    let out = ssh.exec(&cmd).await?;
    if out.exit_status != 0 {
        return Err(DiscoveryError::CommandFailed {
            status: out.exit_status,
            stderr: out.stderr.trim().to_owned(),
        });
    }
    parse_tabs_json(&out.stdout)
}

/// Launch a command in an existing session via `zellij -s S run ...`.
pub async fn run_command(
    ssh: &SshClient,
    sock_dir: Option<&str>,
    session: &str,
    name: Option<&str>,
    cwd: Option<&str>,
    command: &[String],
) -> Result<(), DiscoveryError> {
    let prefix = zellij_env_prefix(sock_dir);
    let mut cmd = format!("{prefix}zellij -s {} run", shell_quote(session));
    if let Some(n) = name {
        cmd.push_str(&format!(" --name {}", shell_quote(n)));
    }
    if let Some(dir) = cwd {
        cmd.push_str(&format!(" --cwd {}", shell_quote(dir)));
    }
    cmd.push_str(" --");
    for arg in command {
        cmd.push(' ');
        cmd.push_str(&shell_quote(arg));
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

#[cfg(test)]
mod tests {
    use super::*;

    const PANES_JSON: &str = include_str!("fixtures/list_panes.json");
    const PANES_TABLE: &str = include_str!("fixtures/list_panes_tsg.txt");
    const SMALL_TABLE: &str = include_str!("fixtures/list_panes.txt");

    #[test]
    fn session_list_drops_web_server_bus_exited_and_blanks() {
        let sessions = parse_session_list(
            "personal [Created 3days ago] (current)\n\
             old [Created 10days ago] (EXITED - attach to resurrect)\n\
             web_server_bus\n\
             .desk\n\
             \n\
             phone \n",
        );
        let names: Vec<&str> = sessions.iter().map(|s| s.name.as_str()).collect();
        assert_eq!(names, vec!["personal", "phone"]);
    }

    #[test]
    fn combined_sessions_parses_zellij_and_tmux_variants() {
        let both = "===ZELLIJ===\npersonal\nweb_server_bus\n===TMUX===\ndev\t3\t1\nops\t1\t0\n";
        let parsed = parse_combined_sessions(both);
        assert_eq!(parsed.len(), 3);
        assert_eq!(parsed[0].name, "personal");
        assert_eq!(parsed[0].mux, MuxKind::Zellij);
        assert_eq!(parsed[1].name, "dev");
        assert_eq!(parsed[1].mux, MuxKind::Tmux);
        assert_eq!(parsed[1].window_count, Some(3));
        assert!(parsed[1].attached);
        assert_eq!(parsed[2].name, "ops");
        assert_eq!(parsed[2].mux, MuxKind::Tmux);
        assert_eq!(parsed[2].window_count, Some(1));
        assert!(!parsed[2].attached);

        let zellij_only = "===ZELLIJ===\nwork\n===TMUX===\n";
        let parsed = parse_combined_sessions(zellij_only);
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].mux, MuxKind::Zellij);

        let tmux_only = "===ZELLIJ===\n===TMUX===\nmain\t2\t0\n";
        let parsed = parse_combined_sessions(tmux_only);
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].mux, MuxKind::Tmux);
        assert_eq!(parsed[0].window_count, Some(2));
    }

    #[test]
    fn panes_json_filters_plugins_and_flips_cursor_xy_to_row_col() {
        let panes = parse_panes_json(PANES_JSON).expect("fixture parses");
        assert_eq!(panes.len(), 2);
        let shell = &panes[0];
        assert_eq!(shell.id, 0);
        assert_eq!(shell.title, "Pane #1");
        assert_eq!(shell.command, "/bin/sh");
        assert_eq!(shell.cwd, "/home/erik/dev/zellij-native");
        assert_eq!((shell.x, shell.y), (0, 0));
        assert_eq!((shell.cols, shell.rows), (50, 25));
        assert_eq!((shell.content_cols, shell.content_rows), (50, 23));
        assert_eq!(shell.cursor, Some((1, 2)));
        assert!(shell.focused && !shell.floating && !shell.exited && !shell.suppressed);

        let watcher = &panes[1];
        assert_eq!(watcher.id, 1);
        assert_eq!(watcher.title, "watcher");
        assert_eq!(watcher.command, "sleep 300");
        assert_eq!((watcher.x, watcher.y), (0, 25));
        assert!(!watcher.focused);
    }

    #[test]
    fn panes_table_parses_fourteen_panes_and_rejects_wrong_shape() {
        let panes = parse_panes_table(PANES_TABLE);
        assert_eq!(panes.len(), 14);
        assert_eq!((panes[0].id, panes[0].tab_id, panes[0].tab_position), (33, 2, 0));
        assert_eq!(panes[0].title, "✳ devvm-ec2-staging-setup");
        assert_eq!((panes[0].cols, panes[0].rows), (142, 26));
        assert_eq!(parse_panes_table(SMALL_TABLE), vec![]);
        assert_eq!(parse_panes_table(""), vec![]);
    }

    #[test]
    fn tabs_json_parses_geometry_and_bell() {
        let raw = r#"[{
            "position": 1,
            "name": "ansible-mac",
            "active": true,
            "other_focused_clients": [2],
            "viewport_rows": 48,
            "viewport_columns": 201,
            "display_area_rows": 50,
            "display_area_columns": 201,
            "selectable_tiled_panes_count": 4,
            "selectable_floating_panes_count": 1,
            "tab_id": 22,
            "has_bell_notification": false,
            "is_flashing_bell": true
        }]"#;
        let tabs = parse_tabs_json(raw).expect("tabs parse");
        assert_eq!(tabs.len(), 1);
        assert_eq!(tabs[0].tab_id, 22);
        assert_eq!(tabs[0].name, "ansible-mac");
        assert_eq!((tabs[0].viewport_cols, tabs[0].viewport_rows), (201, 48));
        assert_eq!(tabs[0].other_focused_clients, vec![2]);
        assert!(tabs[0].has_bell);
    }
}
