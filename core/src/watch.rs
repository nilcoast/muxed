//! Watch mode: subscribes to one terminal pane via `SubscribeToPaneRenders` (zero geometry
//! impact, no attach slot) and feeds every full-viewport ANSI update + cursor into a
//! `libghostty-vt` `TerminalActor` sized to the pane's desktop geometry.

use russh::client::Msg;
use russh::ChannelStream;
use thiserror::Error;
use tracing::debug;

use crate::discovery::{self, DiscoveryError};
use crate::ipc;
use crate::proto::pane_id::PaneType;
use crate::proto::server_to_client_msg::Message as S2C;
use crate::ssh::{SshClient, SshError, StreamTransport};
use crate::term::{GridSnapshot, TermError, TerminalActor};
use crate::wire::{self, WireError};

#[derive(Debug, Error)]
pub enum WatchError {
    #[error("ssh error: {0}")]
    Ssh(#[from] SshError),
    #[error("discovery error: {0}")]
    Discovery(#[from] DiscoveryError),
    #[error("wire error: {0}")]
    Wire(#[from] WireError),
    #[error("terminal error: {0}")]
    Term(#[from] TermError),
    #[error("pane {0} not found in session")]
    PaneNotFound(u32),
    #[error("server error: {0}")]
    Server(String),
}

#[derive(Debug, Clone)]
pub enum WatchEvent {
    Frame {
        pane_id: u32,
        is_initial: bool,
        snapshot: GridSnapshot,
    },
    PaneClosed {
        pane_id: u32,
    },
    Closed,
}

pub struct WatchSession {
    stream: ChannelStream<Msg>,
    frame_reader: wire::FrameReader,
    transport: StreamTransport,
    term: TerminalActor,
    pane_id: u32,
    cols: u16,
    rows: u16,
}
impl WatchSession {
    /// Open a watch stream for `pane_id` in `session`.
    /// When `geometry` is `None`, queries `list_panes` once to size the local `libghostty-vt`
    /// terminal to the pane's content dimensions.
    pub async fn open(
        ssh: &SshClient,
        sock_dir: Option<&str>,
        session: &str,
        pane_id: u32,
        geometry: Option<(u16, u16)>,
        ansi: bool,
        scrollback: Option<u32>,
    ) -> Result<Self, WatchError> {
        let (cols, rows) = match geometry {
            Some((c, r)) => (c.max(1), r.max(1)),
            None => {
                let panes = discovery::list_panes(ssh, sock_dir, session).await?;
                let pane = panes
                    .into_iter()
                    .find(|p| p.id == pane_id)
                    .ok_or(WatchError::PaneNotFound(pane_id))?;
                (pane.content_cols.max(1), pane.content_rows.max(1))
            }
        };

        let dir = ssh.resolve_socket_dir(sock_dir).await?;
        let sock_path = format!("{dir}/{session}");
        let (mut stream, transport) = ssh.open_unix_socket(&sock_path).await?;
        let sub = ipc::subscribe_to_pane_renders(&[pane_id], ansi, scrollback);
        wire::write_msg(&mut stream, &sub).await?;
        debug!(%session, pane_id, cols, rows, ?transport, "opened watch subscription");

        let term = TerminalActor::spawn(cols, rows)?;
        Ok(Self {
            stream,
            frame_reader: wire::FrameReader::new(),
            transport,
            term,
            pane_id,
            cols,
            rows,
        })
    }

    pub fn transport(&self) -> StreamTransport {
        self.transport
    }

    pub fn size(&self) -> (u16, u16) {
        (self.cols, self.rows)
    }

    /// Resize the local libghostty-vt terminal (e.g. after polling updated `list-panes` geometry).
    pub fn set_geometry(&mut self, cols: u16, rows: u16) -> Result<(), WatchError> {
        let cols = cols.max(1);
        let rows = rows.max(1);
        if (cols, rows) != (self.cols, self.rows) {
            self.term.resize(cols, rows)?;
            self.cols = cols;
            self.rows = rows;
        }
        Ok(())
    }

    /// Wait for the next watch event (frame snapshot, pane close, or stream close).
    pub async fn next_event(&mut self) -> Result<WatchEvent, WatchError> {
        loop {
            let Some(msg) = self.frame_reader.read_msg(&mut self.stream).await? else {
                return Ok(WatchEvent::Closed);
            };
            match msg.message {
                Some(S2C::PaneRenderUpdate(update)) => {
                    let id = match update.pane_id.and_then(|p| p.pane_type) {
                        Some(PaneType::Terminal(id)) | Some(PaneType::Plugin(id)) => id,
                        None => self.pane_id,
                    };
                    // Grow rows if the server delivers more rows than our initial guess.
                    let update_rows = u16::try_from(update.viewport.len()).unwrap_or(self.rows);
                    if update_rows > self.rows {
                        self.set_geometry(self.cols, update_rows)?;
                    }
                    let cursor = update.cursor.map(|c| (c.x, c.y));
                    if let Some(snapshot) = self.term.feed_watch_and_snapshot(
                        update.viewport,
                        cursor,
                        update.is_initial,
                    )? {
                        return Ok(WatchEvent::Frame {
                            pane_id: id,
                            is_initial: update.is_initial,
                            snapshot,
                        });
                    }
                }
                Some(S2C::SubscribedPaneClosed(closed)) => {
                    let id = match closed.pane_id.and_then(|p| p.pane_type) {
                        Some(PaneType::Terminal(id)) | Some(PaneType::Plugin(id)) => id,
                        None => self.pane_id,
                    };
                    return Ok(WatchEvent::PaneClosed { pane_id: id });
                }
                Some(S2C::LogError(err)) => {
                    return Err(WatchError::Server(err.lines.join("\n")));
                }
                Some(S2C::Exit(_)) => return Ok(WatchEvent::Closed),
                _ => {}
            }
        }
    }
}
