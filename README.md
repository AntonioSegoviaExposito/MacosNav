# MacosNav

MCP server that lets an agent browse the web in your real macOS browser, control any desktop app, and adjust Mac settings using human-like cursor and keyboard input. Useful when headless browsers or CLI tools cannot reach your signed-in sessions, native macOS apps, or System Settings.

While active, a glowing border and status pill appear on the external display (when connected) so your MacBook screen stays clear, and you can abort any action instantly by pressing `Esc × 2`.

## Configuration

opencode (`~/.config/opencode/opencode.json`):

```json
{
  "mcp": {
    "macos-nav": {
      "type": "local",
      "command": ["pnpm", "dlx", "github:AntonioSegoviaExposito/MacosNav"],
      "enabled": true
    }
  }
}
```

Clients using the `mcpServers` format (omp, Claude Desktop, Cursor, …):

```json
{
  "mcpServers": {
    "macos-nav": {
      "type": "stdio",
      "command": "pnpm",
      "args": ["dlx", "github:AntonioSegoviaExposito/MacosNav"]
    }
  }
}
```

### Permissions (macOS)

On first use, grant your terminal or host app:
- **Screen Recording** — so the agent can read what is on screen.
- **Accessibility** — so the agent can move the cursor, type, and listen for `Esc × 2`.

### Optional environment variables

| Variable | Default | Meaning |
|----------|---------|---------|
| `MACOS_NAV_BIN_DIR` | _(unset)_ | Use a local directory containing `macos-nav` and `macos-nav-hud` instead of downloading releases |
| `GITHUB_TOKEN` | _(unset)_ | Optional token if you hit GitHub API rate limits |

## Tools

| Tool | Does |
|------|------|
| `macos_open` | Open a URL in your real browser (moves the window to your external monitor in `auto` mode if connected) |
| `macos_shot` | Capture a window or screen and list clickable text/buttons with coordinates (`include_image: false` skips the image when text is enough) |
| `macos_click` | Click by detected element `id`, text match, or `(x, y)` coordinates |
| `macos_type` | Type text naturally (supports Japanese/CJK/emoji and Spanish keyboard layouts) |
| `macos_key` | Press keys or shortcuts (`cmd+t`, `cmd+l`, `enter`, `esc`, `tab`, …) |
| `macos_scroll` | Smoothly scroll up or down |
| `macos_find` | Find an element on screen, optionally scrolling until it appears and clicking it |
| `macos_sys_status` | Read battery, Wi-Fi, audio devices & active audio apps, connected displays, brightness, dark mode, disk, memory, and permissions |
| `macos_sys_set` | Change volume, mute, media playback (`play_pause`/`next`/`previous`), brightness, Wi-Fi, dark mode, clipboard, notifications, or sleep display |
| `macos_hud_start` / `macos_hud_say` / `macos_hud_stop` | Show, update, or dismiss the status overlay |

## Requirements & Cache

- **Apple Silicon macOS (`arm64`)** only.
- On first run, the Apple Silicon binaries are downloaded from GitHub Releases into `<os temp dir>/macos-nav/` and kept up to date automatically. Deleting that folder only triggers a fresh download on next use.
