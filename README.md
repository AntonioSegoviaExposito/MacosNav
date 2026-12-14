# MacosNav

MCP server for native macOS (Apple Silicon) human-like GUI automation using Apple Vision OCR, `AXUIElement`, CoreGraphics, CoreAudio, and IOKit — with a fail-closed glowing border HUD and `Esc × 2` emergency stop.

No DOM injection or Playwright required: the agent interacts with any macOS app using real Bézier cursor motion, layout-independent typing (including CJK/emoji via clipboard-preserving paste), and full-resolution OCR + Accessibility detection.

## Architecture

- **JS MCP bridge (`src/server.js`, `src/binaries.js`):** Official `@modelcontextprotocol/sdk` + `zod` stdio server. On startup it checks GitHub Releases for the latest Apple Silicon (`arm64`) binary bundle, verifies its **SHA-256** checksum, and caches it under `<os temp dir>/macos-nav/<tag>/`.
- **Native Swift binaries (`native/`):**
  - `macos-nav`: Vision OCR, `AXUIElement` icon detection & window placement, CoreGraphics input, CoreAudio active audio-app detection, media keys, and system state.
  - `macos-nav-hud`: Pure inward-feathered glowing screen border (uniform single color per phase), crisp white `AI · THINKING` status pill with animated dots, click-through & excluded from screenshots, and global `Esc × 2` kill switch.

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

### Optional environment variables

| Variable | Default | Meaning |
|----------|---------|---------|
| `MACOS_NAV_BIN_DIR` | _(unset)_ | Local directory containing `macos-nav` and `macos-nav-hud` (skips GitHub Release download for local development) |
| `MACOS_NAV_REPO` | `AntonioSegoviaExposito/MacosNav` | Override GitHub `owner/repo` for binary releases |
| `GITHUB_TOKEN` | _(unset)_ | Optional token to raise GitHub API rate limits |

### macOS permissions

Grant your terminal/host app:
- **Screen Recording** (for `macos_shot` / Vision OCR)
- **Accessibility** (for `AXUIElement`, cursor/keyboard input, and `Esc × 2` emergency stop)

## Tools

| Tool | Does |
|------|------|
| `macos_shot` | Full-resolution Vision OCR + AX icon capture with optional compact preview (`max_width` default `860`, `include_image: false` for 0-byte text-only checks) and multi-display support (`display: "auto"` prefers external monitor) |
| `macos_click` | Human-like Bézier cursor move + click by OCR/AX element `id`, `text` query, or `(x, y)` coordinates (auto-focuses target app) |
| `macos_type` | Layout-independent typing with human cadence; auto-uses clipboard-preserving paste for CJK/emoji or `direct: true` |
| `macos_key` | Press keys or shortcuts (`cmd+t`, `cmd+l`, `enter`, `esc`, `tab`, …) |
| `macos_scroll` | Smooth human-like scroll (`dy < 0` down, `dy > 0` up) |
| `macos_open` | Focus browser, move window to external display in `auto` mode if connected, open URL in new or current tab |
| `macos_find` | Search detected OCR/AX elements, optionally scrolling and clicking the first match |
| `macos_hud_start` / `macos_hud_say` / `macos_hud_stop` | Control the glowing border HUD (`Esc × 2` aborts immediately) |
| `macos_sys_status` | Live macOS status: battery, Wi-Fi, audio devices + active audio-playing apps, connected displays, brightness, dark mode, permissions, thermal, disk, memory |
| `macos_sys_set` | Change volume, mute, media (`play_pause`/`next`/`previous`), brightness, Wi-Fi, dark mode, clipboard, notifications, or display sleep |

## Cache

Downloaded release binaries live under `<os temp dir>/macos-nav/`:
- `latest.json`: last checked release tag and timestamp (re-checked hourly).
- `<tag>/macos-nav` and `<tag>/macos-nav-hud`: SHA-256 verified executables.
- Falls back to the latest cached version if offline.
