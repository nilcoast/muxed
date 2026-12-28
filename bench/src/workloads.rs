use std::fmt::Write as _;

/// Dense syntax-highlighted code + statusline filling a `cols x rows` terminal.
pub fn dense_code_screen(cols: u16, rows: u16) -> Vec<u8> {
    let mut s = String::with_capacity(usize::from(cols) * usize::from(rows) * 4);
    s.push_str("\x1b[0m\x1b[2J\x1b[H");
    let lines = [
        "\x1b[38;2;128;128;140m  1\x1b[0m \x1b[1;38;2;224;79;77mfn\x1b[0m \x1b[38;2;184;206;110mrender_frame\x1b[0m(grid: &GridBuffer, row: usize) -> Result<()> {",
        "\x1b[38;2;128;128;140m  2\x1b[0m     \x1b[1;38;2;224;79;77mlet\x1b[0m \x1b[3mdirty\x1b[0m = state.dirty_rows(row).unwrap_or(false);",
        "\x1b[38;2;128;128;140m  3\x1b[0m     \x1b[1;38;2;224;79;77mif\x1b[0m !dirty { \x1b[1;38;2;224;79;77mreturn\x1b[0m Ok(()); }",
        "\x1b[38;2;128;128;140m  4\x1b[0m     \x1b[38;2;240;179;91mfor\x1b[0m col \x1b[38;2;240;179;91min\x1b[0m 0..grid.cols { emit_cell(row, col, 0xFF80_00FF)?; }",
        "\x1b[38;2;128;128;140m  5\x1b[0m     \x1b[3;38;2;140;132;128m// coalesce adjacent background spans for fewer Metal quads\x1b[0m",
        "\x1b[38;2;128;128;140m  6\x1b[0m     encoder.draw_primitives(Triangle, 0, 6, instance_count);",
    ];
    for r in 0..rows.saturating_sub(1) {
        let base = lines[usize::from(r) % lines.len()];
        let _ = write!(s, "\x1b[{};1H{base}", r + 1);
    }
    // Inverse truecolor status bar on bottom row.
    let _ = write!(
        s,
        "\x1b[{rows};1H\x1b[48;2;49;42;43;38;2;248;242;238m NORMAL \x1b[48;2;181;43;41;38;2;255;255;255m main \x1b[48;2;34;29;30;38;2;212;197;190m core/src/term.rs [+] {:<width$}\x1b[0m",
        format!("{cols}x{rows}"),
        width = usize::from(cols).saturating_sub(36)
    );
    s.into_bytes()
}

/// Full-screen truecolor TUI frame with split border, box drawing, gauges, and varying content.
pub fn tui_truecolor_frame(cols: u16, rows: u16, frame_idx: usize) -> Vec<u8> {
    let mut s = String::with_capacity(usize::from(cols) * usize::from(rows) * 8);
    s.push_str("\x1b[?25l\x1b[H");
    let split = usize::from(cols / 2);
    let right_w = usize::from(cols).saturating_sub(split + 1);

    // Top border
    let _ = write!(
        s,
        "\x1b[1;1H\x1b[38;2;140;120;123m┌{}┬{}┐\x1b[0m",
        "─".repeat(split.saturating_sub(1)),
        "─".repeat(right_w.saturating_sub(1))
    );

    for r in 1..usize::from(rows.saturating_sub(2)) {
        let val = (frame_idx * 7 + r * 13) % 100;
        let r_col = ((val * 255) / 100) as u8;
        let g_col = 220u8.saturating_sub(r_col / 2);
        let b_col = 90u8.saturating_add((r as u8).wrapping_mul(5) % 120);
        let bar_len = (val * split.saturating_sub(12)) / 100;
        let _ = write!(
            s,
            "\x1b[{};1H\x1b[38;2;140;120;123m│\x1b[38;2;{r_col};{g_col};{b_col}mcpu{r:02} {:>3}% \x1b[48;2;40;35;38m{}\x1b[0m\x1b[{};{}H\x1b[38;2;140;120;123m│\x1b[1;38;2;240;179;91m{:>5}\x1b[0m \x1b[38;2;184;206;110mworker-{:02}\x1b[0m \x1b[4m{:>4}ms\x1b[0m",
            r + 1,
            val,
            "█".repeat(bar_len.min(16)),
            r + 1,
            split + 1,
            1000 + frame_idx + r,
            r,
            (frame_idx + r * 3) % 999
        );
    }

    // Bottom status bar
    let _ = write!(
        s,
        "\x1b[{rows};1H\x1b[7;38;2;240;179;91m frame={frame_idx:<6} fps=60.0 mem=24.1MB cpu=3.2% \x1b[0m\x1b[{};{}H\x1b[?25h",
        rows.saturating_sub(1).max(1),
        (frame_idx % usize::from(cols.max(1))) + 1
    );
    s.into_bytes()
}

/// Single-row status/prompt update on an already populated terminal.
pub fn single_row_update(cols: u16, rows: u16, frame_idx: usize) -> Vec<u8> {
    let row = rows.max(1);
    let col = ((frame_idx % usize::from(cols.saturating_sub(12).max(1))) + 1) as u16;
    format!(
        "\x1b[{row};1H\x1b[48;2;49;42;43;38;2;240;179;91m tick={frame_idx:06} \x1b[0m\x1b[2;{col}H"
    )
    .into_bytes()
}

/// Single scrolling log line with ANSI color codes.
pub fn scroll_log_line(frame_idx: usize) -> Vec<u8> {
    format!(
        "\r\n\x1b[38;2;140;132;128m17:59:{:02}.{:03}\x1b[0m \x1b[1;32mINFO\x1b[0m zjm::drive: frame={} bytes={} rtt={}ms path=core/src/term.rs",
        frame_idx % 60,
        (frame_idx * 17) % 1000,
        frame_idx,
        1024 + (frame_idx * 37) % 4096,
        8 + (frame_idx % 25)
    )
    .into_bytes()
}

/// Screen with CJK wide chars, emoji graphemes, and Nerd Font Powerline symbols.
pub fn unicode_nerd_screen(cols: u16, rows: u16) -> Vec<u8> {
    let mut s = String::with_capacity(usize::from(cols) * usize::from(rows) * 6);
    s.push_str("\x1b[0m\x1b[2J\x1b[H");
    let samples = [
        "\x1b[48;2;49;42;43;38;2;240;179;91m \u{E0A0} main \x1b[38;2;49;42;43;48;2;34;29;30m\u{E0B0}\x1b[38;2;248;242;238m 日本語テスト 🚀🔥✅ \x1b[0m",
        "\x1b[38;2;184;206;110m\u{F09B}\x1b[0m repo: zj-mobile 中文宽字符 café naïve \u{2714}",
        "\x1b[1;38;2;227;140;179m\u{F120}\x1b[0m cargo bench --release  📊 性能基准 100%",
    ];
    for r in 0..rows {
        let _ = write!(s, "\x1b[{};1H{}", r + 1, samples[usize::from(r) % samples.len()]);
    }
    s.into_bytes()
}

/// Screen containing OSC 8 hyperlinks, wrapped plain-text URLs, and vertical pane borders.
pub fn url_dense_screen(cols: u16, rows: u16) -> Vec<u8> {
    let mut s = String::with_capacity(usize::from(cols) * usize::from(rows) * 4);
    s.push_str("\x1b[0m\x1b[2J\x1b[H");
    for r in 0..rows {
        match r % 5 {
            0 => {
                let _ = write!(
                    s,
                    "\x1b[{};1Hsee \x1b]8;;https://github.com/nilcoast/zj-mobile/pull/{}\x1b\\PR #{}\x1b]8;;\x1b\\ │ status=ok",
                    r + 1,
                    100 + r,
                    100 + r
                );
            }
            1 => {
                let _ = write!(
                    s,
                    "\x1b[{};1Hdocs: https://example.com/path/to/benchmark/report?id={}&view=full",
                    r + 1,
                    r
                );
            }
            2 => {
                let _ = write!(
                    s,
                    "\x1b[{};1Hplain line with http-like words and https://api.nilcoast.dev/v1/health. │ right",
                    r + 1
                );
            }
            _ => {
                let _ = write!(
                    s,
                    "\x1b[{};1H  normal log output row={r} cols={cols} no link here at all │ pane2",
                    r + 1
                );
            }
        }
    }
    s.into_bytes()
}

/// Watch-mode full viewport ANSI rows.
pub fn watch_viewport_rows(cols: u16, rows: u16, frame_idx: usize) -> Vec<String> {
    let mut out = Vec::with_capacity(usize::from(rows));
    for r in 0..rows {
        let line = format!(
            "\x1b[38;2;140;132;128m{:03}\x1b[0m \x1b[1;38;2;240;179;91mwatch\x1b[0m frame={frame_idx} row={r} {:<pad$}",
            r + 1,
            "data=0xdeadbeef",
            pad = usize::from(cols).saturating_sub(32)
        );
        out.push(line);
    }
    out
}

/// Batch of tmux control-mode `%output` lines with octal escapes.
pub fn tmux_output_burst(chunks: usize, base_idx: usize) -> Vec<String> {
    let mut lines = Vec::with_capacity(chunks);
    for i in 0..chunks {
        lines.push(format!(
            "%output %0 \\033[32mchunk\\033[0m={}\\033[33m idx\\033[0m={}\\015\\012\n",
            base_idx + i,
            i
        ));
    }
    lines
}
