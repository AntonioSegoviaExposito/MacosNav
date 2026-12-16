# MacosNav

MCP server that lets an agent browse the web in your real macOS browser, control any desktop app, and adjust Mac settings using human-like cursor and keyboard input. Useful when headless browsers or CLI tools cannot reach your signed-in sessions, native macOS apps, or System Settings.

While active, a glowing border and status pill appear on the external display (when connected) so your MacBook screen stays clear, and you can abort any action instantly by pressing `Esc × 2`.

Your harness supplies the model. MacosNav uses macOS Accessibility (AX), ScreenCaptureKit and Apple Vision. It needs no model server or inference API key.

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

## Fast workflow

Use `macos_run` with `{"app":"Safari","steps":[]}` to list named controls in the focused window. Pass its returned `wid` as `window_id` on the next call. If the labels are already known, send the steps directly. For example, a form with these exact labels can be filled in one tool call.

```json
{
  "app": "Safari",
  "steps": [
    {"action": "fill", "label": "Name", "text": "Ada"},
    {"action": "fill", "label": "City", "text": "Madrid"},
    {"action": "wait_for", "label": "Preview", "timeout_ms": 1500},
    {"action": "press", "label": "Preview"}
  ]
}
```

- Up to 12 steps per call. `key` accepts a `combo` such as `tab`. `scroll` accepts `dy` and optional global `x` and `y`. Waits are limited to 5 seconds each and 15 seconds in total.
- `fill` replaces and reads back a writable AX field. Secure fields are excluded. `press` invokes an AX control. Neither action moves the pointer. Labels must match uniquely, ignoring case. A changed window or a failed step interrupts the batch. Inspect before retrying because prior changes remain.
- For missing AX labels use `macos_shot` or `macos_find`. Both accept `fast_ocr: true`. A text-only shot skips JPEG generation. Adding `ocr: false` skips pixel capture as well. Shot IDs belong to one MCP session and are invalidated by input. Close the HUD with `macos_hud_stop` after the task.

See the [design review and benchmark notes in Spanish](docs/fluidez.md).

## Tools

| Tool | Does |
|------|------|
| `macos_run` | Inspect a focused window or run a bounded sequence of form, button, keyboard, wait and scroll steps, returning the resulting AX controls |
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

## Run this checkout

Install dependencies with `pnpm install --frozen-lockfile` and build with `make build` using the Xcode command line tools. To use unreleased changes, point the MCP client at this checkout. Replace the path below with the absolute repository directory. The silent flag keeps build commands off the MCP stream.

```json
{
  "mcpServers": {
    "macos-nav": {
      "command": "/usr/bin/make",
      "args": ["-s", "-C", "/path/to/MacosNav", "run"]
    }
  }
}
```

`make test` runs Swift checks and MCP integration tests without desktop input. `make benchmark` runs the synthetic OCR and preview benchmark.

## Requirements & Cache

- **Apple Silicon (`arm64`), macOS 14 or later**, and Node.js 20.3 or later.
- On first run, the Apple Silicon binaries are downloaded from GitHub Releases into `<os temp dir>/macos-nav/` and kept up to date automatically. Deleting that folder only triggers a fresh download on next use.
