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

### Local binary override

| Variable | Default | Meaning |
|----------|---------|---------|
| `MACOS_NAV_BIN_DIR` | _(unset)_ | Use a local directory containing `macos-nav` and `macos-nav-hud` instead of downloading releases |

## Reading a page across multiple screens

Use `macos_open` with just the URL, for example `{"url":"https://example.org/"}`. MacosNav resolves the current macOS default browser on each call. The agent cannot override that choice with an app name. The browser manages profiles, cookies and signed-in sessions. If you have multiple profiles, the browser decides which one receives the link.

The response identifies the focused window. Page loading may still be in progress. With `same_tab: true`, the default browser must already have focus and expose a verifiable toolbar field through Accessibility. If no default browser is available, navigation stops.

For web tasks use `app: "default_browser"` with `macos_review`, `macos_run`, `macos_shot` and `macos_find`. For other desktop tasks use the app's name. Pass the returned `wid` as `window_id` to pin a review or workflow to a specific window. This example reads up to seven views starting at the current position.

```json
{"app": "default_browser", "direction": "down", "max_scrolls": 6}
```

The report groups OCR rows by view, merges overlapping text, lists possible navigation controls and explains where reading stopped. A limit or an unchanged viewport does not establish that everything has been read. Continue from the last position, use `direction: "up"` to read earlier material, or supply global logical `x` and `y` for a nested pane. Each call allows up to 15 scrolls and a text budget of 2,000–32,000 characters (default 12,000). The tool leaves the scroll position at the last view. It never follows links or presses controls. Open relevant details separately and review them before drawing conclusions.

## Fast workflow

Use `macos_run` with `{"app":"default_browser","steps":[]}` to list named controls in the focused window. Pass its returned `wid` as `window_id` on the next call. If the labels are already known, send the steps directly. For example, a form with these exact labels can be filled in one tool call.

```json
{
  "app": "default_browser",
  "finish": true,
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
- For a known focused field without a label, use `{"action":"fill_focused","text":"Madrid"}`. After Tab, a focused fill checks that focus moved. If focus becomes ambiguous, inspect again.
- After a press, if the next named target is missing, the workflow briefly checks the same window again within its 700 ms scan budget. An ambiguous match or incomplete tree stops the action. For longer transitions use `wait_for`.
- When a batch ends in a press, it returns updated AX controls and up to three short snippets of visible static text. Window-targeted clicks and click-enabled finds also include a bounded update when the same window still has focus. This is a snapshot. Verify the expected outcome before reporting success.
- For missing AX labels use `macos_shot` or `macos_find`. Both accept `fast_ocr: true`. **Shots now return text by default.** Pass `include_image: true` for color, layout or visual details. Text is capped by `max_chars` (default 6,000, range 512–32,000). With images off, `ocr: false` skips pixel capture as well.
- Choose exactly one click target. Shot IDs expire after input. A text query containing numbers must match the entire label to trigger a click. Search results can still include partial matches.
- Set `finish: true` on the final `macos_run`, `macos_review`, `macos_find` or `macos_click` to close the HUD on success and discard queued input and session targets. Otherwise call `macos_hud_stop` when done or blocked.

## Tools

| Tool | Does |
|------|------|
| `macos_review` | Read across multiple views with Vision OCR, coverage limits and a list of unopened navigation candidates |
| `macos_run` | Inspect a focused window or run a bounded sequence of form, button, keyboard, wait and scroll steps, returning the resulting AX controls |
| `macos_open` | Open a URL in the macOS default browser (moves the window to your external monitor in `auto` mode if connected) |
| `macos_shot` | Capture a window or screen and list clickable text/buttons with coordinates (`include_image: true` adds a JPEG) |
| `macos_click` | Click by detected element `id`, text match, or `(x, y)` coordinates |
| `macos_type` | Type text naturally. A standalone HTTP(S) URL requires `url_as_text: true` for intentional field entry |
| `macos_key` | Press keys or shortcuts (`cmd+t`, `cmd+l`, `enter`, `esc`, `tab`, …) |
| `macos_scroll` | Smoothly scroll up or down |
| `macos_find` | Find an element in the last target, optionally scrolling up or down and clicking a unique match |
| `macos_sys_status` | Read battery, Wi-Fi, audio devices & active audio apps, connected displays, brightness, dark mode, disk, memory, default browser and permissions |
| `macos_sys_set` | Change volume, mute, media playback (`play_pause`/`next`/`previous`), brightness, Wi-Fi, dark mode, clipboard, notifications, or sleep display |
| `macos_hud_start` / `macos_hud_say` / `macos_hud_stop` | Show, update, or dismiss the status overlay |

All 14 tools declare MCP annotations. Only `macos_sys_status` is marked read-only. A targeted `macos_shot` can bring an app to the foreground. Clients should treat these hints as guidance and apply their own permission checks.

`macos_sys_status` returns both JSON text and `structuredContent`. Successful calls to `macos_open` and `macos_run` keep their text responses and expose `structuredContent.window_id` when Swift records a window. Pass this ID to the next call to keep it on the same window. The unused `direct` argument on `macos_open` is no longer advertised. Older clients can still send it.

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
- The first native call downloads the matching release for this package version, checks SHA-256 and caches the pair in `<os temp dir>/macos-nav/v<version>/`. No GitHub API key is needed.

## License and security

MacosNav is available under the [MIT License](LICENSE). See [SECURITY.md](SECURITY.md) to report a vulnerability privately.
