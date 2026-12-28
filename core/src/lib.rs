#[allow(clippy::all)]
pub mod proto {
    include!(concat!(env!("OUT_DIR"), "/client_server_contract.rs"));
}
pub mod actions;
pub mod agents;
pub mod discovery;
pub mod drive;
pub mod ipc;
pub mod predict;
pub mod resilience;
pub mod ssh;
pub mod term;
pub mod tmux;
pub mod watch;
pub mod wire;
