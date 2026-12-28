use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use russh::client::{self, AuthResult, Config, Handle, Handler, Msg};
use russh::keys::{
    decode_secret_key, load_secret_key, HashAlg, PrivateKeyWithHashAlg, PublicKeyOrCertificate,
};
use russh::{ChannelMsg, ChannelStream};
use thiserror::Error;
use tokio::sync::OnceCell;
use tracing::debug;

#[derive(Debug, Error)]
pub enum SshError {
    #[error("ssh error: {0}")]
    Russh(#[from] russh::Error),
    #[error("ssh key error: {0}")]
    Key(#[from] russh::keys::Error),
    #[error("connection timed out after {0:?}")]
    Timeout(Duration),
    #[error("host key mismatch for {host}:{port} (expected {expected}, got {actual})")]
    HostKeyMismatch {
        host: String,
        port: u16,
        expected: String,
        actual: String,
    },
    #[error("authentication failed for {user}@{host}:{port}")]
    AuthFailed {
        user: String,
        host: String,
        port: u16,
    },
    #[error("exec `{cmd}` failed (status {status}): {stderr}")]
    ExecFailed {
        cmd: String,
        status: u32,
        stderr: String,
    },
    #[error("streamlocal `{path}` refused and socat fallback failed: {reason}")]
    StreamLocalFailed { path: String, reason: String },
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
}

#[derive(Debug, Clone)]
pub struct ConnectOpts {
    pub host: String,
    pub port: u16,
    pub user: String,
    pub key_path: Option<PathBuf>,
    /// In-memory OpenSSH/PEM private key (e.g. from iOS Keychain).
    pub key_pem: Option<String>,
    /// Optional passphrase for an encrypted private key.
    pub key_passphrase: Option<String>,
    /// Optional SSH password (supports both `password` and `keyboard-interactive` auth).
    pub password: Option<String>,
    /// Optional pinned SHA-256 host key fingerprint (`SHA256:...`). When `None`, TOFU accepts
    /// and records the observed fingerprint on `SshClient::server_host_key_sha256()`.
    pub expected_host_key_sha256: Option<String>,
    pub connect_timeout: Duration,
    pub keepalive_interval: Option<Duration>,
    pub keepalive_max: usize,
    /// When true, allow falling back to `exec socat - UNIX-CONNECT:<sock>` if
    /// `direct-streamlocal@openssh.com` is refused.
    pub allow_socat_fallback: bool,
    /// When true, attempt SSH `none` authentication before trying publickey/agent auth
    /// (useful for Tailscale SSH when a client key is also configured). Defaults to `false`
    /// so plain `sshd` connections skip the wasted `none` auth round-trip.
    pub try_none_auth_first: bool,
}

impl ConnectOpts {
    pub fn new(host: impl Into<String>, user: impl Into<String>) -> Self {
        Self {
            host: host.into(),
            port: 22,
            user: user.into(),
            key_path: None,
            key_pem: None,
            key_passphrase: None,
            password: None,
            expected_host_key_sha256: None,
            connect_timeout: Duration::from_secs(10),
            keepalive_interval: Some(Duration::from_secs(5)),
            keepalive_max: 2,
            allow_socat_fallback: true,
            try_none_auth_first: false,
        }
    }

    /// Compute the ordered list of SSH authentication methods to attempt.
    pub(crate) fn auth_plan(&self) -> Vec<AuthMethod> {
        let mut plan = Vec::with_capacity(4);
        if self.try_none_auth_first {
            plan.push(AuthMethod::None);
        }
        if self.key_pem.is_some() {
            plan.push(AuthMethod::KeyPem);
        } else if self.key_path.is_some() {
            plan.push(AuthMethod::KeyPath);
        } else if self.password.is_none() {
            plan.push(AuthMethod::Agent);
            if !self.try_none_auth_first {
                plan.push(AuthMethod::None);
            }
        }
        if self.password.is_some() {
            plan.push(AuthMethod::Password);
            plan.push(AuthMethod::KeyboardInteractive);
        }
        plan
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum AuthMethod {
    None,
    KeyPem,
    KeyPath,
    Agent,
    Password,
    KeyboardInteractive,
}
pub struct ExecOutput {
    pub stdout: String,
    pub stderr: String,
    pub exit_status: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StreamTransport {
    DirectStreamLocal,
    SocatFallback,
}

struct ClientHandler {
    expected_sha256: Option<String>,
    observed_sha256: Arc<Mutex<Option<String>>>,
}

impl Handler for ClientHandler {
    type Error = russh::Error;

    async fn check_server_key(
        &mut self,
        server_public_key: &PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        let fp = server_public_key
            .public_key()
            .fingerprint(HashAlg::Sha256)
            .to_string();
        if let Ok(mut slot) = self.observed_sha256.lock() {
            *slot = Some(fp.clone());
        }
        if let Some(expected) = &self.expected_sha256 {
            return Ok(expected == &fp);
        }
        Ok(true)
    }
}

pub struct SshClient {
    handle: Handle<ClientHandler>,
    opts: ConnectOpts,
    server_host_key_sha256: Option<String>,
    cached_sock_dir: OnceCell<String>,
    cached_zellij_version: OnceCell<Option<(u32, u32, u32)>>,
}

impl SshClient {
    pub async fn connect(opts: ConnectOpts) -> Result<Self, SshError> {
        let config = Arc::new(Config {
            keepalive_interval: opts.keepalive_interval,
            keepalive_max: opts.keepalive_max,
            ..Default::default()
        });

        let observed_sha256 = Arc::new(Mutex::new(None));
        let mut handle = Self::connect_with_mdns_fallback(
            Arc::clone(&config),
            &opts,
            Arc::clone(&observed_sha256),
        )
        .await?;
        let server_host_key_sha256 = observed_sha256.lock().ok().and_then(|g| g.clone());

        let mut authed = false;
        for method in opts.auth_plan() {
            match method {
                AuthMethod::None => match handle.authenticate_none(&opts.user).await {
                    Ok(AuthResult::Success) => {
                        debug!(host = %opts.host, user = %opts.user, "authenticated via ssh none");
                        authed = true;
                        break;
                    }
                    Ok(AuthResult::Failure { .. }) => {}
                    Err(e) => {
                        debug!(host = %opts.host, error = %e, "ssh none auth errored");
                    }
                },
                AuthMethod::KeyPem => {
                    if let Some(pem) = &opts.key_pem {
                        let key = decode_secret_key(pem, opts.key_passphrase.as_deref())?;
                        let hash_alg = if key.algorithm().is_rsa() {
                            handle.best_supported_rsa_hash().await?.flatten()
                        } else {
                            None
                        };
                        let res = handle
                            .authenticate_publickey(
                                &opts.user,
                                PrivateKeyWithHashAlg::new(Arc::new(key), hash_alg),
                            )
                            .await?;
                        if matches!(res, AuthResult::Success) {
                            debug!(host = %opts.host, user = %opts.user, "authenticated via ssh key_pem");
                            authed = true;
                            break;
                        }
                    }
                }
                AuthMethod::KeyPath => {
                    if let Some(key_path) = &opts.key_path {
                        let key = load_secret_key(key_path, opts.key_passphrase.as_deref())?;
                        let hash_alg = if key.algorithm().is_rsa() {
                            handle.best_supported_rsa_hash().await?.flatten()
                        } else {
                            None
                        };
                        let res = handle
                            .authenticate_publickey(
                                &opts.user,
                                PrivateKeyWithHashAlg::new(Arc::new(key), hash_alg),
                            )
                            .await?;
                        if matches!(res, AuthResult::Success) {
                            debug!(host = %opts.host, user = %opts.user, "authenticated via ssh key_path");
                            authed = true;
                            break;
                        }
                    }
                }
                AuthMethod::Agent => {
                    if try_agent_auth(&mut handle, &opts.user).await? {
                        authed = true;
                        break;
                    }
                }
                AuthMethod::Password => {
                    if let Some(pw) = &opts.password {
                        match handle.authenticate_password(&opts.user, pw).await {
                            Ok(AuthResult::Success) => {
                                debug!(host = %opts.host, user = %opts.user, "authenticated via ssh password");
                                authed = true;
                                break;
                            }
                            Ok(AuthResult::Failure { .. }) => {}
                            Err(e) => {
                                debug!(host = %opts.host, error = %e, "ssh password auth errored");
                            }
                        }
                    }
                }
                AuthMethod::KeyboardInteractive => {
                    if let Some(pw) = &opts.password {
                        if try_keyboard_interactive_auth(&mut handle, &opts.user, pw).await {
                            debug!(host = %opts.host, user = %opts.user, "authenticated via ssh keyboard-interactive");
                            authed = true;
                            break;
                        }
                    }
                }
            }
        }

        if !authed {
            return Err(SshError::AuthFailed {
                user: opts.user,
                host: opts.host,
                port: opts.port,
            });
        }

        Ok(Self {
            handle,
            opts,
            server_host_key_sha256,
            cached_sock_dir: OnceCell::new(),
            cached_zellij_version: OnceCell::new(),
        })
    }
    async fn connect_with_mdns_fallback(
        config: Arc<Config>,
        opts: &ConnectOpts,
        observed_sha256: Arc<Mutex<Option<String>>>,
    ) -> Result<Handle<ClientHandler>, SshError> {
        let first_err = match Self::dial_once(
            Arc::clone(&config),
            opts.host.as_str(),
            opts,
            Arc::clone(&observed_sha256),
        )
        .await
        {
            Ok(handle) => return Ok(handle),
            Err(err) => err,
        };

        // On home LAN (especially iOS where POSIX getaddrinfo skips search domains),
        // a single-label hostname like `framework-desktop` resolves via mDNS as `<host>.local`.
        let should_try_mdns = !opts.host.contains('.')
            && opts.host.parse::<std::net::IpAddr>().is_err()
            && matches!(first_err, SshError::Russh(russh::Error::IO(_)));
        if !should_try_mdns {
            return Err(first_err);
        }

        let mdns_host = format!("{}.local", opts.host);
        debug!(host = %opts.host, mdns_host = %mdns_host, "retrying bare hostname via mDNS .local");
        match Self::dial_once(config, &mdns_host, opts, observed_sha256).await {
            Ok(handle) => Ok(handle),
            Err(_) => Err(first_err),
        }
    }

    async fn dial_once(
        config: Arc<Config>,
        target_host: &str,
        opts: &ConnectOpts,
        observed_sha256: Arc<Mutex<Option<String>>>,
    ) -> Result<Handle<ClientHandler>, SshError> {
        let handler = ClientHandler {
            expected_sha256: opts.expected_host_key_sha256.clone(),
            observed_sha256: Arc::clone(&observed_sha256),
        };
        let connect_fut = client::connect(config, (target_host, opts.port), handler);
        match tokio::time::timeout(opts.connect_timeout, connect_fut).await {
            Ok(Ok(handle)) => Ok(handle),
            Ok(Err(err)) => {
                if let Some(expected) = &opts.expected_host_key_sha256 {
                    let actual = observed_sha256.lock().ok().and_then(|g| g.clone());
                    if let Some(actual) = actual {
                        if &actual != expected {
                            return Err(SshError::HostKeyMismatch {
                                host: opts.host.clone(),
                                port: opts.port,
                                expected: expected.clone(),
                                actual,
                            });
                        }
                    }
                }
                Err(SshError::Russh(err))
            }
            Err(_) => Err(SshError::Timeout(opts.connect_timeout)),
        }
    }

    pub fn opts(&self) -> &ConnectOpts {
        &self.opts
    }

    pub fn server_host_key_sha256(&self) -> Option<&str> {
        self.server_host_key_sha256.as_deref()
    }

    pub fn is_closed(&self) -> bool {
        self.handle.is_closed()
    }

    /// Send an SSH keepalive ping and wait up to `timeout` for the peer reply.
    pub async fn ping(&self, timeout: Duration) -> Result<(), SshError> {
        match tokio::time::timeout(timeout, self.handle.send_ping()).await {
            Ok(Ok(())) => Ok(()),
            Ok(Err(e)) => Err(SshError::Russh(e)),
            Err(_) => Err(SshError::Timeout(timeout)),
        }
    }

    pub async fn exec(&self, cmd: &str) -> Result<ExecOutput, SshError> {
        let mut channel = self.handle.channel_open_session().await?;
        channel.exec(true, cmd).await?;

        let mut stdout = Vec::new();
        let mut stderr = Vec::new();
        let mut exit_status = 0u32;

        while let Some(msg) = channel.wait().await {
            match msg {
                ChannelMsg::Data { data } => stdout.extend_from_slice(&data),
                ChannelMsg::ExtendedData { data, ext: 1 } => {
                    stderr.extend_from_slice(&data)
                }
                ChannelMsg::ExitStatus { exit_status: code } => exit_status = code,
                ChannelMsg::Eof | ChannelMsg::Close => {}
                _ => {}
            }
        }

        Ok(ExecOutput {
            stdout: String::from_utf8_lossy(&stdout).into_owned(),
            stderr: String::from_utf8_lossy(&stderr).into_owned(),
            exit_status,
        })
    }

    /// Open a streaming SSH exec channel (stdin/stdout, no PTY), e.g. for `tmux -CC`.
    pub async fn open_exec_stream(&self, cmd: &str) -> Result<ChannelStream<Msg>, SshError> {
        let channel = self.handle.channel_open_session().await?;
        channel.exec(true, cmd.as_bytes()).await?;
        debug!(cmd = %cmd, "opened streaming exec channel");
        Ok(channel.into_stream())
    }

    /// Resolve the remote zellij socket directory (`$ZELLIJ_SOCKET_DIR` or
    /// `$XDG_RUNTIME_DIR/zellij` or `/tmp/zellij-$(id -u)`), appending `contract_version_1`.
    pub async fn resolve_socket_dir(&self, explicit_dir: Option<&str>) -> Result<String, SshError> {
        if let Some(dir) = explicit_dir {
            let trimmed = dir.trim_end_matches('/');
            if trimmed.ends_with("/contract_version_1") {
                return Ok(trimmed.to_owned());
            }
            return Ok(format!("{trimmed}/contract_version_1"));
        }
        self.cached_sock_dir
            .get_or_try_init(|| async {
                let cmd = r#"sh -c 'base="${ZELLIJ_SOCKET_DIR:-${XDG_RUNTIME_DIR:-/tmp/zellij-$(id -u)}/zellij}"; printf "%s/contract_version_1" "$base"'"#;
                let out = self.exec(cmd).await?;
                if out.exit_status != 0 {
                    return Err(SshError::ExecFailed {
                        cmd: cmd.to_owned(),
                        status: out.exit_status,
                        stderr: out.stderr,
                    });
                }
                Ok(out.stdout.trim().to_owned())
            })
            .await
            .cloned()
    }
    /// Resolve the remote Unix socket path for `session`.
    /// Supports both legacy Zellij (`<= 0.46.0`, socket named `<dir>/<session>`) and upstream
    /// Zellij `0.46.1+` (`session_index*.sqlite` mapping `name -> 12-hex-char id` -> `<dir>/<id>`).
    pub async fn resolve_session_socket_path(
        &self,
        explicit_dir: Option<&str>,
        session: &str,
    ) -> Result<String, SshError> {
        let dir = self.resolve_socket_dir(explicit_dir).await?;
        let cmd = build_resolve_session_socket_cmd(&dir, session);
        let out = self.exec(&cmd).await?;
        let resolved = out.stdout.trim();
        if resolved.is_empty() {
            Ok(format!("{dir}/{session}"))
        } else {
            Ok(resolved.to_owned())
        }
    }

    /// Probe and cache the remote `zellij --version` semantic version tuple `(major, minor, patch)`.
    /// Used to enable Zellij 0.45+ mobile RPC extensions (`SetMobileRenderPreferences`,
    /// `FocusGuestSession`) while remaining cleanly compatible with stock Zellij 0.43/0.44 servers.
    pub async fn remote_zellij_version(&self) -> Option<(u32, u32, u32)> {
        *self
            .cached_zellij_version
            .get_or_init(|| async {
                let out = self.exec("zellij --version 2>/dev/null").await.ok()?;
                if out.exit_status != 0 {
                    return None;
                }
                parse_semver(&out.stdout)
            })
            .await
    }

    /// Upload raw bytes to a file inside `~/.cache/zj-mobile/uploads/` (or a specified relative
    /// filename sanitized to basename) over SSH exec stdin and return the resolved remote path.
    pub async fn upload_file(&self, filename: &str, data: &[u8]) -> Result<String, SshError> {
        let clean_name = sanitize_upload_filename(filename);
        let cmd = format!(
            "sh -c 'dir=\"${{XDG_CACHE_HOME:-$HOME/.cache}}/zj-mobile/uploads\"; mkdir -p \"$dir\" && target=\"$dir/$1\" && cat > \"$target\" && printf \"%s\" \"$target\"' _ {}",
            shell_single_quote(&clean_name)
        );
        let mut channel = self.handle.channel_open_session().await?;
        channel.exec(true, cmd.as_bytes()).await?;
        // Stream in 32 KiB chunks to respect SSH channel window sizing.
        for chunk in data.chunks(32 * 1024) {
            channel.data(chunk).await?;
        }
        channel.eof().await?;

        let mut stdout = Vec::new();
        let mut stderr = Vec::new();
        let mut exit_status = 0u32;
        while let Some(msg) = channel.wait().await {
            match msg {
                ChannelMsg::Data { data } => stdout.extend_from_slice(&data),
                ChannelMsg::ExtendedData { data, ext: 1 } => stderr.extend_from_slice(&data),
                ChannelMsg::ExitStatus { exit_status: code } => exit_status = code,
                ChannelMsg::Eof | ChannelMsg::Close => {}
                _ => {}
            }
        }
        if exit_status != 0 {
            return Err(SshError::ExecFailed {
                cmd: "upload_file".into(),
                status: exit_status,
                stderr: String::from_utf8_lossy(&stderr).into_owned(),
            });
        }
        Ok(String::from_utf8_lossy(&stdout).trim().to_owned())
    }

    /// Download raw bytes of a remote file (expanding leading `~/`) over SSH exec, capped at `max_bytes`.
    pub async fn download_file(
        &self,
        remote_path: &str,
        max_bytes: usize,
    ) -> Result<Vec<u8>, SshError> {
        let cap = max_bytes.clamp(1, 32 * 1024 * 1024);
        let cmd = build_download_file_cmd(remote_path, cap);
        let mut channel = self.handle.channel_open_session().await?;
        channel.exec(true, cmd.as_bytes()).await?;

        let mut stdout = Vec::new();
        let mut stderr = Vec::new();
        let mut exit_status = 0u32;
        let mut exceeded = false;
        while let Some(msg) = channel.wait().await {
            match msg {
                ChannelMsg::Data { data } => {
                    if stdout.len().saturating_add(data.len()) > cap {
                        exceeded = true;
                        break;
                    }
                    stdout.extend_from_slice(&data);
                }
                ChannelMsg::ExtendedData { data, ext: 1 } => stderr.extend_from_slice(&data),
                ChannelMsg::ExitStatus { exit_status: code } => exit_status = code,
                ChannelMsg::Eof | ChannelMsg::Close => {}
                _ => {}
            }
        }
        if exceeded {
            let _ = channel.close().await;
            return Err(SshError::ExecFailed {
                cmd: "download_file".into(),
                status: 1,
                stderr: format!("file exceeds {cap} byte limit"),
            });
        }
        if exit_status != 0 {
            return Err(SshError::ExecFailed {
                cmd: "download_file".into(),
                status: exit_status,
                stderr: String::from_utf8_lossy(&stderr).trim().to_owned(),
            });
        }
        Ok(stdout)
    }


    /// Open a byte stream to a remote Unix domain socket. Tries
    /// `direct-streamlocal@openssh.com` first; falls back to `exec socat - UNIX-CONNECT:<sock>`
    /// when `allow_socat_fallback` is enabled and streamlocal is refused.
    pub async fn open_unix_socket(
        &self,
        socket_path: &str,
    ) -> Result<(ChannelStream<Msg>, StreamTransport), SshError> {
        match self.handle.channel_open_direct_streamlocal(socket_path).await {
            Ok(channel) => {
                debug!(path = %socket_path, "opened direct-streamlocal channel");
                Ok((channel.into_stream(), StreamTransport::DirectStreamLocal))
            }
            Err(streamlocal_err) => {
                debug!(path = %socket_path, error = %streamlocal_err, "direct-streamlocal failed");
                if !self.opts.allow_socat_fallback {
                    return Err(SshError::StreamLocalFailed {
                        path: socket_path.to_owned(),
                        reason: streamlocal_err.to_string(),
                    });
                }
                let channel = self.handle.channel_open_session().await?;
                let escaped = shell_single_quote(socket_path);
                let cmd = format!(
                    concat!(
                        "sh -c 'if command -v socat >/dev/null 2>&1; then exec socat - UNIX-CONNECT:\"$1\"; ",
                        "elif command -v nc >/dev/null 2>&1; then exec nc -U \"$1\"; ",
                        "else exec python3 -c \"import os,select,socket,sys; s=socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); ",
                        "while True:\n",
                        " r,_,_=select.select([0,s],[],[])\n",
                        " if 0 in r:\n",
                        "  d=os.read(0,65536)\n",
                        "  if not d: break\n",
                        "  s.sendall(d)\n",
                        " if s in r:\n",
                        "  d=s.recv(65536)\n",
                        "  if not d: break\n",
                        "  m=memoryview(d)\n",
                        "  while m:\n",
                        "   n=os.write(1,m)\n",
                        "   m=m[n:]\" \"$1\"; fi' _ {escaped}"
                    ),
                    escaped = escaped
                );
                channel.exec(true, cmd.as_bytes()).await?;
                debug!(path = %socket_path, "opened socat/nc/python3 fallback channel");
                Ok((channel.into_stream(), StreamTransport::SocatFallback))
            }
        }
    }

    pub async fn disconnect(&self) -> Result<(), SshError> {
        self.handle
            .disconnect(russh::Disconnect::ByApplication, "", "en")
            .await?;
        Ok(())
    }
}

fn build_download_file_cmd(remote_path: &str, max_bytes: usize) -> String {
    format!(
        concat!(
            "sh -c 'case \"$1\" in \"~/\"*) p=\"$HOME/$(printf \"%s\" \"$1\" | cut -c3-)\" ;; *) p=\"$1\" ;; esac; ",
            "if [ ! -f \"$p\" ] || [ ! -r \"$p\" ]; then echo \"file not found\" >&2; exit 2; fi; ",
            "sz=$(wc -c < \"$p\" | tr -d \"[:space:]\"); ",
            "if [ \"$sz\" -gt \"$2\" ]; then echo \"file too large ($sz bytes)\" >&2; exit 3; fi; ",
            "exec cat \"$p\"' _ {} {}"
        ),
        shell_single_quote(remote_path),
        max_bytes
    )
}

fn build_resolve_session_socket_cmd(dir: &str, session: &str) -> String {
    let py = r#"import glob, hashlib, os, sqlite3, stat, sys
sock_dir, name = sys.argv[1], sys.argv[2]
direct = os.path.join(sock_dir, name)
try:
    if stat.S_ISSOCK(os.stat(direct).st_mode):
        sys.stdout.write(direct)
        sys.exit(0)
except OSError:
    pass
home = os.path.expanduser("~")
xdg = os.environ.get("XDG_CACHE_HOME") or os.path.join(home, ".cache")
cache_dirs = [
    os.path.join(xdg, "zellij", "contract_version_1"),
    os.path.join(home, "Library", "Caches", "org.Zellij-Contributors.Zellij", "contract_version_1"),
]
h = hashlib.sha256(sock_dir.encode("utf-8")).hexdigest()[:12]
seen = set()
dbs = []
for cdir in cache_dirs:
    for cand in [
        os.path.join(cdir, f"session_index-{h}.sqlite"),
        os.path.join(cdir, "session_index.sqlite"),
        *sorted(glob.glob(os.path.join(cdir, "session_index-*.sqlite"))),
    ]:
        if cand not in seen and os.path.isfile(cand):
            seen.add(cand)
            dbs.append(cand)
for db in dbs:
    try:
        conn = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
        row = conn.execute("SELECT id FROM sessions WHERE name = ? AND id IS NOT NULL", (name,)).fetchone()
        conn.close()
        if row and row[0]:
            cand_sock = os.path.join(sock_dir, row[0])
            if stat.S_ISSOCK(os.stat(cand_sock).st_mode):
                sys.stdout.write(cand_sock)
                sys.exit(0)
    except Exception:
        pass
sys.stdout.write(direct)
"#;
    // Pass the python snippet as $3 so single quotes inside `py` never break `sh -c '...'`.
    format!(
        "sh -c 'direct=\"$1/$2\"; if [ -S \"$direct\" ]; then printf \"%s\" \"$direct\"; elif command -v python3 >/dev/null 2>&1; then python3 -c \"$3\" \"$1\" \"$2\"; else printf \"%s\" \"$direct\"; fi' _ {} {} {}",
        shell_single_quote(dir),
        shell_single_quote(session),
        shell_single_quote(py),
    )
}

fn shell_single_quote(s: &str) -> String {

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

async fn try_keyboard_interactive_auth(
    handle: &mut Handle<ClientHandler>,
    user: &str,
    password: &str,
) -> bool {
    let Ok(mut resp) = handle
        .authenticate_keyboard_interactive_start(user, None)
        .await
    else {
        return false;
    };
    for _ in 0..4 {
        match resp {
            client::KeyboardInteractiveAuthResponse::Success => return true,
            client::KeyboardInteractiveAuthResponse::Failure { .. } => return false,
            client::KeyboardInteractiveAuthResponse::InfoRequest { prompts, .. } => {
                let answers = vec![password.to_owned(); prompts.len()];
                let Ok(next) = handle.authenticate_keyboard_interactive_respond(answers).await
                else {
                    return false;
                };
                resp = next;
            }
        }
    }
    false
}

pub fn parse_semver(raw: &str) -> Option<(u32, u32, u32)> {
    for token in raw.split_whitespace() {
        let cleaned = token.trim_start_matches('v');
        let mut parts = cleaned.split('.');
        let Some(major) = parts.next().and_then(|p| p.parse::<u32>().ok()) else {
            continue;
        };
        let Some(minor) = parts.next().and_then(|p| p.parse::<u32>().ok()) else {
            continue;
        };
        let patch = parts
            .next()
            .and_then(|p| p.split(['-', '+']).next())
            .and_then(|p| p.parse::<u32>().ok())
            .unwrap_or(0);
        return Some((major, minor, patch));
    }
    None
}
fn sanitize_upload_filename(raw: &str) -> String {
    let base = raw
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or("upload.bin");
    let cleaned: String = base
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') {
                c
            } else {
                '_'
            }
        })
        .collect();
    let trimmed = cleaned.trim_start_matches('.');
    if trimmed.is_empty() {
        "upload.bin".to_owned()
    } else {
        trimmed.chars().take(96).collect()
    }
}
#[cfg(unix)]
async fn try_agent_auth(handle: &mut Handle<ClientHandler>, user: &str) -> Result<bool, SshError> {
    use russh::keys::agent::client::AgentClient;
    use russh::keys::agent::AgentIdentity;
    let Ok(mut agent) = AgentClient::connect_env().await else {
        return Ok(false);
    };
    let Ok(identities) = agent.request_identities().await else {
        return Ok(false);
    };
    let rsa_hash = handle.best_supported_rsa_hash().await?.flatten();
    for identity in identities {
        let AgentIdentity::PublicKey { key, .. } = identity else {
            continue;
        };
        let hash_alg = if key.algorithm().is_rsa() {
            rsa_hash
        } else {
            None
        };
        match handle
            .authenticate_publickey_with(user, key, hash_alg, &mut agent)
            .await
        {
            Ok(AuthResult::Success) => {
                debug!(user = %user, "authenticated via ssh-agent");
                return Ok(true);
            }
            Ok(AuthResult::Failure { .. }) => continue,
            Err(e) => {
                debug!(user = %user, error = %e, "ssh-agent key failed");
                continue;
            }
        }
    }
    Ok(false)
}

#[cfg(not(unix))]
async fn try_agent_auth(_handle: &mut Handle<ClientHandler>, _user: &str) -> Result<bool, SshError> {
    Ok(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn auth_plan_skips_none_when_key_configured() {
        let mut pem_opts = ConnectOpts::new("host", "erik");
        pem_opts.key_pem = Some("PEM".into());
        assert_eq!(pem_opts.auth_plan(), vec![AuthMethod::KeyPem]);

        let mut path_opts = ConnectOpts::new("host", "erik");
        path_opts.key_path = Some(PathBuf::from("/tmp/id_ed25519"));
        assert_eq!(path_opts.auth_plan(), vec![AuthMethod::KeyPath]);
    }

    #[test]
    fn auth_plan_includes_password_and_kbi_when_set() {
        let mut opts = ConnectOpts::new("host", "erik");
        opts.password = Some("secret".into());
        assert_eq!(
            opts.auth_plan(),
            vec![AuthMethod::Password, AuthMethod::KeyboardInteractive]
        );

        opts.key_pem = Some("PEM".into());
        assert_eq!(
            opts.auth_plan(),
            vec![
                AuthMethod::KeyPem,
                AuthMethod::Password,
                AuthMethod::KeyboardInteractive
            ]
        );
    }

    #[test]
    fn parse_semver_extracts_zellij_versions() {
        assert_eq!(parse_semver("zellij 0.46.0\n"), Some((0, 46, 0)));
        assert_eq!(parse_semver("zellij 0.44.3-rc1"), Some((0, 44, 3)));
        assert_eq!(parse_semver("zellij 0.45.1"), Some((0, 45, 1)));
        assert_eq!(parse_semver("unknown"), None);
    }

    #[test]
    fn sanitize_upload_filename_strips_traversal() {
        assert_eq!(sanitize_upload_filename("../../etc/passwd"), "passwd");
        assert_eq!(sanitize_upload_filename("my photo (1).png"), "my_photo__1_.png");
        assert_eq!(sanitize_upload_filename("..."), "upload.bin");
    }

    #[cfg(unix)]
    #[test]
    fn resolve_session_socket_cmd_resolves_v046_2_sqlite_session_id() {
        use std::os::unix::net::UnixListener;
        use std::process::Command;

        let tmp = std::env::temp_dir().join(format!("zjm-sock-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        let sock_dir = tmp.join("sock/contract_version_1");
        let cache_dir = tmp.join("cache/zellij/contract_version_1");
        std::fs::create_dir_all(&sock_dir).unwrap();
        std::fs::create_dir_all(&cache_dir).unwrap();

        let sid = "0d0ab128a6bb";
        let sock_file = sock_dir.join(sid);
        let _listener = UnixListener::bind(&sock_file).unwrap();

        let db_path = cache_dir.join("session_index-deadbeef1234.sqlite");
        let init_status = Command::new("python3")
            .arg("-c")
            .arg("import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.execute('CREATE TABLE sessions (name TEXT PRIMARY KEY, id TEXT)'); c.execute('INSERT INTO sessions VALUES (?, ?)', ('qa-zj', sys.argv[2])); c.commit(); c.close()")
            .arg(&db_path)
            .arg(sid)
            .status()
            .expect("python3 available");
        assert!(init_status.success());

        let cmd = build_resolve_session_socket_cmd(sock_dir.to_str().unwrap(), "qa-zj");
        let out = Command::new("sh")
            .arg("-c")
            .arg(&cmd)
            .env("XDG_CACHE_HOME", tmp.join("cache"))
            .output()
            .expect("sh available");
        assert!(out.status.success(), "stderr={}", String::from_utf8_lossy(&out.stderr));
        assert_eq!(
            String::from_utf8_lossy(&out.stdout).trim(),
            sock_file.to_str().unwrap()
        );
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[test]
    fn download_file_cmd_expands_tilde_reads_bytes_and_enforces_cap() {
        use std::process::Command;

        let tmp = std::env::temp_dir().join(format!("zjm-dl-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();
        let file = tmp.join("pic.png");
        let payload = b"\x89PNG\r\n\x1a\nhello";
        std::fs::write(&file, payload).unwrap();

        let cmd_ok = build_download_file_cmd("~/pic.png", 1024);
        let out = Command::new("sh")
            .arg("-c")
            .arg(&cmd_ok)
            .env("HOME", &tmp)
            .output()
            .expect("sh available");
        assert!(out.status.success(), "stderr={}", String::from_utf8_lossy(&out.stderr));
        assert_eq!(out.stdout, payload);

        let cmd_big = build_download_file_cmd(file.to_str().unwrap(), 4);
        let out_big = Command::new("sh")
            .arg("-c")
            .arg(&cmd_big)
            .output()
            .expect("sh available");
        assert!(!out_big.status.success());
        assert!(String::from_utf8_lossy(&out_big.stderr).contains("too large"));

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn auth_plan_falls_back_to_none_when_no_key_or_explicit_flag() {
        let default_opts = ConnectOpts::new("host", "erik");
        assert_eq!(default_opts.auth_plan(), vec![AuthMethod::Agent, AuthMethod::None]);

        let mut ts_opts = ConnectOpts::new("host", "erik");
        ts_opts.key_pem = Some("PEM".into());
        ts_opts.try_none_auth_first = true;
        assert_eq!(
            ts_opts.auth_plan(),
            vec![AuthMethod::None, AuthMethod::KeyPem]
        );
    }
}
