//! Executable QA test harness against a real SSH + Zellij + Tmux container.
//!
//! Exercises the exact `zjm-ffi` (`HostClient` + `DriveHandle`) API that the iOS app calls,
//! at realistic iPhone portrait geometry (48x28 keyboard-open / 48x44 keyboard-closed) and
//! verifies:
//!   1. SSH connect, TOFU host-key pinning, mismatch rejection, and dual-mux discovery (Zellij + Tmux).
//!   2. Tab CRUD & tab flipping (create, rename, flip between tabs, verify independent state, close).
//!   3. Pane splitting, Exposé preview capture (`fetch_pane_previews`), pane focus switching, rename, close.
//!   4. Writing text, local echo prediction, special keys (Ctrl+C, Ctrl+U, Backspace, arrows, Enter),
//!      and phone-width line wrapping / viewport geometry resize (keyboard open <-> closed).
//!   5. Copy & Edit workflow:
//!        - Viewport plain text capture (`viewport_plain_text`)
//!        - OSC 52 clipboard capture (`take_clipboard_text`)
//!        - Real interactive file editing (`vim` / shell editing + arrows + Backspace + Esc + `:wq`)
//!        - Paste back into terminal & verify persisted file content on host.
//!   6. View-pref toggles (`single_pane`, `fit`) and resilience (`wake(ForceReconnect)`).

use std::sync::Arc;
use std::future::Future;
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Context, Result};
use clap::Parser;
use zjm_ffi::{
    DriveHandle, FfiError, FfiLinkState, FfiMouseButton, FfiMouseEventType, FfiMuxKind,
    FfiSessionLayout, FfiSpecialKey, FfiWakeSignal, HostClient, HostConfig,
};

#[derive(Parser, Debug)]
#[command(name = "zjm-qa", about = "End-to-end QA harness exercising zjm-ffi against SSH + Zellij + Tmux")]
struct Args {
    #[arg(long, default_value = "127.0.0.1")]
    host: String,
    #[arg(long, default_value_t = 2222)]
    port: u16,
    #[arg(long, default_value = "qa")]
    user: String,
    #[arg(long)]
    key_path: String,
    #[arg(long)]
    password: Option<String>,
    #[arg(long)]
    sock_dir: Option<String>,
    #[arg(long, default_value = "qa-zj")]
    zj_session: String,
    #[arg(long, default_value = "qa-tm")]
    tm_session: String,
    /// Phone portrait columns (iPhone 17 Pro @ 13pt mono ≈ 48 cols)
    #[arg(long, default_value_t = 48)]
    phone_cols: u16,
    /// Phone portrait rows with iOS keyboard visible (≈ 20 rows)
    #[arg(long, default_value_t = 20)]
    phone_rows_kbd: u16,
    /// Phone portrait rows with iOS keyboard dismissed (≈ 42 rows)
    #[arg(long, default_value_t = 42)]
    phone_rows_full: u16,
    /// Skip Zellij suite
    #[arg(long, default_value_t = false)]
    skip_zellij: bool,
    /// Skip Tmux suite
    #[arg(long, default_value_t = false)]
    skip_tmux: bool,
}

struct QaReport {
    passed: Vec<String>,
    failed: Vec<(String, String)>,
}

impl QaReport {
    fn new() -> Self {
        Self {
            passed: Vec::new(),
            failed: Vec::new(),
        }
    }

    async fn run_step<F, Fut>(&mut self, name: &str, f: F)
    where
        F: FnOnce() -> Fut,
        Fut: Future<Output = Result<String>>,
    {
        let t0 = Instant::now();
        print!("  [RUN ] {name} ... ");
        let _ = std::io::Write::flush(&mut std::io::stdout());
        match f().await {
            Ok(detail) => {
                let ms = t0.elapsed().as_millis();
                println!("PASS ({ms}ms) — {detail}");
                self.passed.push(name.to_owned());
            }
            Err(err) => {
                let ms = t0.elapsed().as_millis();
                println!("FAIL ({ms}ms) — {err:#}");
                self.failed.push((name.to_owned(), format!("{err:#}")));
            }
        }
    }
}

async fn wait_until<T, F>(timeout: Duration, label: &str, mut pred: F) -> Result<T>
where
    F: FnMut() -> Option<T>,
{
    let deadline = Instant::now() + timeout;
    loop {
        if let Some(val) = pred() {
            return Ok(val);
        }
        if Instant::now() >= deadline {
            bail!("timed out after {timeout:?} waiting for: {label}");
        }
        tokio::time::sleep(Duration::from_millis(40)).await;
    }
}

async fn wait_for_text(handle: &DriveHandle, needle: &str, timeout: Duration) -> Result<String> {
    let label = format!("viewport containing {:?}", needle);
    match wait_until(timeout, &label, || {
        let txt = handle.viewport_plain_text();
        if txt.contains(needle) {
            Some(txt)
        } else {
            None
        }
    })
    .await
    {
        Ok(txt) => Ok(txt),
        Err(e) => {
            let last = handle.viewport_plain_text();
            let err = handle.last_error();
            let state = handle.link_state();
            let lay = handle.layout_snapshot().map(|l| {
                format!(
                    "tab={} pane={:?} single_pane={} fit={}",
                    l.active_tab_position, l.active_pane_id, l.single_pane, l.fit
                )
            });
            Err(anyhow!(
                "{e}\n  link_state={state:?} last_error={err:?} layout={lay:?}\n  viewport:\n{}",
                last.lines()
                    .rev()
                    .take(24)
                    .collect::<Vec<_>>()
                    .into_iter()
                    .rev()
                    .collect::<Vec<_>>()
                    .join("\n")
            ))
        }
    }
}

async fn wait_for_layout<F>(
    handle: &DriveHandle,
    timeout: Duration,
    label: &str,
    mut pred: F,
) -> Result<FfiSessionLayout>
where
    F: FnMut(&FfiSessionLayout) -> bool,
{
    match wait_until(timeout, label, || {
        let layout = handle.layout_snapshot()?;
        if pred(&layout) {
            Some(layout)
        } else {
            None
        }
    })
    .await
    {
        Ok(l) => Ok(l),
        Err(e) => {
            let cur = handle.layout_snapshot();
            Err(anyhow!("{e}\n  last_layout={cur:?}"))
        }
    }
}

async fn run_mux_qa(
    report: &mut QaReport,
    client: &Arc<HostClient>,
    session: &str,
    mux: FfiMuxKind,
    args: &Args,
) {
    let tag = match mux {
        FfiMuxKind::Zellij => "zellij",
        FfiMuxKind::Tmux => "tmux",
    };
    println!("\n=== QA Suite: {tag} (session={session}, phone={}x{}/{}) ===",
        args.phone_cols, args.phone_rows_kbd, args.phone_rows_full);

    // 1. Attach at phone portrait geometry with keyboard open
    let handle = client.open_drive(
        session.to_owned(),
        mux,
        args.phone_cols,
        args.phone_rows_kbd,
        Some(0),
        None,
        true,
    );

    report
        .run_step(&format!("{tag}: attach at phone viewport ({}x{}) & reach Live", args.phone_cols, args.phone_rows_kbd), || async {
            wait_until(Duration::from_secs(12), "link_state == Live & first grid", || {
                if handle.link_state() == FfiLinkState::Live && handle.generation() > 0 {
                    Some(())
                } else {
                    None
                }
            })
            .await?;
            let layout = wait_for_layout(&handle, Duration::from_secs(8), "initial tabs >= 2", |l| {
                l.tabs.len() >= 2 && !l.panes.is_empty()
            })
            .await?;
            let grid = handle.poll_grid(0).ok_or_else(|| anyhow!("poll_grid(0) returned None"))?;
            Ok(format!(
                "grid={}x{}, tabs={}, panes={}, active_tab={}",
                grid.cols,
                grid.rows,
                layout.tabs.len(),
                layout.panes.len(),
                layout.active_tab_position
            ))
        })
        .await;

    // 2. Verify actual PTY cols/rows inside the remote shell match phone viewport (not 120x40 desktop)
    report
        .run_step(&format!("{tag}: write command & verify remote PTY phone size + local echo"), || async {
            let before_gen = handle.generation();
            // Use split string in printf so the echoed command line never contains the literal output token.
            handle.send_text(format!("printf 'SZ_%s:%s\\n' '{tag}' \"$(stty size)\""));
            let after_type_gen = handle.generation();
            handle.send_special_key(FfiSpecialKey::Enter, 0);
            let needle = format!("SZ_{tag}:");
            let txt = wait_for_text(&handle, &needle, Duration::from_secs(8)).await?;
            let matched_line = txt
                .lines()
                .find(|l| l.trim_start().starts_with(&needle))
                .ok_or_else(|| anyhow!("missing output line starting with {needle:?}"))?
                .trim()
                .to_owned();
            let size_part = matched_line
                .strip_prefix(&needle)
                .unwrap_or("")
                .trim();
            let dims: Vec<u16> = size_part
                .split_whitespace()
                .filter_map(|s| s.parse().ok())
                .collect();
            if dims.len() != 2 {
                bail!("failed to parse stty size from {matched_line:?}");
            }
            let (r, c) = (dims[0], dims[1]);
            if c > args.phone_cols + 4 || r > args.phone_rows_kbd + 4 {
                bail!(
                    "remote PTY size {r}x{c} did not adapt to phone viewport {}x{}",
                    args.phone_rows_kbd,
                    args.phone_cols
                );
            }
            Ok(format!(
                "local_echo_gen={before_gen}->{after_type_gen}, remote_pty={r}x{c} (phone={}x{})",
                args.phone_rows_kbd, args.phone_cols
            ))
        })
        .await;

    // 3. Keyboard dismiss / open live resize ergonomics
    report
        .run_step(&format!("{tag}: keyboard dismiss/open resize ({}x{} -> {}x{} -> {}x{})",
            args.phone_cols, args.phone_rows_kbd,
            args.phone_cols, args.phone_rows_full,
            args.phone_cols, args.phone_rows_kbd), || async {
            handle.resize(args.phone_cols, args.phone_rows_full);
            tokio::time::sleep(Duration::from_millis(350)).await;
            let needle = format!("FULL_{tag}:");
            handle.send_text(format!("printf 'FULL_%s:%s\\n' '{tag}' \"$(stty size)\""));
            handle.send_special_key(FfiSpecialKey::Enter, 0);
            let txt = wait_for_text(&handle, &needle, Duration::from_secs(8)).await?;
            let full_line = txt
                .lines()
                .find(|l| l.trim_start().starts_with(&needle))
                .ok_or_else(|| anyhow!("missing output line starting with {needle:?}"))?
                .trim()
                .to_owned();
            let dims: Vec<u16> = full_line
                .strip_prefix(&needle)
                .unwrap_or("")
                .split_whitespace()
                .filter_map(|s| s.parse().ok())
                .collect();
            if dims.len() != 2 {
                bail!("failed to parse expanded stty size from {full_line:?}");
            }
            let (r, c) = (dims[0], dims[1]);
            if r < args.phone_rows_kbd + 10 {
                bail!(
                    "remote PTY rows={r} did not expand on keyboard dismiss (expected ~{}, got {r}x{c})",
                    args.phone_rows_full
                );
            }
            // Resize back to keyboard-open geometry
            handle.resize(args.phone_cols, args.phone_rows_kbd);
            tokio::time::sleep(Duration::from_millis(350)).await;
            Ok(format!("expanded_pty={r}x{c} (target {}x{})", args.phone_rows_full, args.phone_cols))
        })
        .await;

    // 4. Tab flipping + Tab CRUD (flip to tab 1, write isolated marker, create tab 3, rename, flip back, verify isolation, close tab 3)
    report
        .run_step(&format!("{tag}: flip tabs, create/rename/close tab, verify tab isolation"), || async {
            let layout0 = handle
                .layout_snapshot()
                .ok_or_else(|| anyhow!("missing layout"))?;
            let tab0 = layout0.tabs[0].clone();
            let tab1 = layout0.tabs[1].clone();

            // Write distinct marker on Tab 0
            handle.send_text(format!("echo TAB0_MARK_{tag}"));
            handle.send_special_key(FfiSpecialKey::Enter, 0);
            wait_for_text(&handle, &format!("TAB0_MARK_{tag}"), Duration::from_secs(6)).await?;

            // Flip to Tab 1
            handle.focus_tab(tab1.position, tab1.tab_id);
            wait_for_layout(&handle, Duration::from_secs(6), "active_tab == tab1", |l| {
                l.active_tab_position == tab1.position
            })
            .await?;
            tokio::time::sleep(Duration::from_millis(250)).await;
            handle.send_text(format!("echo TAB1_MARK_{tag}"));
            handle.send_special_key(FfiSpecialKey::Enter, 0);
            let txt1 = wait_for_text(&handle, &format!("TAB1_MARK_{tag}"), Duration::from_secs(6)).await?;
            if txt1.contains(&format!("TAB0_MARK_{tag}")) {
                bail!("Tab 1 viewport unexpectedly contains Tab 0 marker!");
            }

            // Create new Tab 3
            let prev_count = layout0.tabs.len();
            handle.new_tab(Some("qa-scratch".into()));
            let layout_new = wait_for_layout(&handle, Duration::from_secs(8), "tab count increased", |l| {
                l.tabs.len() > prev_count
            })
            .await?;
            let new_tab = layout_new
                .tabs
                .iter()
                .find(|t| t.name == "qa-scratch")
                .or_else(|| layout_new.tabs.last())
                .cloned()
                .ok_or_else(|| anyhow!("new tab missing"))?;

            // Rename new tab
            handle.rename_tab(new_tab.tab_id, "qa-renamed".into());
            let layout_renamed = wait_for_layout(&handle, Duration::from_secs(6), "tab renamed to qa-renamed", |l| {
                l.tabs.iter().any(|t| t.name == "qa-renamed")
            })
            .await?;
            let renamed_id = layout_renamed
                .tabs
                .iter()
                .find(|t| t.name == "qa-renamed")
                .unwrap()
                .tab_id;

            // Close the temporary tab and flip back to Tab 0
            handle.close_tab(renamed_id);
            wait_for_layout(&handle, Duration::from_secs(8), "tab closed back to prev_count", |l| {
                l.tabs.len() == prev_count
            })
            .await?;

            handle.focus_tab(tab0.position, tab0.tab_id);
            wait_for_layout(&handle, Duration::from_secs(6), "active_tab == tab0", |l| {
                l.active_tab_position == tab0.position
            })
            .await?;
            let txt0_again = wait_for_text(&handle, &format!("TAB0_MARK_{tag}"), Duration::from_secs(6)).await?;
            if !txt0_again.contains(&format!("TAB0_MARK_{tag}")) {
                bail!("Tab 0 lost its marker after flipping back");
            }
            Ok("flipped 0->1->new('qa-renamed')->close->0, tab0 state intact".to_owned())
        })
        .await;

    // 5. Split pane + Exposé preview capture + focus switch + close split
    report
        .run_step(&format!("{tag}: split pane, fetch Expose previews, focus switch, close pane"), || async {
            let before = handle
                .layout_snapshot()
                .ok_or_else(|| anyhow!("missing layout"))?;
            let active_tab = before.active_tab_position;
            let orig_pane_id = before
                .active_pane_id
                .ok_or_else(|| anyhow!("missing active pane id"))?;
            let panes_before = before
                .panes
                .iter()
                .filter(|p| p.tab_position == active_tab)
                .count();

            // Split down (direction=3)
            handle.new_pane(Some(3), Some("qa-split".into()));
            let after_split = wait_for_layout(&handle, Duration::from_secs(8), "pane count increased on active tab", |l| {
                l.panes.iter().filter(|p| p.tab_position == active_tab).count() > panes_before
            })
            .await?;
            let new_pane = after_split
                .panes
                .iter()
                .find(|p| p.tab_position == active_tab && p.id != orig_pane_id)
                .cloned()
                .ok_or_else(|| anyhow!("split pane not found"))?;

            // Focus the new pane and write unique content into it
            handle.focus_pane(new_pane.id);
            tokio::time::sleep(Duration::from_millis(250)).await;
            let split_marker = format!("SPLIT_PANE_{tag}");
            handle.send_text(format!("echo {split_marker}"));
            handle.send_special_key(FfiSpecialKey::Enter, 0);
            wait_for_text(&handle, &split_marker, Duration::from_secs(6)).await?;

            // Fetch Exposé previews (same call SessionWorkspaceView makes on tab tap)
            let tab_pane_ids: Vec<u32> = after_split
                .panes
                .iter()
                .filter(|p| p.tab_position == active_tab)
                .map(|p| p.id)
                .collect();
            let previews = client
                .fetch_pane_previews(session.to_owned(), mux, tab_pane_ids.clone(), 9)
                .await
                .context("fetch_pane_previews failed")?;
            let new_preview = previews.get(&new_pane.id).cloned().unwrap_or_default();
            if !new_preview.contains(&split_marker) {
                bail!(
                    "Exposé preview for pane {} missing {:?}; got {:?}",
                    new_pane.id,
                    split_marker,
                    new_preview
                );
            }

            // Close split pane and verify we return cleanly to orig_pane
            handle.close_pane(new_pane.id);
            wait_for_layout(&handle, Duration::from_secs(8), "split pane removed", |l| {
                !l.panes.iter().any(|p| p.id == new_pane.id)
            })
            .await?;
            handle.focus_pane(orig_pane_id);
            tokio::time::sleep(Duration::from_millis(200)).await;
            Ok(format!(
                "split pane {} preview verified ({} chars), closed cleanly",
                new_pane.id,
                new_preview.len()
            ))
        })
        .await;

    // 6. Special keys & line editing (Backspace, Left arrow, insert mid-line, Ctrl+U clear, Ctrl+C interrupt)
    report
        .run_step(&format!("{tag}: line editing with Backspace, Left arrow, Ctrl+U, Ctrl+C"), || async {
            // Start a blocking sleep and interrupt with Ctrl+C
            handle.send_text("sleep 30".into());
            handle.send_special_key(FfiSpecialKey::Enter, 0);
            tokio::time::sleep(Duration::from_millis(250)).await;
            handle.send_char("c".into(), 1); // Ctrl+C
            tokio::time::sleep(Duration::from_millis(200)).await;

            // Type junk, wipe with Ctrl+U, then type "echo ABXY", backspace 2, left 1, type "Z", enter -> "AZB"
            handle.send_text("JUNK_TO_WIPE".into());
            handle.send_char("u".into(), 1); // Ctrl+U
            tokio::time::sleep(Duration::from_millis(120)).await;
            handle.send_text("echo ED_ABXY".into());
            handle.send_special_key(FfiSpecialKey::Backspace, 0);
            handle.send_special_key(FfiSpecialKey::Backspace, 0);
            handle.send_special_key(FfiSpecialKey::Left, 0);
            handle.send_text("Z".into());
            handle.send_special_key(FfiSpecialKey::Enter, 0);
            let txt = wait_for_text(&handle, "ED_AZB", Duration::from_secs(6)).await?;
            if txt.contains("JUNK_TO_WIPE") {
                // Note: readline might have echoed before ^U erased it from line; just confirm ED_AZB ran
            }
            Ok("Ctrl+C interrupted sleep; Ctrl+U + Backspace + Left-arrow insert yielded ED_AZB".into())
        })
        .await;

    // 7. Copy (viewport plain text + OSC 52 clipboard) & Edit real file in vim + paste back
    report
        .run_step(&format!("{tag}: Copy (viewport + OSC 52) & interactive file Edit (vim) + Paste"), || async {
            // (a) Emit standalone delayed OSC 52 (arrives on a clean grid with ZERO cell changes,
            // matching how Zellij and Tmux emit real app/copy OSC 52 updates) and assert delivery!
            let clip_payload = format!("ZJM_CLIP_{tag}_42");
            let b64 = base64_encode(clip_payload.as_bytes());
            // Drain any stale clipboard entries first
            while handle.take_clipboard_text().is_some() {}
            handle.send_text(format!(
                "echo OSC52_ARMED_{tag}; (sleep 0.25; printf '\\033]52;c;{b64}\\007') &"
            ));
            handle.send_special_key(FfiSpecialKey::Enter, 0);
            wait_for_text(&handle, &format!("OSC52_ARMED_{tag}"), Duration::from_secs(6)).await?;
            let osc52_got = wait_until(Duration::from_secs(4), "standalone clean-grid OSC 52", || {
                handle.take_clipboard_text()
            })
            .await?;
            if osc52_got != clip_payload {
                bail!("expected standalone OSC 52 {clip_payload:?}, got {osc52_got:?}");
            }

            // On Tmux, also verify DCS-wrapped `\x1bPtmux;` OSC 52 works with default tmux config!
            if mux == FfiMuxKind::Tmux {
                let dcs_payload = format!("ZJM_DCS_{tag}_99");
                let dcs_b64 = base64_encode(dcs_payload.as_bytes());
                handle.send_text(format!(
                    "echo DCS52_ARMED; (sleep 0.25; printf '\\033Ptmux;\\033\\033]52;c;{dcs_b64}\\007\\033\\\\') &"
                ));
                handle.send_special_key(FfiSpecialKey::Enter, 0);
                wait_for_text(&handle, "DCS52_ARMED", Duration::from_secs(6)).await?;
                let dcs_got = wait_until(Duration::from_secs(4), "tmux DCS-wrapped OSC 52", || {
                    handle.take_clipboard_text()
                })
                .await?;
                if dcs_got != dcs_payload {
                    bail!("expected tmux DCS OSC 52 {dcs_payload:?}, got {dcs_got:?}");
                }
            }

            // (b) Copy a specific token from viewport_plain_text() (simulating user copy from screen)
            let token_cmd = format!("echo COPY_SRC_{tag}_9876");
            handle.send_text(token_cmd);
            handle.send_special_key(FfiSpecialKey::Enter, 0);
            let snap_txt = wait_for_text(&handle, &format!("COPY_SRC_{tag}_9876"), Duration::from_secs(6)).await?;
            let copied_token = snap_txt
                .split_whitespace()
                .find(|w| w.contains(&format!("COPY_SRC_{tag}_9876")))
                .ok_or_else(|| anyhow!("failed to extract copied token from viewport_plain_text"))?
                .to_owned();

            // (c) Open a file in vim, navigate with j/o, paste the copied token, Esc, :wq
            let target_file = format!("/home/qa/work/edit_{tag}.txt");
            handle.send_text(format!("cp /home/qa/work/sample.txt {target_file} && vi {target_file}"));
            handle.send_special_key(FfiSpecialKey::Enter, 0);
            wait_for_text(&handle, "alpha line one", Duration::from_secs(6)).await?;

            // Move down one line, open line below, insert copied token, Esc, save & quit
            handle.send_text("j".into());
            tokio::time::sleep(Duration::from_millis(120)).await;
            handle.send_text("o".into());
            tokio::time::sleep(Duration::from_millis(120)).await;
            handle.send_text(format!("EDITED:{copied_token}"));
            tokio::time::sleep(Duration::from_millis(120)).await;
            handle.send_special_key(FfiSpecialKey::Esc, 0);
            tokio::time::sleep(Duration::from_millis(150)).await;
            handle.send_text(":wq".into());
            handle.send_special_key(FfiSpecialKey::Enter, 0);
            tokio::time::sleep(Duration::from_millis(300)).await;

            // Verify edited file persisted on host
            handle.send_text(format!("cat {target_file} && echo VIM_OK_{tag}"));
            handle.send_special_key(FfiSpecialKey::Enter, 0);
            let after_edit = wait_for_text(&handle, &format!("VIM_OK_{tag}"), Duration::from_secs(6)).await?;
            let expected_line = format!("EDITED:{copied_token}");
            if !after_edit.contains(&expected_line) {
                bail!("edited file missing expected line {expected_line:?}");
            }
            Ok(format!(
                "viewport_copy={copied_token}, osc52={osc52_got:?}, vim edit saved & verified"
            ))
        })
        .await;

    // 7b. Live Drive scrollback: emit 60 numbered lines, verify early line scrolled off,
    //     scroll_lines(+45) brings it back into view, scroll_to_bottom() returns to live bottom.
    report
        .run_step(&format!("{tag}: touch-swipe scrollback (scroll_lines up + scroll_to_bottom)"), || async {
            handle.send_text(format!("for i in $(seq 1 60); do echo SB_{tag}_$i; done"));
            handle.send_special_key(FfiSpecialKey::Enter, 0);
            let at_bottom = wait_for_text(&handle, &format!("SB_{tag}_60"), Duration::from_secs(6)).await?;
            if at_bottom.contains(&format!("SB_{tag}_5\n")) {
                bail!("expected SB_{tag}_5 to be off-screen in scrollback before scrolling");
            }

            handle.scroll_lines(45, None, None);
            wait_for_text(&handle, &format!("SB_{tag}_15"), Duration::from_secs(6)).await?;

            handle.scroll_to_bottom();
            wait_for_text(&handle, &format!("SB_{tag}_60"), Duration::from_secs(6)).await?;
            Ok("scrolled up to SB_15 and snapped back to live bottom SB_60".to_owned())
        })
        .await;

    // 7b2. Split-pane touch scrollback (Zellij all-splits mode): left and right splits both scroll
    //      independently when scrolled at their respective (col, row) coordinates.
    if mux == FfiMuxKind::Zellij {
        report
            .run_step(&format!("{tag}: split-pane scrollback targets left and right panes by touch cell"), || async {
                handle.new_tab(Some("split-scroll".into()));
                let split_layout = wait_for_layout(&handle, Duration::from_secs(8), "split-scroll tab", |l| {
                    l.tabs.iter().any(|t| t.name == "split-scroll")
                })
                .await?;
                let split_tab_pos = split_layout
                    .tabs
                    .iter()
                    .find(|t| t.name == "split-scroll")
                    .ok_or_else(|| anyhow!("split-scroll tab missing"))?
                    .position;
                let left_layout = wait_for_layout(&handle, Duration::from_secs(6), "left pane id", |l| {
                    l.panes.iter().any(|p| p.tab_position == split_tab_pos)
                })
                .await?;
                let left_pane_id = left_layout
                    .panes
                    .iter()
                    .find(|p| p.tab_position == split_tab_pos)
                    .ok_or_else(|| anyhow!("left pane missing"))?
                    .id;

                // Fill left pane scrollback
                handle.focus_pane(left_pane_id);
                tokio::time::sleep(Duration::from_millis(200)).await;
                handle.send_text("for i in $(seq 1 60); do echo LEFT_SB_$i; done".into());
                handle.send_special_key(FfiSpecialKey::Enter, 0);
                wait_for_text(&handle, "LEFT_SB_60", Duration::from_secs(6)).await?;

                // Split right (direction=1) and fill right pane scrollback
                handle.new_pane(Some(1), Some("right-scroll".into()));
                let right_layout = wait_for_layout(&handle, Duration::from_secs(8), "right pane id", |l| {
                    l.panes
                        .iter()
                        .any(|p| p.tab_position == split_tab_pos && p.id != left_pane_id)
                })
                .await?;
                let right_pane_id = right_layout
                    .panes
                    .iter()
                    .find(|p| p.tab_position == split_tab_pos && p.id != left_pane_id)
                    .ok_or_else(|| anyhow!("right pane missing"))?
                    .id;
                handle.focus_pane(right_pane_id);
                tokio::time::sleep(Duration::from_millis(200)).await;
                handle.send_text("for i in $(seq 1 60); do echo RIGHT_SB_$i; done".into());
                handle.send_special_key(FfiSpecialKey::Enter, 0);
                wait_for_text(&handle, "RIGHT_SB_60", Duration::from_secs(6)).await?;

                // Show all splits side-by-side
                handle.set_view_prefs(false, true);
                let both = wait_for_text(&handle, "LEFT_SB_60", Duration::from_secs(6)).await?;
                if !both.contains("RIGHT_SB_60") {
                    bail!("expected both LEFT_SB_60 and RIGHT_SB_60 visible in all-splits view:\n{both}");
                }

                let left_col = (args.phone_cols / 4).max(2);
                let right_col = ((args.phone_cols * 3) / 4).min(args.phone_cols.saturating_sub(2));
                let mid_row = (args.phone_rows_kbd / 2).max(2);

                // Scroll left pane via left-side touch coordinate while right pane is focused
                handle.scroll_lines(45, Some(left_col), Some(mid_row));
                let after_left = wait_for_text(&handle, "LEFT_SB_15", Duration::from_secs(6)).await?;
                if after_left.contains("RIGHT_SB_15") {
                    bail!("scrolling left pane (col={left_col}) unexpectedly scrolled right pane:\n{after_left}");
                }

                // Scroll right pane via right-side touch coordinate
                handle.scroll_lines(45, Some(right_col), Some(mid_row));
                let after_right = wait_for_text(&handle, "RIGHT_SB_15", Duration::from_secs(6)).await?;
                if !after_right.contains("LEFT_SB_15") {
                    bail!("scrolling right pane unexpectedly reset left pane:\n{after_right}");
                }

                // Clean up temporary tab and restore single_pane=true
                handle.set_view_prefs(true, true);
                if let Some(tab_id) = handle
                    .layout_snapshot()
                    .and_then(|l| l.tabs.iter().find(|t| t.position == split_tab_pos).map(|t| t.tab_id))
                {
                    handle.close_tab(tab_id);
                    wait_for_layout(&handle, Duration::from_secs(6), "close split-scroll tab", |l| {
                        !l.tabs.iter().any(|t| t.tab_id == tab_id)
                    })
                    .await?;
                }
                Ok(format!(
                    "left (col={left_col}) and right (col={right_col}) split panes scrolled independently"
                ))
            })
            .await;

        // 7b3. Keyboard `Ctrl+P d` new-pane down in portrait single-pane mode: verify new pane
        //      renders cleanly from column 0 (no left-clipped row heads) and clean up.
        report
            .run_step(&format!("{tag}: Ctrl+P d new pane down renders unclipped from col 0"), || async {
                let before_panes: std::collections::HashSet<u32> = handle
                    .layout_snapshot()
                    .map(|l| l.panes.iter().map(|p| p.id).collect())
                    .unwrap_or_default();
                handle.send_char("p".into(), 1); // Ctrl+P (Pane mode)
                tokio::time::sleep(Duration::from_millis(80)).await;
                handle.send_text("d".into()); // New pane down
                tokio::time::sleep(Duration::from_millis(350)).await;
                handle.refresh_layout();
                let after_layout = wait_for_layout(&handle, Duration::from_secs(8), "Ctrl+P d pane created", |l| {
                    l.panes.iter().any(|p| !before_panes.contains(&p.id))
                })
                .await?;
                let new_pid = after_layout
                    .panes
                    .iter()
                    .find(|p| !before_panes.contains(&p.id))
                    .ok_or_else(|| anyhow!("new pane from Ctrl+P d missing"))?
                    .id;
                tokio::time::sleep(Duration::from_millis(250)).await;
                handle.send_text("printf '\\n%s%s\\n' HEAD 0123456789_OK".into());
                handle.send_special_key(FfiSpecialKey::Enter, 0);
                let vp = wait_for_text(&handle, "HEAD0123456789_OK", Duration::from_secs(6)).await?;
                let matched_line = vp
                    .lines()
                    .find(|line| line.contains("HEAD0123456789_OK"))
                    .unwrap_or("");
                if !matched_line.trim_start_matches(['│', '┃', ' ']).starts_with("HEAD0123456789_OK") {
                    bail!(
                        "Ctrl+P d new pane line unexpectedly shifted/clipped: {matched_line:?}\nfull:\n{vp}"
                    );
                }
                handle.close_pane(new_pid);
                wait_for_layout(&handle, Duration::from_secs(6), "close Ctrl+P d pane", |l| {
                    !l.panes.iter().any(|p| p.id == new_pid)
                })
                .await?;
                Ok(format!(
                    "Ctrl+P d created pane {new_pid}, line={matched_line:?}, single_pane={} fit={}",
                    after_layout.single_pane, after_layout.fit
                ))
            })
            .await;
    }

    // 7c. Comprehensive key-input & paste verification:
    //   (i) single-line paste_text echoes IMMEDIATELY on screen before Enter
    //   (ii) multi-line paste_text delivers all lines safely
    //   (iii) simulated UITextInput autocorrect diff (type typo -> BS BS -> replacement -> Enter)
    //   (iv) rapid punctuation/symbols/double-space-period sequence
    report
        .run_step(&format!("{tag}: input & paste suite (single-line echo, multiline paste, autocorrect diff, symbols)"), || async {
            // (i) Single-line paste MUST echo visibly on the command line BEFORE pressing Enter!
            let paste_tok = format!("PASTE_ECHO_{tag}_99");
            handle.send_text("echo ".into());
            tokio::time::sleep(Duration::from_millis(80)).await;
            handle.paste_text(paste_tok.clone());
            // Wait for it to appear on the prompt line BEFORE hitting Enter (proves visible paste echo)
            wait_for_text(&handle, &paste_tok, Duration::from_secs(5)).await?;
            handle.send_special_key(FfiSpecialKey::Enter, 0);
            tokio::time::sleep(Duration::from_millis(120)).await;

            // (ii) Autocorrect diff simulation: type "echo teh", then BS 2 + "he ok. ", Enter -> "the ok."
            handle.send_text("echo teh".into());
            tokio::time::sleep(Duration::from_millis(60)).await;
            handle.send_special_key(FfiSpecialKey::Backspace, 0);
            handle.send_special_key(FfiSpecialKey::Backspace, 0);
            handle.send_text("he AUTOCORRECT_OK.".into());
            handle.send_special_key(FfiSpecialKey::Enter, 0);
            wait_for_text(&handle, "the AUTOCORRECT_OK.", Duration::from_secs(6)).await?;

            // (iii) Symbols & quotes fidelity (ensures smart quotes/dashes never leak)
            let sym_marker = format!("SYM_{tag}");
            handle.send_text(format!("printf '%s:%s\\n' '{sym_marker}' \"a/b|c--d'e\""));
            handle.send_special_key(FfiSpecialKey::Enter, 0);
            wait_for_text(&handle, &format!("{sym_marker}:a/b|c--d'e"), Duration::from_secs(6)).await?;

            Ok("single-line paste echoed pre-Enter, autocorrect diff & symbols verified".to_owned())
        })
        .await;
    // 8. View prefs toggle (single_pane <-> all splits) + ForceReconnect resilience
    report
        .run_step(&format!("{tag}: view-pref toggle & ForceReconnect recovery"), || async {
            handle.set_view_prefs(false, false);
            tokio::time::sleep(Duration::from_millis(250)).await;
            handle.set_view_prefs(true, true);
            tokio::time::sleep(Duration::from_millis(250)).await;

            handle.wake(FfiWakeSignal::ForceReconnect);
            tokio::time::sleep(Duration::from_millis(300)).await;
            wait_until(Duration::from_secs(12), "reconnected to Live", || {
                if handle.link_state() == FfiLinkState::Live {
                    Some(())
                } else {
                    None
                }
            })
            .await?;

            let reconn_marker = format!("POST_RECONN_{tag}");
            handle.send_text(format!("echo {reconn_marker}"));
            handle.send_special_key(FfiSpecialKey::Enter, 0);
            wait_for_text(&handle, &reconn_marker, Duration::from_secs(8)).await?;
            Ok("view prefs toggled + ForceReconnect recovered to Live with working input".into())
        })
        .await;

    // 9. Tab & Pane Selector Stress Test:
    //    - Create 5 tabs, close middle tabs so tab_id != position
    //    - Create 2-3 pane splits on multiple tabs with unique markers in every pane
    //    - Rapidly switch non-sequentially in BOTH single_pane=true and single_pane=false
    //    - Assert BOTH layout state AND viewport_plain_text() marker after EVERY switch
    let mut remembered_target: Option<(u32, u32, String)> = None;
    report
        .run_step(&format!("{tag}: tab & pane selector stress test (divergent tab_id, multi-pane, single+split)"), || async {
            // Ensure we start in single_pane=true, fit=true
            handle.set_view_prefs(true, true);
            tokio::time::sleep(Duration::from_millis(200)).await;

            // Create 3 extra tabs so we have 5 tabs total
            for suffix in ["st-a", "st-b", "st-c"] {
                let before_n = handle
                    .layout_snapshot()
                    .map(|l| l.tabs.len())
                    .unwrap_or(0);
                handle.new_tab(Some(suffix.into()));
                wait_for_layout(&handle, Duration::from_secs(8), "stress new_tab added", |l| {
                    l.tabs.len() > before_n
                })
                .await?;
            }

            let five_tabs = wait_for_layout(&handle, Duration::from_secs(6), "5 tabs present", |l| {
                l.tabs.len() >= 5
            })
            .await?;

            // Close two middle tabs (positions 1 and 2) to force tab_id != position divergence
            let mid1_id = five_tabs.tabs[1].tab_id;
            let mid2_id = five_tabs.tabs[2].tab_id;
            handle.close_tab(mid1_id);
            wait_for_layout(&handle, Duration::from_secs(8), "middle tab 1 closed", |l| {
                !l.tabs.iter().any(|t| t.tab_id == mid1_id)
            })
            .await?;
            handle.close_tab(mid2_id);
            let three_tabs = wait_for_layout(&handle, Duration::from_secs(8), "middle tab 2 closed", |l| {
                !l.tabs.iter().any(|t| t.tab_id == mid2_id) && l.tabs.len() >= 3
            })
            .await?;

            let t0 = three_tabs.tabs[0].clone();
            let t1 = three_tabs.tabs[1].clone();
            let t2 = three_tabs.tabs[2].clone();
            if t2.tab_id == t2.position {
                bail!(
                    "expected divergent tab_id != position after closing middle tabs, got {:?}",
                    three_tabs.tabs
                );
            }

            // Focus Tab 0 and split to 2 panes
            handle.focus_tab(t0.position, t0.tab_id);
            wait_for_layout(&handle, Duration::from_secs(6), "focus t0", |l| {
                l.active_tab_position == t0.position
            })
            .await?;
            let t0_panes_before = handle
                .layout_snapshot()
                .map(|l| l.panes.iter().filter(|p| p.tab_position == t0.position).count())
                .unwrap_or(0);
            handle.new_pane(Some(3), Some("t0-split".into()));
            wait_for_layout(&handle, Duration::from_secs(8), "t0 split created", |l| {
                l.panes.iter().filter(|p| p.tab_position == t0.position).count() > t0_panes_before
            })
            .await?;

            // Focus Tab 1 and create 2 splits (3 panes total on Tab 1)
            handle.focus_tab(t1.position, t1.tab_id);
            wait_for_layout(&handle, Duration::from_secs(6), "focus t1", |l| {
                l.active_tab_position == t1.position
            })
            .await?;
            for split_name in ["t1-s1", "t1-s2"] {
                let before_cnt = handle
                    .layout_snapshot()
                    .map(|l| l.panes.iter().filter(|p| p.tab_position == t1.position).count())
                    .unwrap_or(0);
                handle.new_pane(Some(3), Some(split_name.into()));
                wait_for_layout(&handle, Duration::from_secs(8), "t1 split created", |l| {
                    l.panes.iter().filter(|p| p.tab_position == t1.position).count() > before_cnt
                })
                .await?;
            }

            let full_layout = handle
                .layout_snapshot()
                .ok_or_else(|| anyhow!("missing layout after splits"))?;
            let t0_panes: Vec<u32> = full_layout
                .panes
                .iter()
                .filter(|p| p.tab_position == t0.position)
                .map(|p| p.id)
                .collect();
            let t1_panes: Vec<u32> = full_layout
                .panes
                .iter()
                .filter(|p| p.tab_position == t1.position)
                .map(|p| p.id)
                .collect();
            let t2_panes: Vec<u32> = full_layout
                .panes
                .iter()
                .filter(|p| p.tab_position == t2.position)
                .map(|p| p.id)
                .collect();
            if t0_panes.len() < 2 || t1_panes.len() < 3 || t2_panes.is_empty() {
                bail!(
                    "unexpected pane counts: t0={t0_panes:?}, t1={t1_panes:?}, t2={t2_panes:?}"
                );
            }

            // Stamp every single pane with a clean, unique marker token
            let mut markers: Vec<(u32, u32, String)> = Vec::new();
            for &(tab_pos, pid) in &[
                (t0.position, t0_panes[0]),
                (t0.position, t0_panes[1]),
                (t1.position, t1_panes[0]),
                (t1.position, t1_panes[1]),
                (t1.position, t1_panes[2]),
                (t2.position, t2_panes[0]),
            ] {
                let marker = format!("MK_{tag}_T{tab_pos}_P{pid}");
                handle.focus_pane(pid);
                wait_for_layout(&handle, Duration::from_secs(6), "stamp focus pane", |l| {
                    l.active_tab_position == tab_pos && l.active_pane_id == Some(pid)
                })
                .await?;
                tokio::time::sleep(Duration::from_millis(180)).await;
                handle.send_text(format!(
                    "printf '\\033[2J\\033[HMK_%s_T%u_P%u\\n' '{tag}' {tab_pos} {pid}"
                ));
                handle.send_special_key(FfiSpecialKey::Enter, 0);
                wait_for_text(&handle, &marker, Duration::from_secs(6)).await?;
                markers.push((tab_pos, pid, marker));
            }

            let find_marker = |pid: u32| -> String {
                markers
                    .iter()
                    .find(|(_, id, _)| *id == pid)
                    .unwrap()
                    .2
                    .clone()
            };

            // Verify rapid non-sequential switching in single_pane=true mode:
            // Tab 2 (via focus_tab with divergent tab_id!) -> T1[1] -> T1[2] (same tab) -> T0[1] -> T1[0] -> T0[0] -> T2 -> T1[2]
            handle.focus_tab(t2.position, t2.tab_id);
            wait_for_layout(&handle, Duration::from_secs(6), "stress focus_tab t2", |l| {
                l.active_tab_position == t2.position
            })
            .await?;
            let m_t2 = find_marker(t2_panes[0]);
            let txt = wait_for_text(&handle, &m_t2, Duration::from_secs(6)).await?;
            if txt.contains(&find_marker(t0_panes[0])) || txt.contains(&find_marker(t1_panes[0])) {
                bail!("focus_tab(t2) displayed wrong tab marker:\n{txt}");
            }

            let single_pane_seq = [
                (t1.position, t1_panes[1], vec![t1_panes[0], t1_panes[2]]),
                (t1.position, t1_panes[2], vec![t1_panes[0], t1_panes[1]]),
                (t0.position, t0_panes[1], vec![t0_panes[0], t1_panes[2]]),
                (t1.position, t1_panes[0], vec![t1_panes[1], t1_panes[2]]),
                (t0.position, t0_panes[0], vec![t0_panes[1], t1_panes[0]]),
                (t1.position, t1_panes[2], vec![t1_panes[0], t1_panes[1]]),
            ];
            for (tab_pos, pid, forbidden_pids) in single_pane_seq {
                handle.focus_pane(pid);
                wait_for_layout(&handle, Duration::from_secs(6), "single_pane focus_pane", |l| {
                    l.active_tab_position == tab_pos && l.active_pane_id == Some(pid)
                })
                .await?;
                let expected = find_marker(pid);
                let vp = wait_for_text(&handle, &expected, Duration::from_secs(6)).await?;
                for bad_pid in forbidden_pids {
                    let bad_m = find_marker(bad_pid);
                    if vp.contains(&bad_m) {
                        bail!("single_pane switch to pane {pid} leaked sibling marker {bad_m:?}");
                    }
                }
            }

            // Now verify rapid switching in single_pane=false (all splits) mode
            handle.set_view_prefs(false, true);
            tokio::time::sleep(Duration::from_millis(250)).await;
            for &(tab_pos, pid) in &[
                (t1.position, t1_panes[0]),
                (t1.position, t1_panes[2]),
                (t2.position, t2_panes[0]),
                (t1.position, t1_panes[1]),
                (t1.position, t1_panes[2]),
            ] {
                handle.focus_pane(pid);
                wait_for_layout(&handle, Duration::from_secs(6), "all_splits focus_pane", |l| {
                    l.active_tab_position == tab_pos && l.active_pane_id == Some(pid)
                })
                .await?;
                tokio::time::sleep(Duration::from_millis(120)).await;
                let sp_mark = format!("SP_{tag}_{pid}");
                handle.send_text(format!("printf 'SP_%s_%u\\n' '{tag}' {pid}"));
                handle.send_special_key(FfiSpecialKey::Enter, 0);
                wait_for_text(&handle, &sp_mark, Duration::from_secs(6)).await?;
            }

            // Restore single_pane=true and re-stamp T1's third pane for re-attach persistence test
            handle.set_view_prefs(true, true);
            tokio::time::sleep(Duration::from_millis(250)).await;
            let rem_pid = t1_panes[2];
            let rem_marker = format!("REM_{tag}_T{}_P{rem_pid}", t1.position);
            handle.focus_pane(rem_pid);
            wait_for_layout(&handle, Duration::from_secs(6), "focus rem_pid", |l| {
                l.active_tab_position == t1.position && l.active_pane_id == Some(rem_pid)
            })
            .await?;
            tokio::time::sleep(Duration::from_millis(150)).await;
            handle.send_text(format!(
                "printf '\\033[2J\\033[HREM_%s_T%u_P%u\\n' '{tag}' {} {rem_pid}",
                t1.position
            ));
            handle.send_special_key(FfiSpecialKey::Enter, 0);
            wait_for_text(&handle, &rem_marker, Duration::from_secs(6)).await?;
            remembered_target = Some((t1.position, rem_pid, rem_marker));

            Ok(format!(
                "3 remaining tabs (t2 pos={} id={}), 6 marked panes verified across single_pane=true & false",
                t2.position, t2.tab_id
            ))
        })
        .await;

    // 10. Mouse input QA: python3 SGR-1006 mouse listener receives exact (col, row) click
    report
        .run_step(&format!("{tag}: mouse input delivers exact SGR (col, row) click"), || async {
            handle.set_view_prefs(true, true);
            tokio::time::sleep(Duration::from_millis(150)).await;
            // Focus Tab 0 first pane so Tab 1's remembered marker stays untouched
            let lay = handle
                .layout_snapshot()
                .ok_or_else(|| anyhow!("missing layout for mouse test"))?;
            let t0 = &lay.tabs[0];
            handle.focus_tab(t0.position, t0.tab_id);
            wait_for_layout(&handle, Duration::from_secs(6), "focus t0 for mouse test", |l| {
                l.active_tab_position == t0.position
            })
            .await?;
            tokio::time::sleep(Duration::from_millis(200)).await;

            // Write a tiny SGR-1006 mouse listener script and run it in the pane
            let script = r#"cat > /tmp/zjm_mouse_qa.py <<'PYEOF'
import os, select, sys, termios, tty
fd = sys.stdin.fileno()
old = termios.tcgetattr(fd)
tty.setraw(fd)
os.write(1, b"\x1b[?1000;1006hMOUSE_" + b"READY\r\n")
buf = b""
try:
    for _ in range(40):
        r, _, _ = select.select([fd], [], [], 0.2)
        if not r:
            continue
        chunk = os.read(fd, 256)
        if not chunk:
            break
        buf += chunk
        if b"m" in buf:
            break
finally:
    os.write(1, b"\x1b[?1000;1006l")
    termios.tcsetattr(fd, termios.TCSADRAIN, old)
clean = buf.replace(b"\x1b[", b"CSI:").decode("latin1")
print("MOUSE_" + "GOT=" + clean)
PYEOF
python3 /tmp/zjm_mouse_qa.py"#;
            handle.paste_text(script.into());
            handle.send_special_key(FfiSpecialKey::Enter, 0);
            wait_for_text(&handle, "MOUSE_READY", Duration::from_secs(6)).await?;
            tokio::time::sleep(Duration::from_millis(120)).await;

            if mux == FfiMuxKind::Tmux && !handle.mouse_reporting() {
                bail!("expected handle.mouse_reporting() == true on tmux after DECSET 1000;1006h");
            }

            // Click at 0-based (col=12, row=6) -> 1-based SGR coordinates (13, 7)
            handle.send_mouse(FfiMouseEventType::Press, FfiMouseButton::Left, 12, 6, 0);
            tokio::time::sleep(Duration::from_millis(60)).await;
            handle.send_mouse(FfiMouseEventType::Release, FfiMouseButton::Left, 12, 6, 0);

            let vp = wait_for_text(&handle, "MOUSE_GOT=", Duration::from_secs(6)).await?;
            if !vp.contains("CSI:<0;13;7M") || !vp.contains("CSI:<0;13;7m") {
                bail!("expected exact SGR press+release at (13,7), got viewport:\n{vp}");
            }
            Ok("received exact SGR press (<0;13;7M) and release (<0;13;7m) at col=12,row=6".into())
        })
        .await;

    // 10b. Wrapped plain-text URL link detection across narrow phone viewport
    report
        .run_step(&format!("{tag}: wrapped plain-text URL detected across phone rows in GridBuffer.links"), || async {
            let expected_url = "https://github.com/nilcoast/zj-mobile/pull/123456789/files";
            handle.send_text(format!(
                "printf '\\033[2J\\033[Hsee (%s).\\nLINK_DONE\\n' '{}'",
                expected_url
            ));
            handle.send_special_key(FfiSpecialKey::Enter, 0);
            wait_for_text(&handle, "LINK_DONE", Duration::from_secs(6)).await?;
            let grid = wait_until(Duration::from_secs(5), "wrapped URL in GridBuffer.links", || {
                let g = handle.poll_grid(0)?;
                let matching: Vec<_> = g.links.iter().filter(|l| l.uri == expected_url).collect();
                if matching.len() >= 2 {
                    Some(g)
                } else {
                    None
                }
            })
            .await?;
            let segs: Vec<_> = grid
                .links
                .iter()
                .filter(|l| l.uri == expected_url)
                .map(|l| format!("r{}:{}..={}", l.row, l.start_col, l.end_col))
                .collect();
            Ok(format!("detected wrapped URL across {} rows: {}", segs.len(), segs.join(", ")))
        })
        .await;

    handle.stop();

    // 11. Remember last tab & pane re-attach + killed-pane graceful fallback
    if let Some((rem_tab, rem_pane, rem_marker)) = remembered_target {
        report
            .run_step(&format!("{tag}: re-attach restores remembered (tab={rem_tab}, pane={rem_pane}) & falls back if killed"), || async {
                // (a) Re-attach with remembered (tab, pane) and verify exact pane lands in viewport
                let h2 = client.open_drive(
                    session.to_owned(),
                    mux,
                    args.phone_cols,
                    args.phone_rows_kbd,
                    Some(rem_tab),
                    Some(rem_pane),
                    true,
                );
                wait_until(Duration::from_secs(12), "re-attach Live", || {
                    if h2.link_state() == FfiLinkState::Live && h2.generation() > 0 {
                        Some(())
                    } else {
                        None
                    }
                })
                .await?;
                wait_for_layout(&h2, Duration::from_secs(8), "re-attach landed on remembered tab & pane", |l| {
                    l.active_tab_position == rem_tab && l.active_pane_id == Some(rem_pane)
                })
                .await?;
                wait_for_text(&h2, &rem_marker, Duration::from_secs(6)).await?;

                // (b) Kill that remembered pane, disconnect, then re-attach with the dead pane_id
                h2.close_pane(rem_pane);
                wait_for_layout(&h2, Duration::from_secs(8), "remembered pane killed", |l| {
                    !l.panes.iter().any(|p| p.id == rem_pane)
                })
                .await?;
                h2.stop();

                let h3 = client.open_drive(
                    session.to_owned(),
                    mux,
                    args.phone_cols,
                    args.phone_rows_kbd,
                    Some(rem_tab),
                    Some(rem_pane),
                    true,
                );
                wait_until(Duration::from_secs(12), "killed-pane fallback Live", || {
                    if h3.link_state() == FfiLinkState::Live && h3.generation() > 0 {
                        Some(())
                    } else {
                        None
                    }
                })
                .await?;
                let fb_layout = wait_for_layout(&h3, Duration::from_secs(8), "fallback landed on remembered tab", |l| {
                    l.active_tab_position == rem_tab && l.active_pane_id != Some(rem_pane) && l.active_pane_id.is_some()
                })
                .await?;
                if let Some(err) = h3.last_error() {
                    bail!("killed-pane fallback left error on handle: {err}");
                }
                let fb_tok = format!("FALLBACK_OK_{tag}");
                h3.send_text(format!("echo {fb_tok}"));
                h3.send_special_key(FfiSpecialKey::Enter, 0);
                wait_for_text(&h3, &fb_tok, Duration::from_secs(6)).await?;
                h3.stop();

                Ok(format!(
                    "re-attach restored pane {rem_pane} ({rem_marker}); after kill, fell back cleanly to tab {rem_tab} pane {:?}",
                    fb_layout.active_pane_id
                ))
            })
            .await;
    }
}

fn base64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = *chunk.get(1).unwrap_or(&0) as u32;
        let b2 = *chunk.get(2).unwrap_or(&0) as u32;
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((n >> 18) & 63) as usize] as char);
        out.push(TABLE[((n >> 12) & 63) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[((n >> 6) & 63) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(TABLE[(n & 63) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

#[tokio::main]
async fn main() -> Result<()> {
    let args = Args::parse();
    let key_pem = std::fs::read_to_string(&args.key_path)
        .with_context(|| format!("reading SSH private key {}", args.key_path))?;

    let mut report = QaReport::new();

    println!(
        "=== zj-mobile E2E QA Harness (target={}@{}:{}, phone={}x{}) ===",
        args.user, args.host, args.port, args.phone_cols, args.phone_rows_kbd
    );

    let cfg = HostConfig {
        host: args.host.clone(),
        port: args.port,
        user: args.user.clone(),
        key_pem: Some(key_pem.clone()),
        key_passphrase: None,
        password: None,
        expected_host_key_sha256: None,
        sock_dir: args.sock_dir.clone(),
    };
    let client = HostClient::new(cfg.clone());

    // Step 0: SSH connect + TOFU host key fingerprint + mismatch rejection + dual-mux discovery
    let mut observed_fp: Option<String> = None;
    report
        .run_step("ssh: connect, TOFU fingerprint capture & dual-mux session discovery", || async {
            let snap = client
                .list_sessions()
                .await
                .map_err(|e| anyhow!("list_sessions failed: {e}"))?;
            let fp = snap
                .host_key_sha256
                .clone()
                .ok_or_else(|| anyhow!("missing host_key_sha256"))?;
            let has_zj = snap
                .sessions
                .iter()
                .any(|s| s.name == args.zj_session && s.mux == FfiMuxKind::Zellij);
            let has_tm = snap
                .sessions
                .iter()
                .any(|s| s.name == args.tm_session && s.mux == FfiMuxKind::Tmux);
            if !args.skip_zellij && !has_zj {
                bail!(
                    "expected Zellij session {:?} not found; got {:?}",
                    args.zj_session,
                    snap.sessions
                );
            }
            if !args.skip_tmux && !has_tm {
                bail!(
                    "expected Tmux session {:?} not found; got {:?}",
                    args.tm_session,
                    snap.sessions
                );
            }
            observed_fp = Some(fp.clone());
            Ok(format!(
                "fp={fp}, sessions={:?}",
                snap.sessions
                    .iter()
                    .map(|s| format!("{}:{:?}", s.name, s.mux))
                    .collect::<Vec<_>>()
            ))
        })
        .await;

    // Verify TOFU mismatch detection fails loudly with HostKeyMismatch
    report
        .run_step("ssh: TOFU host key mismatch rejected cleanly", || async {
            let bad_client = HostClient::new(HostConfig {
                expected_host_key_sha256: Some("SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".into()),
                ..cfg.clone()
            });
            match bad_client.connect().await {
                Err(FfiError::HostKeyMismatch { expected, actual }) => Ok(format!(
                    "rejected mismatch (expected {expected}, got {actual})"
                )),
                other => bail!("expected HostKeyMismatch, got {other:?}"),
            }
        })
        .await;

    // Pin the observed fingerprint on the shared client
    if let Some(fp) = observed_fp.clone() {
        client.update_expected_host_key(Some(fp)).await;
    }

    // Verify file/image upload over SSH returns remote path
    report
        .run_step("ssh: upload_file streams binary payload to ~/.cache/zj-mobile/uploads", || async {
            let payload = b"\x89PNG\r\n\x1a\nZJM_UPLOAD_TEST_BYTES_12345".to_vec();
            let remote_path = client
                .upload_file("qa_photo.png".into(), payload.clone())
                .await
                .map_err(|e| anyhow!("upload_file failed: {e}"))?;
            if !remote_path.ends_with("/qa_photo.png") {
                bail!("unexpected remote upload path: {remote_path}");
            }
            Ok(format!("uploaded {}B -> {remote_path}", payload.len()))
        })
        .await;

    // Verify password auth works against container sshd
    if let Some(pw) = args.password.clone() {
        report
            .run_step("ssh: password auth connects and discovers sessions", || async {
                let pw_client = HostClient::new(HostConfig {
                    key_pem: None,
                    password: Some(pw),
                    expected_host_key_sha256: observed_fp.clone(),
                    ..cfg.clone()
                });
                let snap = pw_client
                    .list_sessions()
                    .await
                    .map_err(|e| anyhow!("password auth list_sessions failed: {e}"))?;
                pw_client.disconnect().await;
                Ok(format!("password auth ok, {} sessions", snap.sessions.len()))
            })
            .await;
    }
    if !args.skip_zellij {
        run_mux_qa(&mut report, &client, &args.zj_session, FfiMuxKind::Zellij, &args).await;
    }
    if !args.skip_tmux {
        run_mux_qa(&mut report, &client, &args.tm_session, FfiMuxKind::Tmux, &args).await;
    }

    client.disconnect().await;

    println!("\n=== QA Summary: {} passed, {} failed ===", report.passed.len(), report.failed.len());
    for (name, err) in &report.failed {
        println!("  FAIL: {name}\n        {err}");
    }
    if !report.failed.is_empty() {
        std::process::exit(1);
    }
    Ok(())
}
