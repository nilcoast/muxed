use prost::Message;
use thiserror::Error;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

use crate::proto::{ClientToServerMsg, ServerToClientMsg};

pub const CONTRACT_VERSION: u32 = 1;
pub const CONTRACT_DIR: &str = "contract_version_1";

/// Upper bound on a single IPC frame to prevent OOM on garbage/drift.
const MAX_FRAME_BYTES: usize = 64 * 1024 * 1024;

#[derive(Debug, Error)]
pub enum WireError {
    #[error("ipc io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("frame too large: {0} bytes")]
    FrameTooLarge(usize),
    #[error("failed to decode protobuf frame: {0}")]
    Decode(#[from] prost::DecodeError),
}

pub async fn write_msg<W: AsyncWrite + Unpin>(
    writer: &mut W,
    msg: &ClientToServerMsg,
) -> Result<(), WireError> {
    let encoded = msg.encode_to_vec();
    let len = encoded.len() as u32;
    writer.write_all(&len.to_le_bytes()).await?;
    writer.write_all(&encoded).await?;
    writer.flush().await?;
    Ok(())
}

/// Stateful cancel-safe reader for length-prefixed protobuf `ServerToClientMsg` frames.
///
/// Unlike a free `read_msg` calling `read_exact` into stack locals, `FrameReader` keeps
/// partially-read header and body bytes inside `self`, so dropping a pending `read_msg`
/// future inside `tokio::select!` (e.g. when a command or keepalive tick fires) NEVER loses
/// bytes or desynchronizes the framing stream.
#[derive(Debug, Default)]
pub struct FrameReader {
    header: [u8; 4],
    header_read: usize,
    body: Vec<u8>,
    body_read: usize,
}

impl FrameReader {
    pub fn new() -> Self {
        Self::default()
    }

    /// Cancel-safely read the next length-prefixed `ServerToClientMsg`.
    /// Returns `Ok(None)` on clean EOF at a frame boundary.
    pub async fn read_msg<R: AsyncRead + Unpin>(
        &mut self,
        reader: &mut R,
    ) -> Result<Option<ServerToClientMsg>, WireError> {
        while self.header_read < 4 {
            let n = reader.read(&mut self.header[self.header_read..]).await?;
            if n == 0 {
                if self.header_read == 0 {
                    return Ok(None);
                }
                return Err(WireError::Io(std::io::Error::new(
                    std::io::ErrorKind::UnexpectedEof,
                    "eof mid-frame header",
                )));
            }
            self.header_read += n;
        }

        if self.body.is_empty() && self.body_read == 0 {
            let len = u32::from_le_bytes(self.header) as usize;
            if len > MAX_FRAME_BYTES {
                self.reset();
                return Err(WireError::FrameTooLarge(len));
            }
            self.body.resize(len, 0);
        }

        while self.body_read < self.body.len() {
            let n = reader.read(&mut self.body[self.body_read..]).await?;
            if n == 0 {
                self.reset();
                return Err(WireError::Io(std::io::Error::new(
                    std::io::ErrorKind::UnexpectedEof,
                    "eof mid-frame payload",
                )));
            }
            self.body_read += n;
        }

        let msg = ServerToClientMsg::decode(&self.body[..]);
        self.reset();
        Ok(Some(msg?))
    }

    fn reset(&mut self) {
        self.header_read = 0;
        self.body.clear();
        self.body_read = 0;
    }
}

pub async fn read_msg<R: AsyncRead + Unpin>(
    reader: &mut R,
) -> Result<Option<ServerToClientMsg>, WireError> {
    let mut frame = FrameReader::new();
    frame.read_msg(reader).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::proto::server_to_client_msg::Message as S2C;
    use crate::proto::RenderMsg;
    use tokio::io::AsyncWriteExt;

    #[tokio::test]
    async fn frame_reader_survives_cancellation_mid_header_and_mid_body() {
        let (mut tx, mut rx) = tokio::io::duplex(64);
        let mut reader = FrameReader::new();

        let orig = ServerToClientMsg {
            message: Some(S2C::Render(RenderMsg {
                content: "hello-cancel-safe-frame".into(),
            })),
        };
        let payload = orig.encode_to_vec();
        let len_bytes = (payload.len() as u32).to_le_bytes();

        // Send only 2 bytes of header, poll & cancel the read_msg future.
        tx.write_all(&len_bytes[..2]).await.unwrap();
        let res = tokio::time::timeout(
            std::time::Duration::from_millis(20),
            reader.read_msg(&mut rx),
        )
        .await;
        assert!(res.is_err(), "should time out waiting for rest of header");

        // Send remaining 2 header bytes + partial body, poll & cancel again.
        tx.write_all(&len_bytes[2..]).await.unwrap();
        tx.write_all(&payload[..5]).await.unwrap();
        let res = tokio::time::timeout(
            std::time::Duration::from_millis(20),
            reader.read_msg(&mut rx),
        )
        .await;
        assert!(res.is_err(), "should time out waiting for rest of body");

        // Send remaining body; frame MUST decode intact with zero desync.
        tx.write_all(&payload[5..]).await.unwrap();
        let decoded = reader.read_msg(&mut rx).await.unwrap().unwrap();
        match decoded.message {
            Some(S2C::Render(r)) => assert_eq!(r.content, "hello-cancel-safe-frame"),
            other => panic!("unexpected decoded message: {other:?}"),
        }
    }
}
