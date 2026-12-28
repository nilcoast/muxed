//! Drive-mode local echo prediction with prefix-matching reconciliation.
//!
//! Printable characters land immediately at the cursor and advance it; backspace steps left and
//! blanks the cell. Unlike naive one-frame echo (which snaps the cursor backward whenever an
//! in-flight or unrelated server `Render` frame arrives before the latest keystroke round-trips),
//! `reconcile` matches confirmed server prefixes and re-applies only the unconfirmed tail until
//! the server catches up or a short timeout expires.

use std::time::{Duration, Instant};

use crate::term::{attr_flags, GridSnapshot};

/// Discard unconfirmed local predictions after this window (handles non-echoing password prompts,
/// vim normal mode, and full-screen TUIs cleanly).
const PREDICTION_TTL: Duration = Duration::from_millis(350);

#[derive(Debug, Default)]
pub struct LocalEcho {
    /// Cursor `(col, row)` right before unconfirmed predictions began.
    origin: Option<(u16, u16)>,
    /// Unconfirmed backspaces from `origin.col` (applied before `inserts`).
    backspaces: u16,
    /// Unconfirmed printable characters typed after `backspaces`.
    inserts: Vec<char>,
    last_edit_at: Option<Instant>,
}

impl LocalEcho {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn has_pending(&self) -> bool {
        self.origin.is_some() && (self.backspaces > 0 || !self.inserts.is_empty())
    }

    /// Discard all pending local predictions (called on Enter, arrows, Ctrl/Alt, tab/pane switch).
    pub fn clear(&mut self) {
        self.origin = None;
        self.backspaces = 0;
        self.inserts.clear();
        self.last_edit_at = None;
    }

    /// Apply local echo of `text` directly onto `snap`, returning `true` if any cell changed.
    pub fn predict(&mut self, snap: &mut GridSnapshot, text: &str) -> bool {
        self.predict_at(snap, text, Instant::now())
    }

    fn predict_at(&mut self, snap: &mut GridSnapshot, text: &str, now: Instant) -> bool {
        if text.contains('\x1b') {
            self.clear();
            return false;
        }
        let Some(cursor) = snap.cursor.as_mut() else {
            return false;
        };
        if !cursor.visible {
            return false;
        }
        let cols = snap.cols;
        let rows = snap.rows;
        if cursor.row >= rows || cols == 0 {
            return false;
        }

        let row = cursor.row;
        let mut col = cursor.col;
        if let Some((_, orig_row)) = self.origin {
            if orig_row != row {
                self.clear();
            }
        }
        if self.origin.is_none() {
            self.origin = Some((col, row));
        }

        let row_start = usize::from(row) * usize::from(cols);
        let mut changed = false;

        for ch in text.chars() {
            if ch == '\x7f' {
                if col == 0 {
                    continue;
                }
                col -= 1;
                let idx = row_start + usize::from(col);
                if let Some(cell) = snap.cells.get_mut(idx) {
                    cell.text.clear();
                    cell.flags &= !(attr_flags::WIDE_LEAD | attr_flags::WIDE_TAIL);
                    changed = true;
                }
                if self.inserts.pop().is_none() {
                    self.backspaces = self.backspaces.saturating_add(1);
                }
            } else if !ch.is_control() {
                if col >= cols {
                    break;
                }
                let idx = row_start + usize::from(col);
                if let Some(cell) = snap.cells.get_mut(idx) {
                    cell.text.clear();
                    cell.text.push(ch);
                    cell.flags &= !(attr_flags::WIDE_LEAD | attr_flags::WIDE_TAIL);
                    col += 1;
                    changed = true;
                }
                self.inserts.push(ch);
            }
        }

        if changed {
            cursor.col = col;
            if self.backspaces == 0 && self.inserts.is_empty() {
                self.clear();
            } else {
                self.last_edit_at = Some(now);
            }
        } else if !self.has_pending() {
            self.clear();
        }
        changed
    }

    /// Reconcile an incoming authoritative server `Render` snapshot against in-flight local echo.
    /// Consumes any confirmed prefix and re-applies remaining unconfirmed edits so the cursor
    /// never snaps backward while typing faster than 1 RTT.
    pub fn reconcile(&mut self, snap: &mut GridSnapshot) {
        self.reconcile_at(snap, Instant::now());
    }

    fn reconcile_at(&mut self, snap: &mut GridSnapshot, now: Instant) {
        let Some((orig_col, orig_row)) = self.origin else {
            return;
        };
        if self.backspaces == 0 && self.inserts.is_empty() {
            self.clear();
            return;
        }
        if self
            .last_edit_at
            .is_none_or(|t| now.saturating_duration_since(t) > PREDICTION_TTL)
        {
            self.clear();
            return;
        }
        let Some(cursor) = snap.cursor else {
            self.clear();
            return;
        };
        if cursor.row != orig_row || cursor.row >= snap.rows || snap.cols == 0 {
            self.clear();
            return;
        }

        let srv_col = cursor.col;
        let row_start = usize::from(orig_row) * usize::from(snap.cols);

        // 1. Check whether server confirmed some/all pending backspaces.
        if self.backspaces > 0 {
            let min_col = orig_col.saturating_sub(self.backspaces);
            if srv_col <= orig_col && srv_col >= min_col {
                let confirmed_bs = orig_col - srv_col;
                self.backspaces -= confirmed_bs;
                let new_orig = srv_col;
                self.origin = Some((new_orig, orig_row));
                if self.backspaces == 0 && self.inserts.is_empty() {
                    self.clear();
                    return;
                }
                self.apply_pending_overlay(snap, new_orig, orig_row);
                return;
            }
            // Server may have jumped directly into inserting the replacement tail after backspaces.
            if !self.inserts.is_empty() && srv_col >= min_col {
                let confirmed_ins = usize::from(srv_col - min_col);
                if confirmed_ins <= self.inserts.len()
                    && cells_match_chars(snap, row_start, min_col, &self.inserts[..confirmed_ins])
                {
                    self.backspaces = 0;
                    self.inserts.drain(..confirmed_ins);
                    if self.inserts.is_empty() {
                        self.clear();
                        return;
                    }
                    self.origin = Some((srv_col, orig_row));
                    self.apply_pending_overlay(snap, srv_col, orig_row);
                    return;
                }
            }
            self.clear();
            return;
        }

        // 2. Pure inserts: check how many leading predicted chars the server has echoed.
        if srv_col >= orig_col {
            let confirmed = usize::from(srv_col - orig_col);
            if confirmed <= self.inserts.len()
                && cells_match_chars(snap, row_start, orig_col, &self.inserts[..confirmed])
            {
                self.inserts.drain(..confirmed);
                if self.inserts.is_empty() {
                    self.clear();
                    return;
                }
                self.origin = Some((srv_col, orig_row));
                self.apply_pending_overlay(snap, srv_col, orig_row);
                return;
            }
        }

        // Server moved elsewhere or echoed different characters (e.g. tab completion, vim, password).
        self.clear();
    }

    fn apply_pending_overlay(&self, snap: &mut GridSnapshot, start_col: u16, row: u16) {
        let cols = snap.cols;
        let row_start = usize::from(row) * usize::from(cols);
        let mut col = start_col;

        for _ in 0..self.backspaces {
            if col == 0 {
                break;
            }
            col -= 1;
            if let Some(cell) = snap.cells.get_mut(row_start + usize::from(col)) {
                cell.text.clear();
                cell.flags &= !(attr_flags::WIDE_LEAD | attr_flags::WIDE_TAIL);
            }
        }
        for &ch in &self.inserts {
            if col >= cols {
                break;
            }
            if let Some(cell) = snap.cells.get_mut(row_start + usize::from(col)) {
                cell.text.clear();
                cell.text.push(ch);
                cell.flags &= !(attr_flags::WIDE_LEAD | attr_flags::WIDE_TAIL);
                col += 1;
            }
        }
        if let Some(cursor) = snap.cursor.as_mut() {
            cursor.col = col;
        }
    }
}

fn cells_match_chars(snap: &GridSnapshot, row_start: usize, start_col: u16, expected: &[char]) -> bool {
    for (i, &ch) in expected.iter().enumerate() {
        let col = usize::from(start_col) + i;
        let Some(cell) = snap.cells.get(row_start + col) else {
            return false;
        };
        let mut chars = cell.text.chars();
        let actual = chars.next().unwrap_or(' ');
        if actual != ch || chars.next().is_some() {
            return false;
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::term::{CellSnapshot, CellText, CursorSnapshot, RgbColor};

    fn blank_grid(cols: u16, rows: u16, prompt: &str, cursor: Option<(u16, u16)>) -> GridSnapshot {
        let fg = RgbColor { r: 220, g: 220, b: 220 };
        let bg = RgbColor { r: 20, g: 20, b: 24 };
        let mut cells = vec![
            CellSnapshot {
                text: CellText::new(),
                fg,
                bg,
                flags: 0,
            };
            usize::from(cols) * usize::from(rows)
        ];
        for (i, ch) in prompt.chars().enumerate() {
            if i < usize::from(cols) {
                cells[i].text.push(ch);
            }
        }
        GridSnapshot {
            cols,
            rows,
            default_fg: fg,
            default_bg: bg,
            cursor: cursor.map(|(col, row)| CursorSnapshot {
                col,
                row,
                visible: true,
            }),
            mouse_tracking: false,
            links: Vec::new(),
            cells,
        }
    }

    #[test]
    fn prediction_lands_at_cursor_and_backspace_erases() {
        let mut snap = blank_grid(20, 2, "$ ", Some((2, 0)));
        let mut echo = LocalEcho::new();
        assert!(echo.predict(&mut snap, "ls"));
        assert!(echo.has_pending());
        assert_eq!(snap.plain_lines()[0], "$ ls");
        assert_eq!(snap.cursor.unwrap().col, 4);

        assert!(echo.predict(&mut snap, "\x7f"));
        assert_eq!(snap.plain_lines()[0], "$ l");
        assert_eq!(snap.cursor.unwrap().col, 3);

        // Escape and control sequences predict nothing and clear pending state.
        assert!(!echo.predict(&mut snap, "\r\x1b[A"));
        assert_eq!(snap.plain_lines()[0], "$ l");
        assert!(!echo.has_pending());

        // Stops at row end.
        let mut tight = blank_grid(4, 1, "ab", Some((2, 0)));
        assert!(echo.predict(&mut tight, "cdef"));
        assert_eq!(tight.plain_lines()[0], "abcd");
        assert_eq!(tight.cursor.unwrap().col, 4);
    }

    #[test]
    fn no_cursor_means_no_prediction() {
        let mut snap = blank_grid(10, 1, "$ ", None);
        let mut echo = LocalEcho::new();
        assert!(!echo.predict(&mut snap, "x"));
        assert!(!echo.has_pending());
    }

    #[test]
    fn reconcile_prevents_backward_cursor_snap_on_stale_and_partial_server_frames() {
        let t0 = Instant::now();
        let mut local = blank_grid(20, 2, "$ ", Some((2, 0)));
        let mut echo = LocalEcho::new();
        assert!(echo.predict_at(&mut local, "a", t0));
        assert!(echo.predict_at(&mut local, "b", t0 + Duration::from_millis(20)));
        assert!(echo.predict_at(&mut local, "c", t0 + Duration::from_millis(40)));
        assert_eq!(local.cursor.unwrap().col, 5);

        // 1. Unrelated pre-keystroke server frame arrives (cursor still at 2): cursor MUST stay at 5.
        let mut pre_frame = blank_grid(20, 2, "$ ", Some((2, 0)));
        echo.reconcile_at(&mut pre_frame, t0 + Duration::from_millis(50));
        assert_eq!(pre_frame.plain_lines()[0], "$ abc");
        assert_eq!(pre_frame.cursor.unwrap().col, 5);
        assert!(echo.has_pending());

        // 2. Partial server echo arrives for 'a' (cursor at 3): cursor stays at 5 with "bc" preserved.
        let mut partial = blank_grid(20, 2, "$ a", Some((3, 0)));
        echo.reconcile_at(&mut partial, t0 + Duration::from_millis(70));
        assert_eq!(partial.plain_lines()[0], "$ abc");
        assert_eq!(partial.cursor.unwrap().col, 5);
        assert!(echo.has_pending());

        // 3. Full catch-up arrives ("$ abc", cursor at 5): pending clears seamlessly.
        let mut full = blank_grid(20, 2, "$ abc", Some((5, 0)));
        echo.reconcile_at(&mut full, t0 + Duration::from_millis(100));
        assert_eq!(full.plain_lines()[0], "$ abc");
        assert_eq!(full.cursor.unwrap().col, 5);
        assert!(!echo.has_pending());
    }

    #[test]
    fn reconcile_discards_on_ttl_expiry_or_server_divergence() {
        let t0 = Instant::now();
        let mut local = blank_grid(20, 2, "Password: ", Some((10, 0)));
        let mut echo = LocalEcho::new();
        assert!(echo.predict_at(&mut local, "sec", t0));
        assert_eq!(local.cursor.unwrap().col, 13);

        // After TTL expires (e.g. non-echoing password prompt), server frame wins cleanly.
        let mut srv = blank_grid(20, 2, "Password: ", Some((10, 0)));
        echo.reconcile_at(&mut srv, t0 + Duration::from_millis(400));
        assert_eq!(srv.plain_lines()[0], "Password:");
        assert_eq!(srv.cursor.unwrap().col, 10);
        assert!(!echo.has_pending());

        // Server divergence (e.g. tab completion) discards prediction immediately.
        let mut local2 = blank_grid(20, 2, "$ ", Some((2, 0)));
        assert!(echo.predict_at(&mut local2, "gi", t0));
        let mut diverged = blank_grid(20, 2, "$ git-status", Some((12, 0)));
        echo.reconcile_at(&mut diverged, t0 + Duration::from_millis(40));
        assert_eq!(diverged.plain_lines()[0], "$ git-status");
        assert_eq!(diverged.cursor.unwrap().col, 12);
        assert!(!echo.has_pending());
    }

    #[test]
    fn reconcile_handles_backspace_and_autocorrect_replacement() {
        let t0 = Instant::now();
        let mut local = blank_grid(20, 2, "$ teh", Some((5, 0)));
        let mut echo = LocalEcho::new();
        assert!(echo.predict_at(&mut local, "\x7f\x7f", t0));
        assert!(echo.predict_at(&mut local, "he", t0 + Duration::from_millis(5)));
        assert_eq!(local.plain_lines()[0], "$ the");
        assert_eq!(local.cursor.unwrap().col, 5);

        // Server confirms the two backspaces first (col=3): remaining "he" stays visible at col=5.
        let mut after_bs = blank_grid(20, 2, "$ t", Some((3, 0)));
        echo.reconcile_at(&mut after_bs, t0 + Duration::from_millis(30));
        assert_eq!(after_bs.plain_lines()[0], "$ the");
        assert_eq!(after_bs.cursor.unwrap().col, 5);

        // Server confirms "he" (col=5): clears pending cleanly.
        let mut done = blank_grid(20, 2, "$ the", Some((5, 0)));
        echo.reconcile_at(&mut done, t0 + Duration::from_millis(60));
        assert_eq!(done.plain_lines()[0], "$ the");
        assert_eq!(done.cursor.unwrap().col, 5);
        assert!(!echo.has_pending());
    }
}
