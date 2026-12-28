//! Closed allowlist of pane/tab control actions mapped directly onto prost `Action` messages
//! (no `zellij-utils` dependency) and sent over a CLI-style streamlocal channel (`is_cli_client: true`)
//! without attaching or affecting session geometry.

use thiserror::Error;

use crate::proto::action::ActionType;
use crate::proto::client_to_server_msg::Message as C2S;
use crate::proto::pane_id::PaneType;
use crate::proto::server_to_client_msg::Message as S2C;
use crate::proto::{
    Action, ActionMsg, ClientToServerMsg, CloseTerminalPaneAction, Direction,
    FocusTerminalPaneWithIdAction, GoToTabAction, HalfPageScrollDownByPaneIdAction,
    HalfPageScrollUpByPaneIdAction, MoveFocusAction, NewPaneAction, NewTabAction,
    PageScrollDownByPaneIdAction, PageScrollUpByPaneIdAction, PaneId, RenameTerminalPaneAction,
    ScrollDownByPaneIdAction, ScrollToBottomByPaneIdAction, ScrollToTopByPaneIdAction,
    ScrollUpByPaneIdAction, WriteCharsToPaneIdAction,
};
use crate::ssh::{SshClient, SshError};
use crate::wire::{self, WireError};

#[derive(Debug, Error)]
pub enum ActionError {
    #[error("ssh error: {0}")]
    Ssh(#[from] SshError),
    #[error("wire error: {0}")]
    Wire(#[from] WireError),
    #[error("zellij rejected action: {0}")]
    Server(String),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NavDir {
    Left,
    Right,
    Up,
    Down,
}

impl From<NavDir> for Direction {
    fn from(dir: NavDir) -> Self {
        match dir {
            NavDir::Left => Direction::Left,
            NavDir::Right => Direction::Right,
            NavDir::Up => Direction::Up,
            NavDir::Down => Direction::Down,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PaneAction {
    ScrollUp,
    ScrollDown,
    PageUp,
    PageDown,
    HalfPageUp,
    HalfPageDown,
    ScrollTop,
    ScrollBottom,
    Focus,
    Close,
    Rename(String),
    WriteChars(String),
    MoveFocus(NavDir),
    GoToTab(u32),
    NewPane {
        name: Option<String>,
        direction: Option<NavDir>,
    },
    NewTab {
        name: Option<String>,
    },
}

fn terminal_pane_id(pane_id: u32) -> PaneId {
    PaneId {
        pane_type: Some(PaneType::Terminal(pane_id)),
    }
}

pub fn to_action_msg(pane_id: u32, action: &PaneAction) -> ClientToServerMsg {
    let id = Some(terminal_pane_id(pane_id));
    let action_type = match action {
        PaneAction::ScrollUp => ActionType::ScrollUpByPaneId(ScrollUpByPaneIdAction { pane_id: id }),
        PaneAction::ScrollDown => {
            ActionType::ScrollDownByPaneId(ScrollDownByPaneIdAction { pane_id: id })
        }
        PaneAction::PageUp => {
            ActionType::PageScrollUpByPaneId(PageScrollUpByPaneIdAction { pane_id: id })
        }
        PaneAction::PageDown => {
            ActionType::PageScrollDownByPaneId(PageScrollDownByPaneIdAction { pane_id: id })
        }
        PaneAction::HalfPageUp => {
            ActionType::HalfPageScrollUpByPaneId(HalfPageScrollUpByPaneIdAction { pane_id: id })
        }
        PaneAction::HalfPageDown => {
            ActionType::HalfPageScrollDownByPaneId(HalfPageScrollDownByPaneIdAction { pane_id: id })
        }
        PaneAction::ScrollTop => {
            ActionType::ScrollToTopByPaneId(ScrollToTopByPaneIdAction { pane_id: id })
        }
        PaneAction::ScrollBottom => {
            ActionType::ScrollToBottomByPaneId(ScrollToBottomByPaneIdAction { pane_id: id })
        }
        PaneAction::Focus => ActionType::FocusTerminalPaneWithId(FocusTerminalPaneWithIdAction {
            pane_id,
            should_float_if_hidden: false,
            should_be_in_place_if_hidden: false,
        }),
        PaneAction::Close => ActionType::CloseTerminalPane(CloseTerminalPaneAction { pane_id }),
        PaneAction::Rename(name) => ActionType::RenameTerminalPane(RenameTerminalPaneAction {
            pane_id,
            name: name.as_bytes().iter().map(|&b| u32::from(b)).collect(),
        }),
        PaneAction::WriteChars(chars) => ActionType::WriteCharsToPaneId(WriteCharsToPaneIdAction {
            pane_id: id,
            chars: chars.clone(),
        }),
        PaneAction::MoveFocus(dir) => ActionType::MoveFocus(MoveFocusAction {
            direction: Direction::from(*dir) as i32,
        }),
        PaneAction::GoToTab(index) => ActionType::GoToTab(GoToTabAction { index: *index }),
        PaneAction::NewPane { name, direction } => ActionType::NewPane(NewPaneAction {
            direction: direction.map(|d| Direction::from(d) as i32),
            pane_name: name.clone(),
            start_suppressed: false,
            near_current_pane: false,
        }),
        PaneAction::NewTab { name } => ActionType::NewTab(NewTabAction {
            tiled_layout: None,
            floating_layouts: Vec::new(),
            swap_tiled_layouts: Vec::new(),
            swap_floating_layouts: Vec::new(),
            tab_name: name.clone(),
            should_change_focus_to_new_tab: true,
            cwd: None,
            initial_panes: Vec::new(),
            first_pane_unblock_condition: None,
        }),
    };

    ClientToServerMsg {
        message: Some(C2S::Action(ActionMsg {
            action: Some(Action {
                action_type: Some(action_type),
            }),
            terminal_id: None,
            client_id: None,
            is_cli_client: true,
        })),
    }
}

/// Send a single CLI-style action to `session` over streamlocal and wait for `UnblockInputThread`.
pub async fn send_action(
    ssh: &SshClient,
    sock_dir: Option<&str>,
    session: &str,
    pane_id: u32,
    action: &PaneAction,
) -> Result<(), ActionError> {
    let dir = ssh.resolve_socket_dir(sock_dir).await?;
    let sock_path = format!("{dir}/{session}");
    let (mut stream, _) = ssh.open_unix_socket(&sock_path).await?;
    let msg = to_action_msg(pane_id, action);
    wire::write_msg(&mut stream, &msg).await?;
    while let Some(reply) = wire::read_msg(&mut stream).await? {
        match reply.message {
            Some(S2C::UnblockInputThread(_)) => break,
            Some(S2C::LogError(err)) => return Err(ActionError::Server(err.lines.join("\n"))),
            Some(S2C::Exit(_)) => break,
            _ => {}
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pane_actions_encode_expected_variants() {
        let msg = to_action_msg(17, &PaneAction::ScrollUp);
        let Some(C2S::Action(ActionMsg {
            action: Some(Action {
                action_type: Some(ActionType::ScrollUpByPaneId(a)),
            }),
            is_cli_client: true,
            ..
        })) = msg.message
        else {
            panic!("expected ScrollUpByPaneId action");
        };
        assert_eq!(a.pane_id, Some(terminal_pane_id(17)));

        let msg = to_action_msg(9, &PaneAction::WriteChars("ls\n".into()));
        let Some(C2S::Action(ActionMsg {
            action: Some(Action {
                action_type: Some(ActionType::WriteCharsToPaneId(w)),
            }),
            ..
        })) = msg.message
        else {
            panic!("expected WriteCharsToPaneId action");
        };
        assert_eq!(w.pane_id, Some(terminal_pane_id(9)));
        assert_eq!(w.chars, "ls\n");

        let msg = to_action_msg(4, &PaneAction::Rename("agent".into()));
        let Some(C2S::Action(ActionMsg {
            action: Some(Action {
                action_type: Some(ActionType::RenameTerminalPane(r)),
            }),
            ..
        })) = msg.message
        else {
            panic!("expected RenameTerminalPane action");
        };
        assert_eq!(r.pane_id, 4);
        assert_eq!(r.name, vec![97, 103, 101, 110, 116]);
    }
}
