# App Review Demo Container

Sandboxed SSH container with pre-seeded Zellij (`demo`) and Tmux (`ops`) walkthrough sessions for Apple App Store Review (Guideline 2.1). Tear it down after approval.

## Run on foozles-2026

```sh
docker build -t muxed-review-demo tools/review-demo
docker run -d --name muxed-review-demo \
  --restart unless-stopped \
  --pids-limit 64 --memory 256m --cpus 0.5 \
  -p 2222:2222 \
  -e DEMO_PASSWORD='<throwaway-password>' \
  muxed-review-demo
```

Open port `2222/tcp` temporarily in `ufw` (or DO firewall) during App Review, then remove the container and firewall rule once approved:

```sh
docker rm -f muxed-review-demo
```

## App Review Notes template

```text
Muxed is an SSH client for existing Zellij and Tmux terminal sessions.
A temporary sandboxed demo SSH host is available for review:

1. Tap + to add a host:
   - Label: Demo
   - Address: muxed.nilcoast.com
   - User: demo
   - Port: 2222
   - Authentication: Password -> <throwaway-password>
2. Tap Save, then tap Demo to list live sessions (`demo` for Zellij, `ops` for Tmux).
3. Tap `demo` to attach and follow the walkthrough printed in the terminal
   (type commands, tap the Tabs icon on the keyboard bar for the vertical tab/pane
   switcher, swipe the title bar to switch tabs, tap the pencil icon for $EDITOR,
   tap `~/walkthrough/sample.png` to preview an image via QuickLook).
```
