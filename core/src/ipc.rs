use crate::proto::action::ActionType;
use crate::proto::client_to_server_msg::Message as C2S;
use crate::proto::pane_id::PaneType;
use crate::proto::server_to_client_msg::Message as S2C;
use crate::proto::{
    Action, ActionMsg, AttachClientMsg, BareKey, CliAssets, ClientToServerMsg, KeyModifier, KeyMsg,
    KeyWithModifier, PaneId, PaneReference, ServerToClientMsg, SetMobileRenderPreferencesMsg, Size,
    SubscribeToPaneRendersMsg, TerminalResizeMsg,
};
pub fn subscribe_to_pane_renders(
    terminal_pane_ids: &[u32],
    ansi: bool,
    scrollback: Option<u32>,
) -> ClientToServerMsg {
    let pane_ids = terminal_pane_ids
        .iter()
        .map(|&id| PaneId {
            pane_type: Some(PaneType::Terminal(id)),
        })
        .collect();
    ClientToServerMsg {
        message: Some(C2S::SubscribeToPaneRenders(SubscribeToPaneRendersMsg {
            pane_ids,
            scrollback,
            ansi,
        })),
    }
}

/// Build an `AttachClient` message.
/// `tab_position_to_focus` is 0-based (matching `list-tabs --json`); Zellij's `go_to_tab`
/// subtracts 1, so we convert `pos -> pos + 1` on the wire.
pub fn attach_client(
    cols: u32,
    rows: u32,
    tab_position_to_focus: Option<u32>,
    pane_to_focus: Option<(u32, bool)>,
    is_web_client: bool,
) -> ClientToServerMsg {
    let cli_assets = CliAssets {
        config_file_path: None,
        config_dir: None,
        should_ignore_config: true,
        configuration_options: None,
        layout: None,
        terminal_window_size: Some(Size { cols, rows }),
        data_dir: None,
        is_debug: false,
        max_panes: None,
        force_run_layout_commands: false,
        cwd: None,
        host_terminal_env: Default::default(),
        initial_panes: Vec::new(),
    };
    ClientToServerMsg {
        message: Some(C2S::AttachClient(AttachClientMsg {
            cli_assets: Some(cli_assets),
            tab_position_to_focus: tab_position_to_focus.map(|pos| pos.saturating_add(1)),
            pane_to_focus: pane_to_focus.map(|(pane_id, is_plugin)| PaneReference {
                pane_id,
                is_plugin,
            }),
            is_web_client,
        })),
    }
}

/// Build an in-band `ActionMsg` targeting the currently attached client (`is_cli_client: false`).
pub fn attached_action(action_type: ActionType) -> ClientToServerMsg {
    ClientToServerMsg {
        message: Some(C2S::Action(ActionMsg {
            action: Some(Action {
                action_type: Some(action_type),
            }),
            terminal_id: None,
            client_id: None,
            is_cli_client: false,
        })),
    }
}

pub fn terminal_resize(cols: u32, rows: u32) -> ClientToServerMsg {
    ClientToServerMsg {
        message: Some(C2S::TerminalResize(TerminalResizeMsg {
            new_size: Some(Size { cols, rows }),
        })),
    }
}

pub fn set_mobile_render_preferences(single_pane: bool, fit: bool) -> ClientToServerMsg {
    ClientToServerMsg {
        message: Some(C2S::SetMobileRenderPreferences(
            SetMobileRenderPreferencesMsg { single_pane, fit },
        )),
    }
}

pub fn key_char(ch: char, modifiers: &[KeyModifier]) -> ClientToServerMsg {
    let mut s = [0u8; 4];
    let encoded = ch.encode_utf8(&mut s);
    let vt_bytes = crate::tmux::encode_char_vt(ch, modifiers);
    let raw_bytes = vt_bytes.iter().map(|&b| u32::from(b)).collect();
    ClientToServerMsg {
        message: Some(C2S::Key(KeyMsg {
            key: Some(KeyWithModifier {
                bare_key: BareKey::Char as i32,
                key_modifiers: modifiers.iter().map(|&m| m as i32).collect(),
                character: Some(encoded.to_owned()),
            }),
            raw_bytes,
            is_kitty_keyboard_protocol: false,
        })),
    }
}

pub fn key_bare(bare_key: BareKey, modifiers: &[KeyModifier], raw_bytes: &[u8]) -> ClientToServerMsg {
    let vt_bytes = crate::tmux::encode_bare_key_vt(bare_key, modifiers, raw_bytes);
    ClientToServerMsg {
        message: Some(C2S::Key(KeyMsg {
            key: Some(KeyWithModifier {
                bare_key: bare_key as i32,
                key_modifiers: modifiers.iter().map(|&m| m as i32).collect(),
                character: None,
            }),
            raw_bytes: vt_bytes.iter().map(|&b| u32::from(b)).collect(),
            is_kitty_keyboard_protocol: false,
        })),
    }
}
pub fn describe_server_msg(msg: &ServerToClientMsg) -> String {
    match &msg.message {
        Some(S2C::Render(r)) => format!("Render({} bytes)", r.content.len()),
        Some(S2C::PaneRenderUpdate(u)) => format!(
            "PaneRenderUpdate(pane={:?}, rows={}, scrollback={}, initial={}, cursor={:?})",
            u.pane_id,
            u.viewport.len(),
            u.scrollback.len(),
            u.is_initial,
            u.cursor.as_ref().map(|c| (c.x, c.y)),
        ),
        Some(S2C::MobileState(s)) => format!(
            "MobileState(session={}, desktop={}, prefs={:?}, tabs={}, panes={})",
            s.session_name,
            s.desktop_client_connected,
            s.render_prefs
                .as_ref()
                .map(|p| (p.single_pane, p.fit, p.active_pane_is_fullscreen)),
            s.tabs.len(),
            s.panes.len(),
        ),
        Some(S2C::Connected(_)) => "Connected".into(),
        Some(S2C::UnblockInputThread(_)) => "UnblockInputThread".into(),
        Some(S2C::Exit(e)) => format!("Exit(reason={:?})", e.exit_reason),
        Some(S2C::Log(l)) => format!("Log({} lines)", l.lines.len()),
        Some(S2C::LogError(l)) => format!("LogError({:?})", l.lines),
        Some(S2C::SubscribedPaneClosed(p)) => format!("SubscribedPaneClosed({:?})", p.pane_id),
        Some(other) => format!("{other:?}"),
        None => "Empty".into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::proto::FocusTerminalPaneWithIdAction;

    #[test]
    fn attach_client_converts_zero_based_tab_position_to_one_based() {
        let msg = attach_client(60, 24, Some(1), Some((7, false)), false);
        let Some(C2S::AttachClient(attach)) = msg.message else {
            panic!("expected AttachClient");
        };
        assert_eq!(attach.tab_position_to_focus, Some(2));
        assert_eq!(
            attach.pane_to_focus,
            Some(PaneReference {
                pane_id: 7,
                is_plugin: false
            })
        );
    }

    #[test]
    fn attached_action_sets_is_cli_client_false() {
        let msg = attached_action(ActionType::FocusTerminalPaneWithId(
            FocusTerminalPaneWithIdAction {
                pane_id: 42,
                should_float_if_hidden: false,
                should_be_in_place_if_hidden: false,
            },
        ));
        let Some(C2S::Action(action)) = msg.message else {
            panic!("expected Action");
        };
        assert!(!action.is_cli_client);
    }

    #[test]
    fn key_char_encodes_ctrl_and_alt_raw_bytes_for_nested_passthrough() {
        let ctrl_c = key_char('c', &[KeyModifier::Ctrl]);
        let Some(C2S::Key(k)) = ctrl_c.message else {
            panic!("expected Key");
        };
        assert_eq!(k.raw_bytes, vec![0x03]);

        let alt_l = key_char('l', &[KeyModifier::Alt]);
        let Some(C2S::Key(k2)) = alt_l.message else {
            panic!("expected Key");
        };
        assert_eq!(k2.raw_bytes, vec![0x1b, b'l' as u32]);
    }
}
