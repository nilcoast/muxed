//! Agent presets (`~/.config/zj-mobile/presets.kdl`), agent status classification from pane
//! exit state + Claude Code title prefix (`working`/`waiting`/`done`), launch commands, and
//! `zjm://host/session/pane` deep link parsing.

use serde::{Deserialize, Serialize};
use thiserror::Error;

use crate::discovery::{self, shell_quote, DiscoveryError, MuxKind, PaneEntry};
use crate::ssh::{SshClient, SshError};
use crate::tmux;
#[derive(Debug, Error)]
pub enum AgentError {
    #[error("ssh error: {0}")]
    Ssh(#[from] SshError),
    #[error("discovery error: {0}")]
    Discovery(#[from] DiscoveryError),
    #[error("preset parse error: {0}")]
    Parse(String),
    #[error("remote command failed (status {status}): {stderr}")]
    CommandFailed { status: u32, stderr: String },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum AgentStatus {
    Working,
    Waiting,
    Done,
    ExitedOk,
    ExitedError,
    Unknown,
}

/// Classify a pane's agent status from `exited`/`exit_status` and pane title prefix
/// (`working`, `waiting`, `done`, case-insensitive, optionally preceded by a spinner/symbol).
pub fn classify_pane_status(pane: &PaneEntry) -> AgentStatus {
    if pane.exited {
        return match pane.exit_status {
            Some(0) => AgentStatus::ExitedOk,
            Some(_) => AgentStatus::ExitedError,
            None => AgentStatus::Done,
        };
    }

    let trimmed = pane.title.trim_start();
    // Skip an optional leading status emoji/symbol (e.g. "✳ ", "⏳ ", "● ") before checking word.
    let without_symbol = trimmed
        .split_once(' ')
        .and_then(|(head, rest)| {
            if !head.is_empty() && !head.chars().all(|c| c.is_ascii_alphanumeric()) {
                Some(rest.trim_start())
            } else {
                None
            }
        })
        .unwrap_or(trimmed);

    for candidate in [trimmed, without_symbol] {
        let lower = candidate.to_ascii_lowercase();
        if starts_with_token(&lower, "working") {
            return AgentStatus::Working;
        }
        if starts_with_token(&lower, "waiting") {
            return AgentStatus::Waiting;
        }
        if starts_with_token(&lower, "done") {
            return AgentStatus::Done;
        }
    }

    AgentStatus::Unknown
}

fn starts_with_token(s: &str, token: &str) -> bool {
    let Some(rest) = s.strip_prefix(token) else {
        return false;
    };
    rest.is_empty()
        || rest.starts_with(':')
        || rest.starts_with(' ')
        || rest.starts_with('-')
        || rest.starts_with('·')
        || rest.starts_with('|')
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum LaunchTarget {
    /// Launch a pane in an existing session via `zellij -s <session> run ...`.
    Session(String),
    /// Create/attach a background session via `zellij attach -b <session> -- <cmd>`.
    NewSession(String),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentPreset {
    pub name: String,
    pub cwd: Option<String>,
    pub cmd: Vec<String>,
    pub target: LaunchTarget,
}

/// Minimal dependency-free parser for `~/.config/zj-mobile/presets.kdl`.
///
/// Format:
/// ```kdl
/// preset "claude-repo" {
///     cwd "/home/erik/dev/zj-mobile"
///     cmd "claude" "--dangerously-skip-permissions"
///     target "session:phone"
/// }
/// ```
/// `target` accepts `"session:<name>"` (default, runs in existing session) or
/// `"new:<name>"` (`zellij attach -b <name>`). Plain `"<name>"` maps to `Session(name)`.
pub fn parse_presets_kdl(input: &str) -> Result<Vec<AgentPreset>, AgentError> {
    let mut presets = Vec::new();
    let mut current: Option<PresetBuilder> = None;

    for (line_no, raw_line) in input.lines().enumerate() {
        let line = strip_kdl_comment(raw_line).trim();
        if line.is_empty() {
            continue;
        }

        if let Some(builder) = &mut current {
            if line == "}" {
                presets.push(builder.clone().build(line_no + 1)?);
                current = None;
                continue;
            }
            let tokens = tokenize_kdl_line(line)
                .map_err(|e| AgentError::Parse(format!("line {}: {e}", line_no + 1)))?;
            if tokens.is_empty() {
                continue;
            }
            match tokens[0].as_str() {
                "cwd" => {
                    let val = tokens.get(1).ok_or_else(|| {
                        AgentError::Parse(format!("line {}: cwd missing value", line_no + 1))
                    })?;
                    builder.cwd = Some(val.clone());
                }
                "cmd" => {
                    if tokens.len() < 2 {
                        return Err(AgentError::Parse(format!(
                            "line {}: cmd requires at least one argument",
                            line_no + 1
                        )));
                    }
                    builder.cmd = tokens[1..].to_vec();
                }
                "target" => {
                    let val = tokens.get(1).ok_or_else(|| {
                        AgentError::Parse(format!("line {}: target missing value", line_no + 1))
                    })?;
                    builder.target = Some(parse_target(val));
                }
                other => {
                    return Err(AgentError::Parse(format!(
                        "line {}: unknown preset property `{other}`",
                        line_no + 1
                    )));
                }
            }
            continue;
        }

        if let Some(rest) = line.strip_prefix("preset") {
            let trimmed = rest.trim();
            let without_brace = trimmed
                .strip_suffix('{')
                .ok_or_else(|| AgentError::Parse(format!("line {}: expected `{{`", line_no + 1)))?
                .trim();
            let tokens = tokenize_kdl_line(without_brace)
                .map_err(|e| AgentError::Parse(format!("line {}: {e}", line_no + 1)))?;
            let name = tokens
                .first()
                .ok_or_else(|| AgentError::Parse(format!("line {}: preset missing name", line_no + 1)))?;
            current = Some(PresetBuilder {
                name: name.clone(),
                cwd: None,
                cmd: Vec::new(),
                target: None,
            });
        } else {
            return Err(AgentError::Parse(format!(
                "line {}: expected `preset \"NAME\" {{`",
                line_no + 1
            )));
        }
    }

    if let Some(builder) = current {
        return Err(AgentError::Parse(format!(
            "unclosed preset block `{}`",
            builder.name
        )));
    }

    Ok(presets)
}

#[derive(Clone)]
struct PresetBuilder {
    name: String,
    cwd: Option<String>,
    cmd: Vec<String>,
    target: Option<LaunchTarget>,
}

impl PresetBuilder {
    fn build(self, line_no: usize) -> Result<AgentPreset, AgentError> {
        if self.cmd.is_empty() {
            return Err(AgentError::Parse(format!(
                "line {line_no}: preset `{}` missing `cmd`",
                self.name
            )));
        }
        let target = self
            .target
            .unwrap_or_else(|| LaunchTarget::Session("phone".to_owned()));
        Ok(AgentPreset {
            name: self.name,
            cwd: self.cwd,
            cmd: self.cmd,
            target,
        })
    }
}

fn parse_target(raw: &str) -> LaunchTarget {
    if let Some(name) = raw.strip_prefix("new:") {
        LaunchTarget::NewSession(name.to_owned())
    } else if let Some(name) = raw.strip_prefix("session:") {
        LaunchTarget::Session(name.to_owned())
    } else {
        LaunchTarget::Session(raw.to_owned())
    }
}

fn strip_kdl_comment(line: &str) -> &str {
    let mut in_quotes = false;
    let mut escaped = false;
    let bytes = line.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if in_quotes {
            if escaped {
                escaped = false;
            } else if b == b'\\' {
                escaped = true;
            } else if b == b'"' {
                in_quotes = false;
            }
        } else if b == b'"' {
            in_quotes = true;
        } else if b == b'/' && i + 1 < bytes.len() && bytes[i + 1] == b'/' {
            return &line[..i];
        }
        i += 1;
    }
    line
}

fn tokenize_kdl_line(line: &str) -> Result<Vec<String>, String> {
    let mut out = Vec::new();
    let mut chars = line.chars().peekable();
    while let Some(&ch) = chars.peek() {
        if ch.is_whitespace() {
            chars.next();
            continue;
        }
        if ch == '"' {
            chars.next();
            let mut s = String::new();
            let mut closed = false;
            while let Some(c) = chars.next() {
                if c == '\\' {
                    match chars.next() {
                        Some('n') => s.push('\n'),
                        Some('t') => s.push('\t'),
                        Some('"') => s.push('"'),
                        Some('\\') => s.push('\\'),
                        Some(other) => s.push(other),
                        None => return Err("unterminated escape".into()),
                    }
                } else if c == '"' {
                    closed = true;
                    break;
                } else {
                    s.push(c);
                }
            }
            if !closed {
                return Err("unterminated string".into());
            }
            out.push(s);
        } else {
            let mut s = String::new();
            while let Some(&c) = chars.peek() {
                if c.is_whitespace() {
                    break;
                }
                s.push(c);
                chars.next();
            }
            out.push(s);
        }
    }
    Ok(out)
}

/// Fetch and parse `~/.config/zj-mobile/presets.kdl` from the remote host.
/// Returns an empty list if the file does not exist yet.
pub async fn load_remote_presets(ssh: &SshClient) -> Result<Vec<AgentPreset>, AgentError> {
    let cmd = r#"sh -c 'f="${XDG_CONFIG_HOME:-$HOME/.config}/zj-mobile/presets.kdl"; [ -f "$f" ] && cat "$f" || true'"#;
    let out = ssh.exec(cmd).await?;
    if out.exit_status != 0 {
        return Err(AgentError::CommandFailed {
            status: out.exit_status,
            stderr: out.stderr.trim().to_owned(),
        });
    }
    if out.stdout.trim().is_empty() {
        return Ok(Vec::new());
    }
    parse_presets_kdl(&out.stdout)
}

/// Launch an `AgentPreset` on the remote host.
pub async fn launch_preset(
    ssh: &SshClient,
    sock_dir: Option<&str>,
    preset: &AgentPreset,
    session_override: Option<&str>,
) -> Result<String, AgentError> {
    if let Some(sess) = session_override {
        discovery::run_command(
            ssh,
            sock_dir,
            sess,
            Some(&preset.name),
            preset.cwd.as_deref(),
            &preset.cmd,
        )
        .await?;
        return Ok(sess.to_owned());
    }

    match &preset.target {
        LaunchTarget::Session(sess) => {
            discovery::run_command(
                ssh,
                sock_dir,
                sess,
                Some(&preset.name),
                preset.cwd.as_deref(),
                &preset.cmd,
            )
            .await?;
            Ok(sess.clone())
        }
        LaunchTarget::NewSession(sess) => {
            let prefix = sock_dir
                .map(|d| {
                    let base = d.strip_suffix("/contract_version_1").unwrap_or(d);
                    format!("ZELLIJ_SOCKET_DIR={} ", shell_quote(base))
                })
                .unwrap_or_default();
            let cd = preset
                .cwd
                .as_deref()
                .map(|d| format!("cd {} && ", shell_quote(d)))
                .unwrap_or_default();
            let create = format!("{cd}{prefix}zellij attach -b {}", shell_quote(sess));
            let out = ssh.exec(&create).await?;
            if out.exit_status != 0 {
                return Err(AgentError::CommandFailed {
                    status: out.exit_status,
                    stderr: out.stderr.trim().to_owned(),
                });
            }
            discovery::run_command(
                ssh,
                sock_dir,
                sess,
                Some(&preset.name),
                preset.cwd.as_deref(),
                &preset.cmd,
            )
            .await?;
            Ok(sess.clone())
        }
    }
}

/// Launch an `AgentPreset` targeting either Zellij or Tmux.
pub async fn launch_preset_in_mux(
    ssh: &SshClient,
    sock_dir: Option<&str>,
    preset: &AgentPreset,
    session_override: Option<&str>,
    mux: MuxKind,
) -> Result<String, AgentError> {
    if mux == MuxKind::Zellij {
        return launch_preset(ssh, sock_dir, preset, session_override).await;
    }
    let target_session = if let Some(sess) = session_override {
        sess.to_owned()
    } else {
        match &preset.target {
            LaunchTarget::Session(sess) => sess.clone(),
            LaunchTarget::NewSession(sess) => {
                tmux::create_session(ssh, sess).await?;
                sess.clone()
            }
        }
    };
    tmux::run_command(
        ssh,
        &target_session,
        Some(&preset.name),
        preset.cwd.as_deref(),
        &preset.cmd,
    )
    .await?;
    Ok(target_session)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeepLink {
    pub host: String,
    pub session: String,
    pub pane_id: Option<u32>,
}

/// Parse `muxed://<host>/<session>[/<pane_id>]` or `zjm://<host>/<session>[/<pane_id>]`
/// (accepts numeric or `terminal_N` pane segment).
pub fn parse_deep_link(url: &str) -> Option<DeepLink> {
    let rest = url
        .strip_prefix("muxed://")
        .or_else(|| url.strip_prefix("zjm://"))?;
    let mut parts = rest.split('/').filter(|s| !s.is_empty());
    let host = parts.next()?.to_owned();
    let session = parts.next()?.to_owned();
    let pane_id = match parts.next() {
        Some(raw) => {
            let stripped = raw.strip_prefix("terminal_").unwrap_or(raw);
            Some(stripped.parse::<u32>().ok()?)
        }
        None => None,
    };
    Some(DeepLink {
        host,
        session,
        pane_id,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_pane(title: &str, exited: bool, exit_status: Option<i32>) -> PaneEntry {
        PaneEntry {
            id: 1,
            tab_id: 0,
            tab_position: 0,
            tab_name: "agents".into(),
            title: title.into(),
            command: "claude".into(),
            cwd: "/tmp".into(),
            x: 0,
            y: 0,
            cols: 80,
            rows: 24,
            content_cols: 80,
            content_rows: 24,
            focused: false,
            floating: false,
            fullscreen: false,
            exited,
            exit_status,
            suppressed: false,
            cursor: None,
        }
    }

    #[test]
    fn classify_status_handles_prefixes_symbols_and_exit_codes() {
        assert_eq!(
            classify_pane_status(&sample_pane("working: refactor ssh", false, None)),
            AgentStatus::Working
        );
        assert_eq!(
            classify_pane_status(&sample_pane("⏳ waiting: approve tool", false, None)),
            AgentStatus::Waiting
        );
        assert_eq!(
            classify_pane_status(&sample_pane("✓ done - PR ready", false, None)),
            AgentStatus::Done
        );
        assert_eq!(
            classify_pane_status(&sample_pane("working: finished", true, Some(0))),
            AgentStatus::ExitedOk
        );
        assert_eq!(
            classify_pane_status(&sample_pane("claude", true, Some(1))),
            AgentStatus::ExitedError
        );
        assert_eq!(
            classify_pane_status(&sample_pane("vim README.md", false, None)),
            AgentStatus::Unknown
        );
    }

    #[test]
    fn parse_presets_kdl_reads_multiple_entries() {
        let kdl = r#"
// Host agent presets
preset "claude-zj" {
    cwd "/home/erik/dev/zj-mobile"
    cmd "claude" "--model" "opus"
    target "session:phone"
}

preset "codex-scratch" {
    cwd "/tmp"
    cmd "codex"
    target "new:agents"
}
"#;
        let presets = parse_presets_kdl(kdl).expect("valid presets");
        assert_eq!(presets.len(), 2);
        assert_eq!(presets[0].name, "claude-zj");
        assert_eq!(presets[0].cwd.as_deref(), Some("/home/erik/dev/zj-mobile"));
        assert_eq!(presets[0].cmd, vec!["claude", "--model", "opus"]);
        assert_eq!(presets[0].target, LaunchTarget::Session("phone".into()));
        assert_eq!(presets[1].target, LaunchTarget::NewSession("agents".into()));
    }

    #[test]
    fn parse_deep_link_parses_host_session_and_optional_pane() {
        assert_eq!(
            parse_deep_link("zjm://framework-desktop/personal/terminal_50"),
            Some(DeepLink {
                host: "framework-desktop".into(),
                session: "personal".into(),
                pane_id: Some(50),
            })
        );
        assert_eq!(
            parse_deep_link("zjm://framework-desktop/phone/7"),
            Some(DeepLink {
                host: "framework-desktop".into(),
                session: "phone".into(),
                pane_id: Some(7),
            })
        );
        assert_eq!(
            parse_deep_link("zjm://framework-desktop/phone"),
            Some(DeepLink {
                host: "framework-desktop".into(),
                session: "phone".into(),
                pane_id: None,
            })
        );
        assert_eq!(
            parse_deep_link("muxed://devbox/work/42"),
            Some(DeepLink {
                host: "devbox".into(),
                session: "work".into(),
                pane_id: Some(42),
            })
        );
        assert_eq!(parse_deep_link("https://example.com/a/b"), None);
    }
}
