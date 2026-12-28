//! Terminal emulator wrapper around `libghostty-vt` (`Terminal` + `RenderState`).
//!
//! `libghostty_vt` handles are `!Send`, so every terminal instance is owned by a dedicated OS
//! thread (`TerminalActor`) driven through a channel, OR used directly on the owning thread via
//! `LocalTerminal`. Both Watch mode (per-pane ANSI viewport rows + cursor) and Drive mode
//! (`Render` ANSI stream) feed into the exact same `Terminal` -> `GridSnapshot` path.

use std::fmt::{self, Write as _};
use std::ops::Deref;
use std::sync::mpsc;
use std::thread::{self, JoinHandle};

use libghostty_vt::color::Rgb;
use libghostty_vt::effect::{ClipboardWrite, OnClipboardWrite, Replied};
use libghostty_vt::point::{Coordinate, Point};
use libghostty_vt::render::{CellIterator, Dirty, RowIterator};
use libghostty_vt::screen::{cell, CellContentTag, CellWide};
use libghostty_vt::style::Underline;
use libghostty_vt::{Error as GhosttyError, RenderState, Terminal};
use thiserror::Error;

#[derive(Default)]
struct ClipboardEffects {
    pending_writes: Vec<String>,
}

impl OnClipboardWrite for ClipboardEffects {
    fn on_clipboard_write<'t>(
        &mut self,
        _terminal: &'t Terminal<'_>,
        write: ClipboardWrite<'t>,
    ) -> Replied {
        let mut plain: Option<String> = None;
        let mut fallback: Option<String> = None;
        for content in write.contents() {
            if content.data.is_empty() {
                continue;
            }
            if let Ok(text) = std::str::from_utf8(content.data) {
                if content.mime.is_empty() || content.mime.starts_with(b"text/plain") {
                    plain = Some(text.to_owned());
                    break;
                } else if fallback.is_none() {
                    fallback = Some(text.to_owned());
                }
            }
        }
        if let Some(text) = plain.or(fallback) {
            self.pending_writes.push(text);
        }
        write.reply(Ok(())).finish()
    }
}
#[derive(Debug, Error)]
pub enum TermError {
    #[error("libghostty-vt error: {0}")]
    Ghostty(#[from] libghostty_vt::Error),
    #[error("terminal thread has exited")]
    Closed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct RgbColor {
    pub r: u8,
    pub g: u8,
    pub b: u8,
}

impl From<Rgb> for RgbColor {
    fn from(c: Rgb) -> Self {
        Self {
            r: c.r,
            g: c.g,
            b: c.b,
        }
    }
}

/// Bitflags for cell visual attributes (packed into `u16` for cheap FFI transfer).
pub mod attr_flags {
    pub const BOLD: u16 = 1 << 0;
    pub const ITALIC: u16 = 1 << 1;
    pub const FAINT: u16 = 1 << 2;
    pub const BLINK: u16 = 1 << 3;
    pub const INVERSE: u16 = 1 << 4;
    pub const INVISIBLE: u16 = 1 << 5;
    pub const STRIKETHROUGH: u16 = 1 << 6;
    pub const OVERLINE: u16 = 1 << 7;
    pub const UNDERLINE_SINGLE: u16 = 1 << 8;
    pub const UNDERLINE_DOUBLE: u16 = 1 << 9;
    pub const UNDERLINE_CURLY: u16 = 1 << 10;
    pub const WIDE_LEAD: u16 = 1 << 11;
    pub const WIDE_TAIL: u16 = 1 << 12;
    pub const HYPERLINK: u16 = 1 << 13;
}

/// A clickable link segment on a single viewport row (from OSC 8 or plain-text URL detection).
/// Wrapped links emit one `GridLink` per occupied row sharing the full reconstructed `uri`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GridLink {
    pub uri: String,
    pub row: u16,
    pub start_col: u16,
    pub end_col: u16,
}

const CELL_TEXT_INLINE_CAP: usize = 14;

/// Compact UTF-8 grapheme storage for a terminal cell (16 bytes total).
/// Stores up to 14 UTF-8 bytes inline with zero heap allocation (covers ASCII, CJK,
/// box drawing, Nerd Font symbols, and most emoji); falls back to a boxed String for
/// longer multi-codepoint grapheme clusters.
#[derive(Clone, PartialEq, Eq)]
pub enum CellText {
    Inline {
        len: u8,
        buf: [u8; CELL_TEXT_INLINE_CAP],
    },
    Heap(Box<String>),
}

impl Default for CellText {
    #[inline]
    fn default() -> Self {
        Self::new()
    }
}

impl CellText {
    #[inline]
    pub const fn new() -> Self {
        Self::Inline {
            len: 0,
            buf: [0; CELL_TEXT_INLINE_CAP],
        }
    }

    #[inline]
    pub fn as_str(&self) -> &str {
        match self {
            Self::Inline { len, buf } => {
                // SAFETY: `buf[..*len]` is only ever populated from valid UTF-8 chars/strs.
                unsafe { std::str::from_utf8_unchecked(&buf[..usize::from(*len)]) }
            }
            Self::Heap(s) => s.as_str(),
        }
    }

    #[inline]
    pub fn clear(&mut self) {
        match self {
            Self::Inline { len, .. } => *len = 0,
            Self::Heap(_) => *self = Self::new(),
        }
    }

    #[inline]
    pub fn set_char(&mut self, ch: char) {
        let mut buf = [0u8; CELL_TEXT_INLINE_CAP];
        let encoded = ch.encode_utf8(&mut buf[..4]);
        let len = encoded.len() as u8;
        *self = Self::Inline { len, buf };
    }

    #[inline]
    pub fn set_str(&mut self, s: &str) {
        if s.len() <= CELL_TEXT_INLINE_CAP {
            let mut buf = [0u8; CELL_TEXT_INLINE_CAP];
            buf[..s.len()].copy_from_slice(s.as_bytes());
            *self = Self::Inline {
                len: s.len() as u8,
                buf,
            };
        } else {
            *self = Self::Heap(Box::new(s.to_owned()));
        }
    }

    #[inline]
    pub fn push(&mut self, ch: char) {
        let mut tmp = [0u8; 4];
        self.push_str(ch.encode_utf8(&mut tmp));
    }

    #[inline]
    pub fn push_str(&mut self, s: &str) {
        match self {
            Self::Inline { len, buf } => {
                let cur = usize::from(*len);
                if cur + s.len() <= CELL_TEXT_INLINE_CAP {
                    buf[cur..cur + s.len()].copy_from_slice(s.as_bytes());
                    *len = (cur + s.len()) as u8;
                } else {
                    let mut owned = String::with_capacity(cur + s.len());
                    owned.push_str(unsafe { std::str::from_utf8_unchecked(&buf[..cur]) });
                    owned.push_str(s);
                    *self = Self::Heap(Box::new(owned));
                }
            }
            Self::Heap(owned) => owned.push_str(s),
        }
    }
}

impl Deref for CellText {
    type Target = str;

    #[inline]
    fn deref(&self) -> &str {
        self.as_str()
    }
}

impl fmt::Debug for CellText {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Debug::fmt(self.as_str(), f)
    }
}

impl PartialEq<&str> for CellText {
    #[inline]
    fn eq(&self, other: &&str) -> bool {
        self.as_str() == *other
    }
}

impl PartialEq<str> for CellText {
    #[inline]
    fn eq(&self, other: &str) -> bool {
        self.as_str() == other
    }
}

impl From<&str> for CellText {
    #[inline]
    fn from(s: &str) -> Self {
        let mut ct = Self::new();
        ct.set_str(s);
        ct
    }
}

impl From<String> for CellText {
    #[inline]
    fn from(s: String) -> Self {
        if s.len() <= CELL_TEXT_INLINE_CAP {
            Self::from(s.as_str())
        } else {
            Self::Heap(Box::new(s))
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CellSnapshot {
    pub text: CellText,
    pub fg: RgbColor,
    pub bg: RgbColor,
    pub flags: u16,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CursorSnapshot {
    pub col: u16,
    pub row: u16,
    pub visible: bool,
}

/// Flat row-major viewport snapshot suitable for crossing UniFFI into Swift/Kotlin renderers
/// as well as headless inspection in `zjm` CLI / tests.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GridSnapshot {
    pub cols: u16,
    pub rows: u16,
    pub default_fg: RgbColor,
    pub default_bg: RgbColor,
    pub cursor: Option<CursorSnapshot>,
    /// True when the terminal currently has any DECSET mouse tracking mode active (1000/1002/1003).
    pub mouse_tracking: bool,
    /// Detected clickable links (OSC 8 hyperlinks and plain-text HTTP/HTTPS URLs).
    pub links: Vec<GridLink>,
    /// Row-major `rows * cols` cells.
    pub cells: Vec<CellSnapshot>,
}

impl GridSnapshot {
    /// Extract plain text lines (trailing spaces trimmed per row) for CLI display and tests.
    pub fn plain_lines(&self) -> Vec<String> {
        let cols = usize::from(self.cols);
        let rows = usize::from(self.rows);
        let mut out = Vec::with_capacity(rows);
        for r in 0..rows {
            let mut line = String::with_capacity(cols);
            let row_start = r * cols;
            for c in 0..cols {
                let cell = &self.cells[row_start + c];
                if (cell.flags & attr_flags::WIDE_TAIL) != 0 {
                    continue;
                }
                if cell.text.is_empty() {
                    line.push(' ');
                } else {
                    line.push_str(&cell.text);
                }
            }
            let trimmed = line.trim_end_matches(' ');
            out.push(trimmed.to_owned());
        }
        out
    }

    pub fn plain_text(&self) -> String {
        self.plain_lines().join("\n")
    }
}

/// Single-threaded owner of a `libghostty-vt` terminal and reusable render iterators.
pub struct LocalTerminal {
    terminal: Terminal<'static>,
    render_state: RenderState<'static>,
    row_iter: RowIterator<'static>,
    cell_iter: CellIterator<'static>,
    cols: u16,
    rows: u16,
    /// Scratch buffer reused across watch-frame ANSI writes.
    watch_buf: String,
    /// Previous watch viewport rows for row-level diffing (allocated only in Watch mode).
    prev_watch_rows: Vec<String>,
    /// Scratch buffer reused across cell grapheme extraction.
    grapheme_buf: String,
    /// Scratch buffer reused across OSC 8 hyperlink URI reads.
    osc8_buf: Vec<u8>,
    /// Cached viewport cells (terminal state + OSC 8 flags, before plain-text URL flags)
    /// so `Dirty::Partial` updates only re-read dirty rows.
    cache_valid: bool,
    cached_cols: u16,
    cached_rows: u16,
    cached_default_fg: RgbColor,
    cached_default_bg: RgbColor,
    cached_cells: Vec<CellSnapshot>,
    cached_row_wrapped: Vec<bool>,
    cached_row_osc8: Vec<Vec<GridLink>>,
}

impl LocalTerminal {
    pub fn new(cols: u16, rows: u16) -> Result<Self, TermError> {
        let cols = cols.max(1);
        let rows = rows.max(1);
        let mut terminal = Terminal::new(cols, rows)?;
        terminal
            .register_effects(ClipboardEffects::default())?
            .with_on_clipboard_write()?;
        Ok(Self {
            terminal,
            render_state: RenderState::new()?,
            row_iter: RowIterator::new()?,
            cell_iter: CellIterator::new()?,
            cols,
            rows,
            watch_buf: String::new(),
            prev_watch_rows: Vec::new(),
            grapheme_buf: String::new(),
            osc8_buf: Vec::new(),
            cache_valid: false,
            cached_cols: 0,
            cached_rows: 0,
            cached_default_fg: RgbColor::default(),
            cached_default_bg: RgbColor::default(),
            cached_cells: Vec::new(),
            cached_row_wrapped: Vec::new(),
            cached_row_osc8: Vec::new(),
        })
    }

    /// Drain any OSC 52 clipboard writes emitted since the last call.
    pub fn take_clipboard(&mut self) -> Vec<String> {
        self.terminal
            .effect_handler_mut::<ClipboardEffects>()
            .map(|h| std::mem::take(&mut h.pending_writes))
            .unwrap_or_default()
    }

    pub fn size(&self) -> (u16, u16) {
        (self.cols, self.rows)
    }

    pub fn resize(&mut self, cols: u16, rows: u16) -> Result<(), TermError> {
        let cols = cols.max(1);
        let rows = rows.max(1);
        if (cols, rows) != (self.cols, self.rows) {
            self.terminal.resize(cols, rows, 0, 0)?;
            self.cols = cols;
            self.rows = rows;
            self.cache_valid = false;
            self.prev_watch_rows.clear();
        }
        Ok(())
    }

    /// Feed raw VT bytes (Drive mode `Render` stream).
    pub fn feed_vt(&mut self, bytes: &[u8]) {
        self.terminal.vt_write(bytes);
    }

    /// Feed a Watch mode `PaneRenderUpdate` (full viewport ANSI rows + optional `(x, y)` cursor).
    /// Diffs against the previous watch frame so unchanged rows stay clean in `RenderState`.
    pub fn feed_watch_frame(&mut self, viewport: &[String], cursor: Option<(u32, u32)>) {
        self.watch_buf.clear();
        let max_rows = usize::from(self.rows);
        let full_repaint = self.prev_watch_rows.len() != max_rows;
        if full_repaint {
            self.prev_watch_rows.clear();
            self.prev_watch_rows.resize(max_rows, String::new());
            self.watch_buf.push_str("\x1b[0m\x1b[?25l\x1b[H\x1b[2J");
        } else {
            self.watch_buf.push_str("\x1b[0m\x1b[?25l");
        }

        for idx in 0..max_rows {
            let row = viewport.get(idx).map(String::as_str).unwrap_or("");
            if full_repaint || self.prev_watch_rows[idx] != row {
                let _ = write!(self.watch_buf, "\x1b[{};1H\x1b[0m{}\x1b[K", idx + 1, row);
                self.prev_watch_rows[idx].clear();
                self.prev_watch_rows[idx].push_str(row);
            }
        }
        if let Some((x, y)) = cursor {
            let col = (x.min(u32::from(self.cols.saturating_sub(1)))) + 1;
            let row = (y.min(u32::from(self.rows.saturating_sub(1)))) + 1;
            let _ = write!(self.watch_buf, "\x1b[{row};{col}H\x1b[?25h");
        }
        self.terminal.vt_write(self.watch_buf.as_bytes());
    }

    /// Pull a snapshot if dirty (or always if `force` is true), clearing dirty flags.
    pub fn snapshot(&mut self, force: bool) -> Result<Option<GridSnapshot>, TermError> {
        let snap = self.render_state.update(&self.terminal)?;
        let dirty = snap.dirty()?;
        if !force && dirty == Dirty::Clean {
            return Ok(None);
        }

        let cols = snap.cols()?;
        let rows = snap.rows()?;
        let colors = snap.colors()?;
        let default_fg: RgbColor = colors.foreground.into();
        let default_bg: RgbColor = colors.background.into();

        let cursor_state = snap.cursor()?;
        let cursor = cursor_state.viewport.map(|vp| CursorSnapshot {
            col: vp.x,
            row: vp.y,
            visible: cursor_state.visible,
        });

        let cols_n = usize::from(cols);
        let rows_n = usize::from(rows);
        let total_cells = cols_n * rows_n;
        let full_rebuild = !self.cache_valid
            || dirty == Dirty::Full
            || self.cached_cols != cols
            || self.cached_rows != rows
            || self.cached_default_fg != default_fg
            || self.cached_default_bg != default_bg
            || self.cached_cells.len() != total_cells;

        if full_rebuild {
            self.cached_cells.clear();
            self.cached_cells.resize(
                total_cells,
                CellSnapshot {
                    text: CellText::new(),
                    fg: default_fg,
                    bg: default_bg,
                    flags: 0,
                },
            );
            self.cached_row_wrapped.clear();
            self.cached_row_wrapped.resize(rows_n, false);
            self.cached_row_osc8.clear();
            self.cached_row_osc8.resize_with(rows_n, Vec::new);
            self.cached_cols = cols;
            self.cached_rows = rows;
            self.cached_default_fg = default_fg;
            self.cached_default_bg = default_bg;
        }

        let mut dirty_osc8_rows: Vec<(usize, Vec<u16>)> = Vec::new();
        if full_rebuild || dirty != Dirty::Clean {
            let mut row_iter = self.row_iter.update(&snap)?;
            let mut r_idx: usize = 0;
            while let Some(row) = row_iter.next() {
                if r_idx >= rows_n {
                    break;
                }
                if !full_rebuild && !row.dirty()? {
                    r_idx += 1;
                    continue;
                }

                let raw_row = row.raw_row().ok();
                self.cached_row_wrapped[r_idx] = raw_row
                    .and_then(|rr| rr.is_wrapped().ok())
                    .unwrap_or(false);
                let row_has_hyperlink = raw_row
                    .and_then(|rr| rr.has_hyperlink().ok())
                    .unwrap_or(true);

                self.cached_row_osc8[r_idx].clear();
                let mut osc8_cols: Vec<u16> = Vec::new();

                let mut cell_iter = self.cell_iter.update(row)?;
                let row_base = r_idx * cols_n;
                let mut c_idx: usize = 0;
                while let Some(cell) = cell_iter.next() {
                    if c_idx >= cols_n {
                        break;
                    }
                    let raw = cell.raw_cell()?;
                    let (content_tag, codepoint, has_styling, wide, has_hyperlink) =
                        raw.get_multi((
                            cell::ContentTag,
                            cell::Codepoint,
                            cell::HasStyling,
                            cell::Wide,
                            cell::HasHyperlink,
                        ))?;

                    let dst = &mut self.cached_cells[row_base + c_idx];
                    match content_tag {
                        CellContentTag::Codepoint => {
                            if codepoint != '\0' {
                                dst.text.set_char(codepoint);
                            } else {
                                dst.text.clear();
                            }
                        }
                        CellContentTag::CodepointGrapheme => {
                            cell.graphemes_utf8(&mut self.grapheme_buf)?;
                            dst.text.set_str(&self.grapheme_buf);
                        }
                        CellContentTag::BgColorPalette | CellContentTag::BgColorRgb => {
                            dst.text.clear();
                        }
                    }

                    let mut flags = 0u16;
                    if has_styling {
                        let style = cell.style()?;
                        dst.fg = cell.fg_color()?.map(RgbColor::from).unwrap_or(default_fg);
                        dst.bg = cell.bg_color()?.map(RgbColor::from).unwrap_or(default_bg);
                        if style.bold {
                            flags |= attr_flags::BOLD;
                        }
                        if style.italic {
                            flags |= attr_flags::ITALIC;
                        }
                        if style.faint {
                            flags |= attr_flags::FAINT;
                        }
                        if style.blink {
                            flags |= attr_flags::BLINK;
                        }
                        if style.inverse {
                            flags |= attr_flags::INVERSE;
                        }
                        if style.invisible {
                            flags |= attr_flags::INVISIBLE;
                        }
                        if style.strikethrough {
                            flags |= attr_flags::STRIKETHROUGH;
                        }
                        if style.overline {
                            flags |= attr_flags::OVERLINE;
                        }
                        match style.underline {
                            Underline::Single => flags |= attr_flags::UNDERLINE_SINGLE,
                            Underline::Double => flags |= attr_flags::UNDERLINE_DOUBLE,
                            Underline::Curly => flags |= attr_flags::UNDERLINE_CURLY,
                            _ => {}
                        }
                    } else {
                        dst.fg = default_fg;
                        dst.bg = if matches!(
                            content_tag,
                            CellContentTag::BgColorPalette | CellContentTag::BgColorRgb
                        ) {
                            cell.bg_color()?.map(RgbColor::from).unwrap_or(default_bg)
                        } else {
                            default_bg
                        };
                    }

                    match wide {
                        CellWide::Wide => flags |= attr_flags::WIDE_LEAD,
                        CellWide::SpacerTail | CellWide::SpacerHead => {
                            flags |= attr_flags::WIDE_TAIL;
                        }
                        CellWide::Narrow => {}
                    }
                    if row_has_hyperlink && has_hyperlink {
                        flags |= attr_flags::HYPERLINK;
                        osc8_cols.push(c_idx as u16);
                    }
                    dst.flags = flags;
                    c_idx += 1;
                }

                if !osc8_cols.is_empty() {
                    dirty_osc8_rows.push((r_idx, osc8_cols));
                }
                r_idx += 1;
            }
            self.cache_valid = true;
        }

        snap.clean()?;

        for (r_idx, osc8_cols) in dirty_osc8_rows {
            let row_links = &mut self.cached_row_osc8[r_idx];
            row_links.clear();
            let row_u16 = r_idx as u16;
            for col in osc8_cols {
                let Some(uri) = read_hyperlink_uri(&self.terminal, col, row_u16, &mut self.osc8_buf)
                else {
                    continue;
                };
                if let Some(last) = row_links.last_mut() {
                    if last.uri == uri && col == last.end_col.saturating_add(1) {
                        last.end_col = col;
                        continue;
                    }
                }
                row_links.push(GridLink {
                    uri,
                    row: row_u16,
                    start_col: col,
                    end_col: col,
                });
            }
        }

        let mouse_tracking = self.terminal.is_mouse_tracking().unwrap_or(false);
        let mut cells = self.cached_cells.clone();
        let mut links: Vec<GridLink> = Vec::new();
        for row_links in &self.cached_row_osc8 {
            if !row_links.is_empty() {
                links.extend(row_links.iter().cloned());
            }
        }
        detect_plain_text_links(cols, rows, &self.cached_row_wrapped, &mut cells, &mut links);

        Ok(Some(GridSnapshot {
            cols,
            rows,
            default_fg,
            default_bg,
            cursor,
            mouse_tracking,
            links,
            cells,
        }))
    }
}

fn read_hyperlink_uri(terminal: &Terminal<'_>, col: u16, row: u16, buf: &mut Vec<u8>) -> Option<String> {
    let grid_ref = terminal
        .grid_ref(Point::Viewport(Coordinate {
            x: col,
            y: u32::from(row),
        }))
        .ok()?;
    if buf.is_empty() {
        buf.resize(256, 0);
    }
    let len = match grid_ref.hyperlink_uri(buf) {
        Ok(n) => n,
        Err(GhosttyError::OutOfSpace { required }) => {
            buf.resize(required.min(4096), 0);
            grid_ref.hyperlink_uri(buf).ok()?
        }
        Err(_) => return None,
    };
    if len == 0 {
        return None;
    }
    std::str::from_utf8(&buf[..len]).ok().map(str::to_owned)
}

fn is_box_drawing_char(ch: char) -> bool {
    matches!(ch, '\u{2500}'..='\u{257F}')
}

fn is_vertical_pane_border(ch: char) -> bool {
    matches!(
        ch,
        '│' | '┃' | '║' | '┆' | '┇' | '┊' | '┋' | '├' | '┤' | '┣' | '┫' | '╠' | '╣' | '┼' | '╋'
    )
}

fn is_url_char(ch: char) -> bool {
    ch.is_ascii()
        && ('!'..='~').contains(&ch)
        && !matches!(ch, '<' | '>' | '"' | '`' | '{' | '}' | '|' | '^' | '\\')
}

fn cell_single_char(cell: &CellSnapshot) -> Option<char> {
    if (cell.flags & attr_flags::WIDE_TAIL) != 0 {
        return None;
    }
    let mut chars = cell.text.chars();
    let ch = chars.next()?;
    if chars.next().is_some() {
        return None;
    }
    Some(ch)
}

/// Find the `[left, right)` column span of the pane containing `col` on `row`,
/// bounded by box-drawing pane dividers (`│`, `┃`, etc.).
fn pane_bounds_on_row(cells: &[CellSnapshot], cols: usize, row: usize, col: usize) -> (usize, usize) {
    let base = row * cols;
    let mut left = 0usize;
    for c in (0..col).rev() {
        if cell_single_char(&cells[base + c]).is_some_and(is_box_drawing_char) {
            left = c + 1;
            break;
        }
    }
    let mut right = cols;
    for c in (col + 1)..cols {
        if cell_single_char(&cells[base + c]).is_some_and(is_box_drawing_char) {
            right = c;
            break;
        }
    }
    (left, right)
}

#[inline]
fn cell_single_ascii_byte(cell: &CellSnapshot) -> Option<u8> {
    if (cell.flags & attr_flags::WIDE_TAIL) != 0 {
        return None;
    }
    let bytes = cell.text.as_bytes();
    if bytes.len() == 1 {
        Some(bytes[0])
    } else {
        None
    }
}

fn scheme_len_at(
    cells: &[CellSnapshot],
    cols: usize,
    row: usize,
    col: usize,
    limit: usize,
) -> Option<usize> {
    if col + 7 > limit {
        return None;
    }
    let base = row * cols;
    let b0 = cell_single_ascii_byte(&cells[base + col])?;
    if !b0.eq_ignore_ascii_case(&b'h') {
        return None;
    }
    if !cell_single_ascii_byte(&cells[base + col + 1])?.eq_ignore_ascii_case(&b't')
        || !cell_single_ascii_byte(&cells[base + col + 2])?.eq_ignore_ascii_case(&b't')
        || !cell_single_ascii_byte(&cells[base + col + 3])?.eq_ignore_ascii_case(&b'p')
    {
        return None;
    }
    let b4 = cell_single_ascii_byte(&cells[base + col + 4])?;
    if b4 == b':' {
        if cell_single_ascii_byte(&cells[base + col + 5]) == Some(b'/')
            && cell_single_ascii_byte(&cells[base + col + 6]) == Some(b'/')
        {
            return Some(7);
        }
        return None;
    }
    if b4.eq_ignore_ascii_case(&b's')
        && col + 8 <= limit
        && cell_single_ascii_byte(&cells[base + col + 5]) == Some(b':')
        && cell_single_ascii_byte(&cells[base + col + 6]) == Some(b'/')
        && cell_single_ascii_byte(&cells[base + col + 7]) == Some(b'/')
    {
        return Some(8);
    }
    None
}

fn trim_url_trailing(url: &mut String) -> usize {
    let mut trimmed = 0usize;
    while let Some(last) = url.chars().last() {
        let drop_char = match last {
            '.' | ',' | ';' | ':' | '!' | '?' | '\'' => true,
            ')' => url.chars().filter(|&c| c == ')').count() > url.chars().filter(|&c| c == '(').count(),
            ']' => url.chars().filter(|&c| c == ']').count() > url.chars().filter(|&c| c == '[').count(),
            _ => false,
        };
        if drop_char {
            url.pop();
            trimmed += 1;
        } else {
            break;
        }
    }
    trimmed
}

fn detect_plain_text_links(
    cols: u16,
    rows: u16,
    row_wrapped: &[bool],
    cells: &mut [CellSnapshot],
    links: &mut Vec<GridLink>,
) {
    let cols_n = usize::from(cols);
    let rows_n = usize::from(rows);
    if cols_n < 8 || rows_n == 0 || cells.len() < cols_n * rows_n {
        return;
    }

    for r in 0..rows_n {
        let base = r * cols_n;
        let mut c = 0usize;
        while c + 7 < cols_n {
            if (cells[base + c].flags & attr_flags::HYPERLINK) != 0 {
                c += 1;
                continue;
            }
            let Some(scheme_len) = scheme_len_at(cells, cols_n, r, c, cols_n) else {
                c += 1;
                continue;
            };
            if c > 0 {
                if let Some(prev) = cell_single_ascii_byte(&cells[base + c - 1]) {
                    if prev.is_ascii_alphanumeric() {
                        c += 1;
                        continue;
                    }
                }
            }

            let (pane_left, pane_right) = pane_bounds_on_row(cells, cols_n, r, c);
            if c + scheme_len >= pane_right {
                c += 1;
                continue;
            }

            let mut url = String::new();
            let mut segments: Vec<(usize, usize, usize)> = Vec::new();
            let mut cur_r = r;
            let mut cur_c = c;
            let mut hit_osc8 = false;

            for _wrap_step in 0..8 {
                let seg_base = cur_r * cols_n;
                let seg_start = cur_c;
                let mut seg_end = seg_start;
                while cur_c < pane_right {
                    if (cells[seg_base + cur_c].flags & attr_flags::HYPERLINK) != 0 {
                        hit_osc8 = true;
                        break;
                    }
                    let Some(ch) = cell_single_char(&cells[seg_base + cur_c]) else {
                        break;
                    };
                    if !is_url_char(ch) {
                        break;
                    }
                    url.push(ch);
                    seg_end = cur_c;
                    cur_c += 1;
                }
                if cur_c == seg_start {
                    break;
                }
                segments.push((cur_r, seg_start, seg_end));
                if hit_osc8 || cur_c < pane_right || cur_r + 1 >= rows_n {
                    break;
                }

                let next_r = cur_r + 1;
                let next_base = next_r * cols_n;
                // Require matching left pane border when inside a right-hand vertical split.
                if pane_left > 0 {
                    let has_border = cell_single_char(&cells[next_base + pane_left - 1])
                        .is_some_and(is_vertical_pane_border);
                    if !has_border {
                        break;
                    }
                }
                let next_first = cell_single_char(&cells[next_base + pane_left]);
                let next_is_url = next_first.is_some_and(is_url_char);
                let next_starts_scheme =
                    scheme_len_at(cells, cols_n, next_r, pane_left, pane_right).is_some();
                let is_soft_wrap = row_wrapped.get(cur_r).copied().unwrap_or(false);
                if (!is_soft_wrap && !next_is_url) || !next_is_url || next_starts_scheme {
                    break;
                }
                cur_r = next_r;
                cur_c = pane_left;
            }

            let mut to_trim = trim_url_trailing(&mut url);
            while to_trim > 0 {
                if let Some(last) = segments.last_mut() {
                    let seg_len = last.2 - last.1 + 1;
                    if to_trim >= seg_len {
                        to_trim -= seg_len;
                        segments.pop();
                    } else {
                        last.2 -= to_trim;
                        to_trim = 0;
                    }
                } else {
                    break;
                }
            }

            // Require at least one host character after `http://` or `https://`.
            let host_tail = &url[scheme_len.min(url.len())..];
            let has_valid_host = host_tail
                .chars()
                .next()
                .is_some_and(|ch| ch.is_ascii_alphanumeric() || ch == '[');

            if has_valid_host && !segments.is_empty() {
                for &(sr, s_start, s_end) in &segments {
                    for col_i in s_start..=s_end {
                        cells[sr * cols_n + col_i].flags |= attr_flags::HYPERLINK;
                    }
                    links.push(GridLink {
                        uri: url.clone(),
                        row: sr as u16,
                        start_col: s_start as u16,
                        end_col: s_end as u16,
                    });
                }
                let first_seg_end = segments[0].2;
                c = first_seg_end + 1;
            } else {
                c += scheme_len;
            }
        }
    }

    detect_plain_text_image_paths(cols, rows, row_wrapped, cells, links);
}

fn is_path_prefix_boundary(prev: Option<char>) -> bool {
    match prev {
        None => true,
        Some(ch) if ch.is_whitespace() || is_vertical_pane_border(ch) => true,
        Some('(' | '[' | '{' | '<' | '\'' | '"' | '`' | '=' | ':' | ',' | ';' | '|') => true,
        Some(_) => false,
    }
}

fn image_path_prefix_len_at(
    cells: &[CellSnapshot],
    cols: usize,
    row: usize,
    col: usize,
    limit: usize,
) -> Option<usize> {
    let base = row * cols;
    let b0 = cell_single_ascii_byte(&cells[base + col])?;
    if b0 == b'/' {
        return (col + 2 <= limit).then_some(1);
    }
    if b0 == b'~'
        && col + 2 < limit
        && cell_single_ascii_byte(&cells[base + col + 1]) == Some(b'/')
    {
        return Some(2);
    }
    if b0.eq_ignore_ascii_case(&b'f')
        && col + 8 <= limit
        && cell_single_ascii_byte(&cells[base + col + 1])?.eq_ignore_ascii_case(&b'i')
        && cell_single_ascii_byte(&cells[base + col + 2])?.eq_ignore_ascii_case(&b'l')
        && cell_single_ascii_byte(&cells[base + col + 3])?.eq_ignore_ascii_case(&b'e')
        && cell_single_ascii_byte(&cells[base + col + 4]) == Some(b':')
        && cell_single_ascii_byte(&cells[base + col + 5]) == Some(b'/')
        && cell_single_ascii_byte(&cells[base + col + 6]) == Some(b'/')
    {
        return Some(7);
    }
    None
}

fn has_image_extension(path: &str) -> bool {
    let core = path.split(['?', '#']).next().unwrap_or(path);
    let fname = core.rsplit('/').next().unwrap_or(core);
    let Some((_, ext)) = fname.rsplit_once('.') else {
        return false;
    };
    if fname.starts_with('.') && fname.len() == ext.len() + 1 {
        return false;
    }
    matches!(
        ext.to_ascii_lowercase().as_str(),
        "png" | "jpg" | "jpeg" | "webp" | "gif" | "heic" | "heif" | "bmp" | "tif" | "tiff" | "svg"
    )
}

fn detect_plain_text_image_paths(
    cols: u16,
    rows: u16,
    row_wrapped: &[bool],
    cells: &mut [CellSnapshot],
    links: &mut Vec<GridLink>,
) {
    let cols_n = usize::from(cols);
    let rows_n = usize::from(rows);
    if cols_n < 6 || rows_n == 0 || cells.len() < cols_n * rows_n {
        return;
    }

    for r in 0..rows_n {
        let base = r * cols_n;
        let mut c = 0usize;
        while c + 5 < cols_n {
            if (cells[base + c].flags & attr_flags::HYPERLINK) != 0 {
                c += 1;
                continue;
            }
            let Some(prefix_len) = image_path_prefix_len_at(cells, cols_n, r, c, cols_n) else {
                c += 1;
                continue;
            };
            let prev = if c > 0 {
                cell_single_char(&cells[base + c - 1])
            } else {
                None
            };
            if !is_path_prefix_boundary(prev) {
                c += 1;
                continue;
            }

            let (pane_left, pane_right) = pane_bounds_on_row(cells, cols_n, r, c);
            if c + prefix_len >= pane_right {
                c += 1;
                continue;
            }

            let mut path = String::new();
            let mut segments: Vec<(usize, usize, usize)> = Vec::new();
            let mut cur_r = r;
            let mut cur_c = c;
            let mut hit_link = false;

            for _wrap_step in 0..8 {
                let seg_base = cur_r * cols_n;
                let seg_start = cur_c;
                let mut seg_end = seg_start;
                while cur_c < pane_right {
                    if (cells[seg_base + cur_c].flags & attr_flags::HYPERLINK) != 0 {
                        hit_link = true;
                        break;
                    }
                    let Some(ch) = cell_single_char(&cells[seg_base + cur_c]) else {
                        break;
                    };
                    if !is_url_char(ch) {
                        break;
                    }
                    path.push(ch);
                    seg_end = cur_c;
                    cur_c += 1;
                }
                if cur_c == seg_start {
                    break;
                }
                segments.push((cur_r, seg_start, seg_end));
                if hit_link || cur_c < pane_right || cur_r + 1 >= rows_n {
                    break;
                }

                let next_r = cur_r + 1;
                let next_base = next_r * cols_n;
                if pane_left > 0 {
                    let has_border = cell_single_char(&cells[next_base + pane_left - 1])
                        .is_some_and(is_vertical_pane_border);
                    if !has_border {
                        break;
                    }
                }
                let next_first = cell_single_char(&cells[next_base + pane_left]);
                let next_is_path = next_first.is_some_and(is_url_char);
                let next_starts_scheme =
                    scheme_len_at(cells, cols_n, next_r, pane_left, pane_right).is_some();
                let is_soft_wrap = row_wrapped.get(cur_r).copied().unwrap_or(false);
                if (!is_soft_wrap && !next_is_path) || !next_is_path || next_starts_scheme {
                    break;
                }
                cur_r = next_r;
                cur_c = pane_left;
            }

            let mut to_trim = trim_url_trailing(&mut path);
            while to_trim > 0 {
                if let Some(last) = segments.last_mut() {
                    let seg_len = last.2 - last.1 + 1;
                    if to_trim >= seg_len {
                        to_trim -= seg_len;
                        segments.pop();
                    } else {
                        last.2 -= to_trim;
                        to_trim = 0;
                    }
                } else {
                    break;
                }
            }

            if path.len() > prefix_len + 4 && has_image_extension(&path) && !segments.is_empty() {
                for &(sr, s_start, s_end) in &segments {
                    for col_i in s_start..=s_end {
                        cells[sr * cols_n + col_i].flags |= attr_flags::HYPERLINK;
                    }
                    links.push(GridLink {
                        uri: path.clone(),
                        row: sr as u16,
                        start_col: s_start as u16,
                        end_col: s_end as u16,
                    });
                }
                let first_seg_end = segments[0].2;
                c = first_seg_end + 1;
            } else {
                c += 1;
            }
        }
    }
}

type VtSnapshotResult = Result<(Option<GridSnapshot>, Vec<String>), TermError>;

enum TermCmd {
    Resize {
        cols: u16,
        rows: u16,
        reply: mpsc::Sender<Result<(), TermError>>,
    },
    FeedVt(Vec<u8>),
    FeedVtAndSnapshot {
        bytes: Vec<u8>,
        force: bool,
        reply: mpsc::Sender<VtSnapshotResult>,
    },
    FeedWatch {
        viewport: Vec<String>,
        cursor: Option<(u32, u32)>,
    },
    FeedWatchAndSnapshot {
        viewport: Vec<String>,
        cursor: Option<(u32, u32)>,
        force: bool,
        reply: mpsc::Sender<Result<Option<GridSnapshot>, TermError>>,
    },
    Snapshot {
        force: bool,
        reply: mpsc::Sender<Result<Option<GridSnapshot>, TermError>>,
    },
    TakeClipboard {
        reply: mpsc::Sender<Vec<String>>,
    },
}

/// Thread-safe handle to a `LocalTerminal` owned by a dedicated OS thread.
pub struct TerminalActor {
    tx: mpsc::Sender<TermCmd>,
    _join: JoinHandle<()>,
}

impl TerminalActor {
    pub fn spawn(cols: u16, rows: u16) -> Result<Self, TermError> {
        let (init_tx, init_rx) = mpsc::channel();
        let (tx, rx) = mpsc::channel::<TermCmd>();
        let join = thread::Builder::new()
            .name("zjm-term".into())
            .spawn(move || {
                let mut term = match LocalTerminal::new(cols, rows) {
                    Ok(t) => {
                        let _ = init_tx.send(Ok(()));
                        t
                    }
                    Err(e) => {
                        let _ = init_tx.send(Err(e));
                        return;
                    }
                };
                while let Ok(cmd) = rx.recv() {
                    match cmd {
                        TermCmd::Resize { cols, rows, reply } => {
                            let _ = reply.send(term.resize(cols, rows));
                        }
                        TermCmd::FeedVt(bytes) => {
                            term.feed_vt(&bytes);
                        }
                        TermCmd::FeedVtAndSnapshot {
                            bytes,
                            force,
                            reply,
                        } => {
                            term.feed_vt(&bytes);
                            let clip = term.take_clipboard();
                            let res = term.snapshot(force).map(|snap| (snap, clip));
                            let _ = reply.send(res);
                        }
                        TermCmd::FeedWatch { viewport, cursor } => {
                            term.feed_watch_frame(&viewport, cursor);
                        }
                        TermCmd::FeedWatchAndSnapshot {
                            viewport,
                            cursor,
                            force,
                            reply,
                        } => {
                            term.feed_watch_frame(&viewport, cursor);
                            let _ = reply.send(term.snapshot(force));
                        }
                        TermCmd::Snapshot { force, reply } => {
                            let _ = reply.send(term.snapshot(force));
                        }
                        TermCmd::TakeClipboard { reply } => {
                            let _ = reply.send(term.take_clipboard());
                        }
                    }
                }
            })
            .map_err(|_| TermError::Closed)?;

        init_rx.recv().map_err(|_| TermError::Closed)??;
        Ok(Self { tx, _join: join })
    }

    pub fn resize(&self, cols: u16, rows: u16) -> Result<(), TermError> {
        let (reply, rx) = mpsc::channel();
        self.tx
            .send(TermCmd::Resize { cols, rows, reply })
            .map_err(|_| TermError::Closed)?;
        rx.recv().map_err(|_| TermError::Closed)?
    }

    pub fn feed_vt(&self, bytes: Vec<u8>) -> Result<(), TermError> {
        self.tx
            .send(TermCmd::FeedVt(bytes))
            .map_err(|_| TermError::Closed)
    }

    /// Feed VT bytes, drain OSC 52 clipboard writes, and pull a snapshot in one actor round-trip.
    pub fn feed_vt_and_snapshot(
        &self,
        bytes: Vec<u8>,
        force: bool,
    ) -> Result<(Option<GridSnapshot>, Vec<String>), TermError> {
        let (reply, rx) = mpsc::channel();
        self.tx
            .send(TermCmd::FeedVtAndSnapshot {
                bytes,
                force,
                reply,
            })
            .map_err(|_| TermError::Closed)?;
        rx.recv().map_err(|_| TermError::Closed)?
    }

    pub fn feed_watch_frame(
        &self,
        viewport: Vec<String>,
        cursor: Option<(u32, u32)>,
    ) -> Result<(), TermError> {
        self.tx
            .send(TermCmd::FeedWatch { viewport, cursor })
            .map_err(|_| TermError::Closed)
    }

    /// Feed a watch viewport frame and pull a snapshot in one actor round-trip.
    pub fn feed_watch_and_snapshot(
        &self,
        viewport: Vec<String>,
        cursor: Option<(u32, u32)>,
        force: bool,
    ) -> Result<Option<GridSnapshot>, TermError> {
        let (reply, rx) = mpsc::channel();
        self.tx
            .send(TermCmd::FeedWatchAndSnapshot {
                viewport,
                cursor,
                force,
                reply,
            })
            .map_err(|_| TermError::Closed)?;
        rx.recv().map_err(|_| TermError::Closed)?
    }

    pub fn snapshot(&self, force: bool) -> Result<Option<GridSnapshot>, TermError> {
        let (reply, rx) = mpsc::channel();
        self.tx
            .send(TermCmd::Snapshot { force, reply })
            .map_err(|_| TermError::Closed)?;
        rx.recv().map_err(|_| TermError::Closed)?
    }

    pub fn take_clipboard(&self) -> Result<Vec<String>, TermError> {
        let (reply, rx) = mpsc::channel();
        self.tx
            .send(TermCmd::TakeClipboard { reply })
            .map_err(|_| TermError::Closed)?;
        rx.recv().map_err(|_| TermError::Closed)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn watch_frame_renders_styled_cells_and_cursor() {
        let mut term = LocalTerminal::new(20, 4).expect("terminal init");
        term.feed_watch_frame(
            &[
                "\x1b[1;38;2;255;128;0mhello\x1b[0m world".into(),
                "line two".into(),
            ],
            Some((5, 1)),
        );
        let snap = term.snapshot(true).unwrap().expect("dirty snapshot");
        assert_eq!((snap.cols, snap.rows), (20, 4));
        assert_eq!(snap.plain_lines()[0], "hello world");
        assert_eq!(snap.plain_lines()[1], "line two");
        let h = &snap.cells[0];
        assert_eq!(h.text, "h");
        assert_eq!(h.fg, RgbColor { r: 255, g: 128, b: 0 });
        assert_ne!(h.flags & attr_flags::BOLD, 0);
        assert_eq!(
            snap.cursor,
            Some(CursorSnapshot {
                col: 5,
                row: 1,
                visible: true
            })
        );
        // Second snapshot without new writes is clean.
        assert!(term.snapshot(false).unwrap().is_none());
    }

    #[test]
    fn terminal_actor_works_across_threads() {
        let actor = TerminalActor::spawn(16, 3).expect("actor spawn");
        actor.feed_vt(b"abc\r\n123".to_vec()).unwrap();
        let snap = actor.snapshot(true).unwrap().unwrap();
        assert_eq!(snap.plain_lines()[0], "abc");
        assert_eq!(snap.plain_lines()[1], "123");
    }

    #[test]
    fn osc52_clipboard_write_is_decoded_and_drained() {
        let mut term = LocalTerminal::new(16, 2).expect("terminal init");
        // Establish clean grid first so we verify standalone clean-grid OSC 52 leaves snapshot clean
        // while still delivering clipboard writes.
        let _ = term.snapshot(true).unwrap();

        // ST-terminated system clipboard ("hello" = "aGVsbG8=")
        term.feed_vt(b"\x1b]52;c;aGVsbG8=\x1b\\");
        assert_eq!(term.take_clipboard(), vec!["hello".to_owned()]);
        assert!(term.snapshot(false).unwrap().is_none());

        // BEL-terminated, primary selection 'p', and empty selection param
        term.feed_vt(b"\x1b]52;p;d29ybGQ=\x07");
        term.feed_vt(b"\x1b]52;;b2s=\x07");
        // Empty payload and read query (?) must not enqueue spurious clipboard writes.
        term.feed_vt(b"\x1b]52;c;\x07\x1b]52;c;?\x07");
        assert_eq!(
            term.take_clipboard(),
            vec!["world".to_owned(), "ok".to_owned()]
        );
        assert!(term.take_clipboard().is_empty());
    }

    #[test]
    fn decset_mouse_tracking_mode_is_reflected_in_snapshot() {
        let mut term = LocalTerminal::new(16, 2).expect("terminal init");
        let snap0 = term.snapshot(true).unwrap().unwrap();
        assert!(!snap0.mouse_tracking);

        term.feed_vt(b"\x1b[?1000;1006h");
        let snap1 = term.snapshot(true).unwrap().unwrap();
        assert!(snap1.mouse_tracking);

        term.feed_vt(b"\x1b[?1000;1006l");
        let snap2 = term.snapshot(true).unwrap().unwrap();
        assert!(!snap2.mouse_tracking);
    }

    #[test]
    fn osc8_hyperlink_is_extracted_with_exact_span() {
        let mut term = LocalTerminal::new(40, 3).expect("terminal init");
        term.feed_vt(b"open \x1b]8;;https://example.com/pr/42\x1b\\PR #42\x1b]8;;\x1b\\ now");
        let snap = term.snapshot(true).unwrap().unwrap();
        assert_eq!(snap.links.len(), 1);
        assert_eq!(
            snap.links[0],
            GridLink {
                uri: "https://example.com/pr/42".into(),
                row: 0,
                start_col: 5,
                end_col: 10,
            }
        );
        assert_ne!(snap.cells[5].flags & attr_flags::HYPERLINK, 0);
        assert_eq!(snap.cells[4].flags & attr_flags::HYPERLINK, 0);
    }

    #[test]
    fn plain_text_wrapped_urls_and_punctuation_trimming() {
        let mut term = LocalTerminal::new(24, 4).expect("terminal init");
        // Wraps across row 0 -> row 1; trailing paren & period are trimmed.
        term.feed_vt(b"(see https://example.com/path/to/resource_(v2)).\r\n");
        let snap = term.snapshot(true).unwrap().unwrap();
        let expected_uri = "https://example.com/path/to/resource_(v2)";
        assert_eq!(snap.links.len(), 2);
        assert_eq!(snap.links[0].uri, expected_uri);
        assert_eq!(snap.links[0].row, 0);
        assert_eq!((snap.links[0].start_col, snap.links[0].end_col), (5, 23));
        assert_eq!(snap.links[1].uri, expected_uri);
        assert_eq!(snap.links[1].row, 1);
        assert_eq!((snap.links[1].start_col, snap.links[1].end_col), (0, 21));
    }

    #[test]
    fn wrapped_url_respects_vertical_split_pane_border() {
        let mut term = LocalTerminal::new(30, 3).expect("terminal init");
        // Left pane (cols 0..14) wraps URL; right pane (cols 16..29) has unrelated text.
        term.feed_watch_frame(
            &[
                "https://foo.de│right_pane_1".into(),
                "v/bar/baz     │right_pane_2".into(),
            ],
            None,
        );
        let snap = term.snapshot(true).unwrap().unwrap();
        assert_eq!(snap.links.len(), 2);
        assert_eq!(snap.links[0].uri, "https://foo.dev/bar/baz");
        assert_eq!((snap.links[0].row, snap.links[0].start_col, snap.links[0].end_col), (0, 0, 13));
        assert_eq!(snap.links[1].uri, "https://foo.dev/bar/baz");
        assert_eq!((snap.links[1].row, snap.links[1].start_col, snap.links[1].end_col), (1, 0, 8));
        // Border and right pane cells must not be marked as hyperlink.
        assert_eq!(snap.cells[14].flags & attr_flags::HYPERLINK, 0);
        assert_eq!(snap.cells[15].flags & attr_flags::HYPERLINK, 0);
    }

    #[test]
    fn partial_row_cache_matches_fresh_snapshot_and_updates_wrapped_links() {
        let mut inc = LocalTerminal::new(24, 4).expect("inc init");
        let mut fresh = LocalTerminal::new(24, 4).expect("fresh init");

        let init = b"(see https://example.com/path/to/res)\r\n\x1b[48;2;40;50;60m   \x1b[0m \x1b[1;38;2;255;100;0mbold\x1b[0m";
        inc.feed_vt(init);
        fresh.feed_vt(init);
        let s0_inc = inc.snapshot(false).unwrap().expect("initial dirty");
        let s0_fresh = fresh.snapshot(false).unwrap().expect("initial dirty");
        assert_eq!(s0_inc, s0_fresh);
        assert_eq!(s0_inc.links.len(), 2);

        // Edit only row 1 (index 1), breaking the wrapped URL tail and updating styled text.
        let edit = b"\x1b[2;1Hcleared line           ";
        inc.feed_vt(edit);
        fresh.feed_vt(edit);
        let s1_inc = inc.snapshot(false).unwrap().expect("partial dirty");
        // Compare against a brand-new terminal replaying both writes.
        let mut replay = LocalTerminal::new(24, 4).expect("replay init");
        replay.feed_vt(init);
        replay.feed_vt(edit);
        let s1_replay = replay.snapshot(true).unwrap().expect("replay snap");
        assert_eq!(s1_inc, s1_replay);
        // Clean forced snapshot matches cached state.
        assert!(inc.snapshot(false).unwrap().is_none());
        assert_eq!(inc.snapshot(true).unwrap().unwrap(), s1_replay);
    }

    #[test]
    fn plain_text_image_paths_wrap_and_trim_punctuation() {
        let mut term = LocalTerminal::new(30, 6).expect("terminal init");
        term.feed_vt(
            b"(/home/erik/.cache/zj-mobile/uploads/paste_1798458039.png),\r\n~/shots/demo.webp!\r\nfile:///tmp/out.jpg.\r\n/tmp/not_an_image.txt\r\n",
        );
        let snap = term.snapshot(true).unwrap().unwrap();
        let uris: Vec<&str> = snap.links.iter().map(|l| l.uri.as_str()).collect();
        assert_eq!(
            uris,
            vec![
                "/home/erik/.cache/zj-mobile/uploads/paste_1798458039.png",
                "/home/erik/.cache/zj-mobile/uploads/paste_1798458039.png",
                "~/shots/demo.webp",
                "file:///tmp/out.jpg",
            ]
        );
        assert_eq!(snap.links[0].row, 0);
        assert_eq!((snap.links[0].start_col, snap.links[0].end_col), (1, 29));
        assert_eq!(snap.links[1].row, 1);
        assert_eq!((snap.links[1].start_col, snap.links[1].end_col), (0, 26));
        assert_eq!(snap.links[2].row, 2);
        assert_eq!((snap.links[2].start_col, snap.links[2].end_col), (0, 16));
        assert_eq!(snap.links[3].row, 3);
        assert_eq!((snap.links[3].start_col, snap.links[3].end_col), (0, 18));
    }

    #[test]
    fn cell_text_is_16_bytes_and_handles_inline_and_heap_graphemes() {
        assert_eq!(std::mem::size_of::<CellText>(), 16);
        assert_eq!(std::mem::size_of::<CellSnapshot>(), 24);
        let mut ct = CellText::new();
        ct.set_char('🚀');
        assert_eq!(ct, "🚀");
        let long_zwj = "👨\u{200d}👩\u{200d}👧\u{200d}👦";
        ct.set_str(long_zwj);
        assert_eq!(ct, long_zwj);
        ct.clear();
        assert!(ct.is_empty());
    }
}
