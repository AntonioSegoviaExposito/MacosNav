#!/usr/bin/env node
import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { readFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { z } from 'zod';
import { ensureBinaries, runBin } from './binaries.js';

const server = new McpServer(
  { name: 'macos-nav', version: '1.0.0' },
  {
    instructions:
      'Use MacosNav to browse the real desktop browser, operate any macOS app, or configure Mac settings that require GUI interaction or native system controls (especially when API/CLI/headless tools cannot reach the user session or UI). ' +
      'Keep the workflow cohesive: once you start a GUI or web task with MacosNav, complete the entire interaction through macos_* tools instead of mixing AppleScript, bash UI hacks, or another browser automation method. ' +
      'Quick settings & media (volume, mute, play/pause/next, brightness, Wi-Fi, dark mode, clipboard, active audio apps, displays): use macos_sys_status and macos_sys_set directly without clicking UI. ' +
      'GUI & web flow: open URLs in the real browser with macos_open, inspect the screen with macos_shot (use include_image=false when OCR/AX text is enough; defaults to the external display when connected), act with macos_click / macos_type / macos_key / macos_scroll / macos_find, and ALWAYS call macos_hud_stop when finished or on failure.',
  },
);

async function requireHUDRunning(hudBin, display) {
  const st = await runBin(hudBin, ['status']);
  if (st.out.startsWith('ALIVE|')) return null;
  if (st.out === 'ABORT') {
    return 'BLOCKED: Emergency stop (Esc x2) was triggered by the user. Call macos_hud_stop or ask the user before resuming.';
  }
  const startArgs = ['start', '--bg'];
  if (display) startArgs.push('--display', display);
  const started = await runBin(hudBin, startArgs);
  if (!started.ok) {
    return `BLOCKED: Failed to start glowing border HUD (${started.out}). GUI actions are forbidden without the visible border.`;
  }
  const verify = await runBin(hudBin, ['status']);
  if (!verify.out.startsWith('ALIVE|')) {
    return `BLOCKED: HUD border is not confirmed visible (${verify.out}). Refusing GUI action.`;
  }
  return null;
}

function textRes(text, isError = false) {
  return { content: [{ type: 'text', text }], ...(isError ? { isError: true } : {}) };
}

function register(name, config, fn, { gui = false } = {}) {
  server.registerTool(name, config, async (args) => {
    try {
      const bins = await ensureBinaries();
      if (gui) {
        const err = await requireHUDRunning(bins.hud, args?.display);
        if (err) return textRes(err, true);
      }
      return await fn(args || {}, bins);
    } catch (e) {
      return textRes(`ERR ${e.message}`, true);
    }
  });
}

const displaySchema = z
  .string()
  .optional()
  .describe("Target display: 'auto' (external if connected, else built-in), 'external', 'builtin', or 1-based index '1'/'2'");

register(
  'macos_hud_start',
  {
    title: 'Start MacosNav HUD',
    description: 'Start the glowing screen-border HUD overlay and bottom-right status pill (supports Esc x2 emergency stop).',
    inputSchema: {
      timeout: z.number().int().min(3).max(300).optional().describe('Idle auto-close timeout in seconds (default 18)'),
      display: displaySchema,
    },
  },
  async ({ timeout, display }, bins) => {
    const a = ['start', '--bg'];
    if (timeout !== undefined) a.push('--timeout', String(timeout));
    if (display) a.push('--display', display);
    const r = await runBin(bins.hud, a);
    return textRes(r.out || 'HUD started', !r.ok);
  },
);

register(
  'macos_hud_say',
  {
    title: 'Update MacosNav HUD status',
    description: 'Update the live status pill message and border color on the HUD.',
    inputSchema: {
      message: z.string().min(1).describe('Status message to show in the bottom-right pill'),
      phase: z.enum(['thinking', 'vision', 'action', 'typing', 'idle']).optional().describe('Visual theme phase'),
    },
  },
  async ({ message, phase }, bins) => {
    const a = ['say', message];
    if (phase) a.push('--phase', phase);
    const r = await runBin(bins.hud, a);
    return textRes(r.out || 'OK', !r.ok);
  },
);

register(
  'macos_hud_stop',
  {
    title: 'Stop MacosNav HUD',
    description:
      'Close the HUD overlay and return visual control to the user. ALWAYS call this as soon as the automation task finishes, fails, or before replying to the user.',
    inputSchema: {},
  },
  async (_args, bins) => {
    const r = await runBin(bins.hud, ['stop']);
    return textRes(r.out || 'Stopped', !r.ok);
  },
);

register(
  'macos_shot',
  {
    title: 'Capture screenshot with OCR & AX',
    description:
      'Capture an optimized screenshot of an app window (or full screen) with full-resolution Vision OCR + AX icon detection and logical coordinate grid. ' +
      'Returns the element list and (by default) a compact preview image. Pass include_image=false when only OCR/AX text is needed. ' +
      'Automatically shows the HUD; remember to call macos_hud_stop when done.',
    inputSchema: {
      app: z.string().optional().describe('Target app name, e.g. Zen, Firefox, Safari (omit for full screen)'),
      display: displaySchema,
      grid: z.boolean().optional().describe('Overlay logical 100px coordinate grid (default true)'),
      ocr: z.boolean().optional().describe('Run Apple Vision OCR at full Retina resolution (default true)'),
      ax: z.boolean().optional().describe('Include AX icon-only controls (default true)'),
      include_image: z
        .boolean()
        .optional()
        .describe('Attach preview image inline (default true; set false for text-only OCR/AX checks with 0 image bytes)'),
      max_width: z.number().int().min(320).max(2400).optional().describe('Max preview image width in pixels (default 860; OCR still runs at full resolution)'),
      quality: z.number().min(0.1).max(1.0).optional().describe('JPEG quality 0.1-1.0 (default 0.72)'),
    },
  },
  async ({ app, display, grid, ocr, ax, include_image = true, max_width = 860, quality = 0.72 }, bins) => {
    const shotPath = path.join(os.tmpdir(), 'macos_nav_mcp_shot.jpg');
    const a = ['shot', shotPath];
    if (app) a.push('--app', app);
    if (display) a.push('--display', display);
    if (grid === false) a.push('--no-grid');
    if (ocr === false) a.push('--no-ocr');
    if (ax === false) a.push('--no-ax');
    a.push('--max-width', String(max_width), '--quality', String(quality));

    const r = await runBin(bins.nav, a);
    if (!r.ok) return textRes(r.out, true);

    const content = [{ type: 'text', text: r.out }];
    if (include_image) {
      try {
        const img = await readFile(shotPath);
        content.push({ type: 'image', data: img.toString('base64'), mimeType: 'image/jpeg' });
      } catch {
        // shot text already returned
      }
    }
    return { content };
  },
  { gui: true },
);

register(
  'macos_click',
  {
    title: 'Click UI element or coordinates',
    description: 'Move the mouse with human-like curve and click by OCR/AX element ID, text query, or logical (x, y) coordinates.',
    inputSchema: {
      id: z.number().int().optional().describe('Element ID from last macos_shot'),
      text: z.string().optional().describe('Substring of element text from last macos_shot'),
      x: z.number().optional().describe('Logical X coordinate'),
      y: z.number().optional().describe('Logical Y coordinate'),
      button: z.enum(['left', 'right']).optional().describe('Mouse button (default left)'),
      count: z.number().int().min(1).max(3).optional().describe('Click count: 1 single, 2 double, 3 triple'),
    },
  },
  async ({ id, text, x, y, button, count }, bins) => {
    const a = ['click'];
    if (id !== undefined) a.push('--id', String(id));
    else if (text) a.push('--text', text);
    else if (x !== undefined && y !== undefined) a.push(String(x), String(y));
    else return textRes('Provide id, text, or x and y', true);

    if (button) a.push('--button', button);
    if (count !== undefined) a.push('--count', String(count));
    const r = await runBin(bins.nav, a);
    return textRes(r.out || 'Clicked', !r.ok);
  },
  { gui: true },
);

register(
  'macos_type',
  {
    title: 'Type text',
    description:
      'Type text with human-like cadence (layout-independent). Automatically uses clipboard-preserving direct paste for Japanese/CJK/emoji or when direct=true.',
    inputSchema: {
      text: z.string().min(1).describe('Text to type'),
      wpm: z.number().int().min(40).max(800).optional().describe('Typing speed in WPM (default 220)'),
      direct: z.boolean().optional().describe('Force clipboard-preserving direct paste'),
    },
  },
  async ({ text, wpm, direct }, bins) => {
    const a = ['type', text];
    if (wpm !== undefined) a.push('--wpm', String(wpm));
    if (direct) a.push('--direct');
    const r = await runBin(bins.nav, a);
    return textRes(r.out || 'Typed', !r.ok);
  },
  { gui: true },
);

register(
  'macos_key',
  {
    title: 'Press key or shortcut',
    description: 'Press a key or keyboard shortcut (e.g. cmd+t, cmd+l, enter, esc, tab, backspace, up, down).',
    inputSchema: {
      combo: z.string().min(1).describe('Key or shortcut combo'),
    },
  },
  async ({ combo }, bins) => {
    const r = await runBin(bins.nav, ['key', combo]);
    return textRes(r.out || `Pressed ${combo}`, !r.ok);
  },
  { gui: true },
);

register(
  'macos_scroll',
  {
    title: 'Smooth scroll',
    description: 'Smooth human-like scroll. Negative dy scrolls down, positive dy scrolls up.',
    inputSchema: {
      dy: z.number().int().describe('Vertical scroll delta (negative = down, positive = up)'),
      dx: z.number().int().optional().describe('Horizontal scroll delta (default 0)'),
      x: z.number().optional().describe('Optional logical X to move cursor before scrolling'),
      y: z.number().optional().describe('Optional logical Y to move cursor before scrolling'),
    },
  },
  async ({ dy, dx, x, y }, bins) => {
    const a = ['scroll', String(dy)];
    if (dx !== undefined) a.push('--dx', String(dx));
    if (x !== undefined && y !== undefined) a.push('--at', `${Math.round(x)},${Math.round(y)}`);
    const r = await runBin(bins.nav, a);
    return textRes(r.out || 'Scrolled', !r.ok);
  },
  { gui: true },
);

register(
  'macos_open',
  {
    title: 'Open URL in browser',
    description:
      'Focus a browser app (moving it to the external display when connected in auto mode), open a tab (or reuse current tab with same_tab=true), type URL, and press Enter.',
    inputSchema: {
      url: z.string().min(1).describe('URL to open'),
      app: z.string().optional().describe('Browser app name (default Zen)'),
      display: displaySchema,
      same_tab: z.boolean().optional().describe('Use cmd+l in current tab instead of cmd+t'),
      direct: z.boolean().optional().describe('Paste URL directly instead of key-by-key'),
    },
  },
  async ({ url, app, display, same_tab, direct }, bins) => {
    const a = ['open', url];
    if (app) a.push('--app', app);
    if (display) a.push('--display', display);
    if (same_tab) a.push('--same-tab');
    if (direct) a.push('--direct');
    const r = await runBin(bins.nav, a);
    return textRes(r.out || `Opened ${url}`, !r.ok);
  },
  { gui: true },
);

register(
  'macos_find',
  {
    title: 'Find UI element',
    description: 'Search detected elements from last macos_shot (optionally scrolling down until found and/or clicking the first match).',
    inputSchema: {
      query: z.string().min(1).describe('Substring to search for'),
      app: z.string().optional().describe('Target app name if scrolling/re-capturing'),
      scroll: z.boolean().optional().describe('Scroll down and re-OCR if not currently visible'),
      max_scrolls: z.number().int().min(1).max(20).optional().describe('Max scroll attempts (default 5)'),
      click: z.boolean().optional().describe('Click the first match once found'),
    },
  },
  async ({ query, app, scroll, max_scrolls, click }, bins) => {
    const a = ['find', query];
    if (app) a.push('--app', app);
    if (scroll) a.push('--scroll');
    if (max_scrolls !== undefined) a.push('--max-scrolls', String(max_scrolls));
    if (click) a.push('--click');
    const r = await runBin(bins.nav, a);
    return textRes(r.out, !r.ok);
  },
  { gui: true },
);

register(
  'macos_sys_status',
  {
    title: 'Read macOS system status',
    description:
      'Read live macOS system state directly via native APIs: battery, Wi-Fi, audio (volume/mute/output & input devices/active audio-playing apps), ' +
      'connected displays, brightness/dark mode, permissions, thermal state, disk space, memory, and running apps.',
    inputSchema: {},
  },
  async (_args, bins) => {
    const r = await runBin(bins.nav, ['sys', 'status']);
    return textRes(r.out, !r.ok);
  },
);

register(
  'macos_sys_set',
  {
    title: 'Set macOS system settings',
    description:
      'Directly change macOS system settings and media playback without UI clicking: volume (0-100), mute, media (play_pause/next/previous), ' +
      'display brightness (0-100), Wi-Fi (on/off), dark_mode, clipboard text, macOS notification, or sleep_display.',
    inputSchema: {
      volume: z.number().int().min(0).max(100).optional().describe('Output volume 0-100'),
      mute: z.boolean().optional().describe('Mute or unmute system audio'),
      media: z.enum(['play_pause', 'next', 'previous']).optional().describe('System media playback key'),
      brightness: z.number().int().min(0).max(100).optional().describe('Built-in display brightness 0-100'),
      wifi: z.boolean().optional().describe('Enable or disable Wi-Fi'),
      dark_mode: z.boolean().optional().describe('Enable or disable macOS Dark Mode'),
      clipboard: z.string().optional().describe('Set macOS clipboard text'),
      notify: z.string().optional().describe('Show a native macOS notification'),
      sleep_display: z.boolean().optional().describe('Put displays to sleep immediately'),
    },
  },
  async ({ volume, mute, media, brightness, wifi, dark_mode, clipboard, notify, sleep_display }, bins) => {
    const a = ['sys', 'set'];
    if (volume !== undefined) a.push('--volume', String(volume));
    if (mute !== undefined) a.push('--mute', mute ? 'true' : 'false');
    if (media) a.push('--media', media);
    if (brightness !== undefined) a.push('--brightness', String(brightness));
    if (wifi !== undefined) a.push('--wifi', wifi ? 'true' : 'false');
    if (dark_mode !== undefined) a.push('--dark-mode', dark_mode ? 'true' : 'false');
    if (clipboard !== undefined) a.push('--clipboard', clipboard);
    if (notify !== undefined) a.push('--notify', notify);
    if (sleep_display) a.push('--sleep-display');
    const r = await runBin(bins.nav, a);
    return textRes(r.out, !r.ok);
  },
);

await server.connect(new StdioServerTransport());
