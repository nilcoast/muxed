use std::path::PathBuf;
use std::time::Duration;

use anyhow::{bail, Context, Result};
use clap::{Parser, Subcommand, ValueEnum};
use tokio::time::timeout;
use tracing_subscriber::EnvFilter;
use zjm_core::actions::{self, PaneAction};
use zjm_core::agents;
use zjm_core::discovery::{self, MuxKind};
use zjm_core::drive::{DriveEvent, DriveOpts, DriveSession};
use zjm_core::resilience::{
    LinkState, ResiliencePolicy, ResilientWatch, ResilientWatchEvent,
};
use zjm_core::ssh::{ConnectOpts, SshClient};
use zjm_core::term::GridSnapshot;
use zjm_core::tmux::{self, TmuxDriveSession};
use zjm_core::watch::{WatchEvent, WatchSession};

#[derive(ValueEnum, Debug, Clone, Copy, PartialEq, Eq)]
enum MuxArg {
    Auto,
    Zellij,
    Tmux,
}
#[derive(Parser, Debug)]
#[command(name = "zjm", about = "Headless CLI driver for zjm-core")]
struct Cli {
    #[arg(long, global = true, default_value_t = 22)]
    port: u16,

    #[arg(long, short = 'u', global = true)]
    user: Option<String>,

    #[arg(long, short = 'i', global = true)]
    identity: Option<PathBuf>,

    #[arg(long, global = true)]
    sock_dir: Option<String>,

    #[arg(long, global = true, default_value_t = false)]
    no_socat_fallback: bool,

    #[arg(long, global = true, default_value_t = false)]
    json: bool,


    /// Multiplexer backend to target (`auto`, `zellij`, `tmux`)
    #[arg(long, global = true, value_enum, default_value_t = MuxArg::Auto)]
    mux: MuxArg,
    #[command(subcommand)]
    cmd: Cmd,
}

#[derive(Subcommand, Debug)]
enum Cmd {
    /// Run a command over SSH exec
    Exec { host: String, command: String },
    /// List active zellij sessions on a host
    Sessions { host: String },
    /// List terminal panes in a session
    Panes {
        host: String,
        session: String,
        /// Use fast `-t -s -g` table poll (omits command/cwd/cursor)
        #[arg(long, default_value_t = false)]
        fast: bool,
    },
    /// List tabs in a session
    Tabs { host: String, session: String },
    /// Watch a pane via SubscribeToPaneRenders -> libghostty-vt RenderState
    Watch {
        host: String,
        session: String,
        /// Pane id (`50` or `terminal_50`)
        pane: String,
        #[arg(long, default_value_t = true)]
        ansi: bool,
        /// Number of frames to capture before exiting (0 = stream until closed/Ctrl-C)
        #[arg(long, default_value_t = 1)]
        frames: usize,
        #[arg(long, default_value_t = 10)]
        timeout_secs: u64,
        /// Use the M2 reconnect state machine (resubscribes automatically after TCP drops)
        #[arg(long, default_value_t = false)]
        reconnect: bool,
        /// Keepalive probe interval in seconds (when --reconnect is enabled)
        #[arg(long, default_value_t = 5)]
        keepalive_secs: u64,
        /// Exit successfully after observing this many `Reconnecting -> Live` initial snapshots
        #[arg(long)]
        expect_reconnects: Option<usize>,
    },
    /// Drive a session via AttachClient + libghostty-vt RenderState
    Drive {
        host: String,
        session: String,
        #[arg(long, default_value_t = 60)]
        cols: u16,
        #[arg(long, default_value_t = 24)]
        rows: u16,
        #[arg(long)]
        tab: Option<u32>,
        #[arg(long)]
        pane: Option<u32>,
        #[arg(long, default_value_t = true)]
        single_pane: bool,
        #[arg(long, default_value_t = true)]
        fit: bool,
        /// Text/command to send once first Render arrives (newline sent automatically with --enter)
        #[arg(long)]
        send: Option<String>,
        #[arg(long, default_value_t = true)]
        enter: bool,
        /// Wait until rendered libghostty-vt grid plain text contains this substring
        #[arg(long)]
        expect: Option<String>,
        /// Max frames to read if --expect is not set (default 1)
        #[arg(long, default_value_t = 1)]
        frames: usize,
        #[arg(long, default_value_t = 10)]
        timeout_secs: u64,
    },
    /// Run a command in a new pane in an existing session (`zellij -s S run ...`)
    Run {
        host: String,
        session: String,
        #[arg(long, short = 'n')]
        name: Option<String>,
        #[arg(long)]
        cwd: Option<String>,
        #[arg(required = true, trailing_var_arg = true, allow_hyphen_values = true)]
        command: Vec<String>,
    },
    /// Write characters directly to a pane without attaching (`WriteCharsToPaneId`)
    Write {
        host: String,
        session: String,
        pane: String,
        chars: String,
    },
    /// List agent presets from remote ~/.config/zj-mobile/presets.kdl
    Presets { host: String },
    /// Launch a named preset from remote ~/.config/zj-mobile/presets.kdl
    Launch {
        host: String,
        preset: String,
        /// Override target session
        #[arg(long)]
        session: Option<String>,
    },
}

fn default_user() -> String {
    std::env::var("USER")
        .or_else(|_| std::env::var("LOGNAME"))
        .unwrap_or_else(|_| "root".into())
}

fn connect_opts(cli: &Cli, host: &str) -> ConnectOpts {
    let mut opts = ConnectOpts::new(host, cli.user.clone().unwrap_or_else(default_user));
    opts.port = cli.port;
    opts.key_path = cli.identity.clone();
    opts.allow_socat_fallback = !cli.no_socat_fallback;
    opts
}

fn parse_pane_id(raw: &str) -> Result<u32> {
    let stripped = raw.strip_prefix("terminal_").unwrap_or(raw);
    stripped
        .parse::<u32>()
        .with_context(|| format!("invalid pane id `{raw}` (expected integer or terminal_N)"))
}

fn print_snapshot(snap: &GridSnapshot, header: &str) {
    let cursor = snap
        .cursor
        .map(|c| format!("({}, {}, vis={})", c.col, c.row, c.visible))
        .unwrap_or_else(|| "none".into());
    println!("{header} size={}x{} cursor={cursor}", snap.cols, snap.rows);
    for (idx, line) in snap.plain_lines().iter().enumerate() {
        if !line.is_empty() {
            println!("{idx:>3}| {line}");
        }
    }
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(EnvFilter::from_default_env())
        .with_writer(std::io::stderr)
        .init();

    let cli = Cli::parse();

    match &cli.cmd {
        Cmd::Exec { host, command } => {
            let ssh = SshClient::connect(connect_opts(&cli, host)).await?;
            let out = ssh.exec(command).await?;
            print!("{}", out.stdout);
            if !out.stderr.is_empty() {
                eprint!("{}", out.stderr);
            }
            if out.exit_status != 0 {
                bail!("remote command exited with {}", out.exit_status);
            }
        }
        Cmd::Sessions { host } => {
            let ssh = SshClient::connect(connect_opts(&cli, host)).await?;
            let sessions = match cli.mux {
                MuxArg::Zellij => discovery::list_sessions(&ssh, cli.sock_dir.as_deref()).await?,
                MuxArg::Tmux => {
                    let all = discovery::list_all_sessions(&ssh, cli.sock_dir.as_deref()).await?;
                    all.into_iter().filter(|s| s.mux == MuxKind::Tmux).collect()
                }
                MuxArg::Auto => {
                    if cli.sock_dir.is_some() {
                        discovery::list_all_sessions(&ssh, cli.sock_dir.as_deref()).await?
                    } else {
                        discovery::list_all_sessions(&ssh, None).await?
                    }
                }
            };
            if cli.json {
                println!("{}", serde_json::to_string_pretty(&sessions)?);
            } else {
                for s in sessions {
                    match cli.mux {
                        MuxArg::Auto if s.mux == MuxKind::Tmux => {
                            let wins = s
                                .window_count
                                .map(|w| format!(" ({w}w)"))
                                .unwrap_or_default();
                            println!("{} [tmux]{wins}", s.name);
                        }
                        _ => println!("{}", s.name),
                    }
                }
            }
        }
        Cmd::Panes {
            host,
            session,
            fast,
        } => {
            let ssh = SshClient::connect(connect_opts(&cli, host)).await?;
            let mux = resolve_mux(&ssh, cli.mux, cli.sock_dir.as_deref(), session).await?;
            let panes = match mux {
                MuxKind::Zellij => {
                    if *fast {
                        discovery::list_panes_fast(&ssh, cli.sock_dir.as_deref(), session).await?
                    } else {
                        discovery::list_panes(&ssh, cli.sock_dir.as_deref(), session).await?
                    }
                }
                MuxKind::Tmux => tmux::list_panes(&ssh, session).await?,
            };
            if cli.json {
                println!("{}", serde_json::to_string_pretty(&panes)?);
            } else {
                for p in panes {
                    let focus = if p.focused { "*" } else { " " };
                    let state = if p.exited { "exited" } else { "live" };
                    let prefix = if mux == MuxKind::Tmux { "%" } else { "terminal_" };
                    println!(
                        "{focus} {prefix}{:<4} tab={}:{}  {}x{}  [{}]  {}  ({})",
                        p.id,
                        p.tab_position,
                        p.tab_name,
                        p.content_cols,
                        p.content_rows,
                        state,
                        p.title,
                        p.command
                    );
                }
            }
        }
        Cmd::Tabs { host, session } => {
            let ssh = SshClient::connect(connect_opts(&cli, host)).await?;
            let mux = resolve_mux(&ssh, cli.mux, cli.sock_dir.as_deref(), session).await?;
            let tabs = match mux {
                MuxKind::Zellij => discovery::list_tabs(&ssh, cli.sock_dir.as_deref(), session).await?,
                MuxKind::Tmux => tmux::list_windows(&ssh, session).await?,
            };
            if cli.json {
                println!("{}", serde_json::to_string_pretty(&tabs)?);
            } else {
                for t in tabs {
                    let active = if t.active { "*" } else { " " };
                    let shared = if t.other_focused_clients.is_empty() {
                        ""
                    } else {
                        " [shared]"
                    };
                    println!(
                        "{active} tab#{} (id={}) {}  {}x{}  panes={}+{}{shared}",
                        t.position,
                        t.tab_id,
                        t.name,
                        t.viewport_cols,
                        t.viewport_rows,
                        t.tiled_panes,
                        t.floating_panes,
                    );
                }
            }
        }
        Cmd::Watch {
            host,
            session,
            pane,
            ansi,
            frames,
            timeout_secs,
            reconnect,
            keepalive_secs,
            expect_reconnects,
        } => {
            let pane_id = parse_pane_id(pane)?;
            if *reconnect || expect_reconnects.is_some() {
                let policy = ResiliencePolicy {
                    keepalive_interval: Duration::from_secs((*keepalive_secs).max(1)),
                    ..Default::default()
                };
                let mut rw = ResilientWatch::new(
                    connect_opts(&cli, host),
                    cli.sock_dir.clone(),
                    session.clone(),
                    pane_id,
                    *ansi,
                    None,
                    policy,
                );
                let deadline = Duration::from_secs(*timeout_secs);
                let target_reconnects = expect_reconnects.unwrap_or(0);
                let mut seen = 0usize;
                let mut reconnects_completed = 0usize;
                let mut waiting_reconnect_snapshot = false;

                loop {
                    let ev = if *frames == 0 && expect_reconnects.is_none() {
                        rw.next_event().await
                    } else {
                        timeout(deadline, rw.next_event())
                            .await
                            .context("timed out waiting for resilient watch event")?
                    };
                    let Some(ev) = ev else {
                        bail!("resilient watch ended (reconnects={reconnects_completed})");
                    };
                    match ev {
                        ResilientWatchEvent::State(tr) => {
                            println!(
                                "state {:?} -> {:?} reason={:?} elapsed_ms={}",
                                tr.from, tr.to, tr.reason, tr.elapsed_ms
                            );
                            if tr.to == LinkState::Reconnecting {
                                waiting_reconnect_snapshot = true;
                            }
                        }
                        ResilientWatchEvent::Frame {
                            pane_id,
                            is_initial,
                            snapshot,
                            first_frame_ms,
                        } => {
                            seen += 1;
                            let timing = first_frame_ms
                                .map(|ms| format!(" first_frame_ms={ms}"))
                                .unwrap_or_default();
                            print_snapshot(
                                &snapshot,
                                &format!(
                                    "frame#{seen} pane=terminal_{pane_id} initial={is_initial}{timing}"
                                ),
                            );
                            if waiting_reconnect_snapshot && is_initial {
                                waiting_reconnect_snapshot = false;
                                reconnects_completed += 1;
                                println!(
                                    "reconnect#{reconnects_completed} resubscribe snapshot received"
                                );
                                if target_reconnects > 0 && reconnects_completed >= target_reconnects
                                {
                                    break;
                                }
                            }
                            if expect_reconnects.is_none() && *frames > 0 && seen >= *frames {
                                break;
                            }
                        }
                        ResilientWatchEvent::PaneClosed { pane_id } => {
                            println!("pane terminal_{pane_id} closed");
                            break;
                        }
                        ResilientWatchEvent::Error(err) => {
                            eprintln!("resilient watch error: {err}");
                        }
                    }
                }
            } else {
                let ssh = SshClient::connect(connect_opts(&cli, host)).await?;
                let mut watch = WatchSession::open(
                    &ssh,
                    cli.sock_dir.as_deref(),
                    session,
                    pane_id,
                    None,
                    *ansi,
                    None,
                )
                .await?;
                let (cols, rows) = watch.size();
                println!(
                    "watch transport={:?} session={session} pane=terminal_{pane_id} geom={cols}x{rows}",
                    watch.transport()
                );

                let deadline = Duration::from_secs(*timeout_secs);
                let mut seen = 0usize;
                loop {
                    let ev = if *frames == 0 {
                        watch.next_event().await?
                    } else {
                        timeout(deadline, watch.next_event())
                            .await
                            .context("timed out waiting for watch frame")??
                    };
                    match ev {
                        WatchEvent::Frame {
                            pane_id,
                            is_initial,
                            snapshot,
                        } => {
                            seen += 1;
                            print_snapshot(
                                &snapshot,
                                &format!("frame#{seen} pane=terminal_{pane_id} initial={is_initial}"),
                            );
                            if *frames > 0 && seen >= *frames {
                                break;
                            }
                        }
                        WatchEvent::PaneClosed { pane_id } => {
                            println!("pane terminal_{pane_id} closed");
                            break;
                        }
                        WatchEvent::Closed => {
                            println!("watch stream closed");
                            break;
                        }
                    }
                }
            }
        }
        Cmd::Drive {
            host,
            session,
            cols,
            rows,
            tab,
            pane,
            single_pane,
            fit,
            send,
            enter,
            expect,
            frames,
            timeout_secs,
        } => {
            let ssh = SshClient::connect(connect_opts(&cli, host)).await?;
            let mux = resolve_mux(&ssh, cli.mux, cli.sock_dir.as_deref(), session).await?;
            let mut opts = DriveOpts::new(*cols, *rows);
            opts.tab_position_to_focus = *tab;
            opts.pane_to_focus = pane.map(|id| (id, false));
            opts.single_pane = *single_pane;
            opts.fit = *fit;

            enum CliDrive {
                Zellij(DriveSession),
                Tmux(TmuxDriveSession),
            }

            let mut drive = match mux {
                MuxKind::Zellij => {
                    let d = DriveSession::attach(&ssh, cli.sock_dir.as_deref(), session, opts).await?;
                    println!(
                        "drive transport={:?} session={session} geom={cols}x{rows}",
                        d.transport()
                    );
                    CliDrive::Zellij(d)
                }
                MuxKind::Tmux => {
                    let d = TmuxDriveSession::attach(&ssh, session, opts).await?;
                    println!("drive transport=TmuxCC session={session} geom={cols}x{rows}");
                    CliDrive::Tmux(d)
                }
            };

            let deadline = Duration::from_secs(*timeout_secs);
            let mut sent_input = false;
            let mut seen = 0usize;
            let mut matched = expect.is_none();
            let mut last_snap: Option<GridSnapshot> = None;

            let res = timeout(deadline, async {
                loop {
                    let ev = match &mut drive {
                        CliDrive::Zellij(d) => d.next_event().await?,
                        CliDrive::Tmux(d) => d.next_event().await?,
                    };
                    match ev {
                        DriveEvent::Frame {
                            snapshot,
                            raw_ansi_len,
                            clipboard_writes,
                        } => {
                            for clip in &clipboard_writes {
                                println!("osc52 clipboard: {clip:?}");
                            }
                            seen += 1;
                            if !sent_input {
                                sent_input = true;
                                if let Some(text) = send {
                                    match &mut drive {
                                        CliDrive::Zellij(d) => {
                                            d.send_text(text).await?;
                                            if *enter {
                                                d.send_text("\r").await?;
                                            }
                                        }
                                        CliDrive::Tmux(d) => {
                                            d.send_text(text).await?;
                                            if *enter {
                                                d.send_text("\r").await?;
                                            }
                                        }
                                    }
                                }
                            }
                            if let Some(needle) = expect {
                                if snapshot.plain_text().contains(needle) {
                                    matched = true;
                                }
                            }
                            print_snapshot(
                                &snapshot,
                                &format!("drive frame#{seen} ansi={raw_ansi_len}B"),
                            );
                            last_snap = Some(snapshot);
                            if matched && (expect.is_some() || (*frames > 0 && seen >= *frames)) {
                                break;
                            }
                        }
                        DriveEvent::ClipboardWrite(_) | DriveEvent::LayoutChanged(_) => {}
                        DriveEvent::Closed => {
                            if !matched {
                                bail!("drive stream closed before expected output appeared");
                            }
                            break;
                        }
                    }
                }
                Ok::<(), anyhow::Error>(())
            })
            .await;

            match res {
                Ok(inner) => inner?,
                Err(_) => {
                    let tail = last_snap
                        .map(|s| s.plain_text())
                        .unwrap_or_default();
                    bail!("drive timed out after {seen} frames (matched={matched}); last screen:\n{tail}");
                }
            }
        }
        Cmd::Run {
            host,
            session,
            name,
            cwd,
            command,
        } => {
            let ssh = SshClient::connect(connect_opts(&cli, host)).await?;
            let mux = resolve_mux(&ssh, cli.mux, cli.sock_dir.as_deref(), session).await?;
            match mux {
                MuxKind::Zellij => {
                    discovery::run_command(
                        &ssh,
                        cli.sock_dir.as_deref(),
                        session,
                        name.as_deref(),
                        cwd.as_deref(),
                        command,
                    )
                    .await?;
                }
                MuxKind::Tmux => {
                    tmux::run_command(&ssh, session, name.as_deref(), cwd.as_deref(), command)
                        .await?;
                }
            }
            println!("launched in {session}: {}", command.join(" "));
        }
        Cmd::Write {
            host,
            session,
            pane,
            chars,
        } => {
            let pane_id = parse_pane_id(pane)?;
            let ssh = SshClient::connect(connect_opts(&cli, host)).await?;
            actions::send_action(
                &ssh,
                cli.sock_dir.as_deref(),
                session,
                pane_id,
                &PaneAction::WriteChars(chars.clone()),
            )
            .await?;
            println!("wrote {} bytes to terminal_{pane_id}", chars.len());
        }
        Cmd::Presets { host } => {
            let ssh = SshClient::connect(connect_opts(&cli, host)).await?;
            let presets = agents::load_remote_presets(&ssh).await?;
            if cli.json {
                println!("{}", serde_json::to_string_pretty(&presets)?);
            } else if presets.is_empty() {
                println!("(no presets in ~/.config/zj-mobile/presets.kdl)");
            } else {
                for p in presets {
                    println!(
                        "{}  target={:?}  cwd={}  cmd={}",
                        p.name,
                        p.target,
                        p.cwd.as_deref().unwrap_or("-"),
                        p.cmd.join(" ")
                    );
                }
            }
        }
        Cmd::Launch {
            host,
            preset,
            session,
        } => {
            let ssh = SshClient::connect(connect_opts(&cli, host)).await?;
            let presets = agents::load_remote_presets(&ssh).await?;
            let found = presets
                .into_iter()
                .find(|p| p.name == *preset)
                .with_context(|| format!("preset `{preset}` not found"))?;
            let target_session = agents::launch_preset(
                &ssh,
                cli.sock_dir.as_deref(),
                &found,
                session.as_deref(),
            )
            .await?;
            println!("launched preset `{preset}` in session `{target_session}`");
        }
    }

    Ok(())
}

async fn resolve_mux(
    ssh: &SshClient,
    mux_arg: MuxArg,
    sock_dir: Option<&str>,
    session: &str,
) -> Result<MuxKind> {
    match mux_arg {
        MuxArg::Zellij => Ok(MuxKind::Zellij),
        MuxArg::Tmux => Ok(MuxKind::Tmux),
        MuxArg::Auto => {
            let all = discovery::list_all_sessions(ssh, sock_dir).await?;
            if let Some(found) = all.into_iter().find(|s| s.name == session) {
                Ok(found.mux)
            } else {
                Ok(MuxKind::Zellij)
            }
        }
    }
}
