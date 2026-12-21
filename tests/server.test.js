import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';

async function connect(t, binDir) {
  const client = new Client({ name: 'test', version: '1' });
  const transport = new StdioClientTransport({
    command: process.execPath,
    args: ['src/server.js'],
    env: { MACOS_NAV_BIN_DIR: binDir },
  });
  await client.connect(transport);
  t.after(() => client.close());
  return { client, call: (name, args = {}) => client.callTool({ name, arguments: args }) };
}

async function fixture(t, { status } = {}) {
  const dir = await mkdtemp(path.join(os.tmpdir(), 'nav-test-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const log = path.join(dir, 'events');
  const stub = `#!${process.execPath}
    const fs = require('node:fs');
    const args = process.argv.slice(2);
    const plan = args[0] === 'run' ? JSON.parse(fs.readFileSync(0, 'utf8')) : undefined;
    const event = phase => fs.appendFileSync(${JSON.stringify(log)}, JSON.stringify({args, phase, plan})+'\\n');
    event('start');
    const state = args[args.indexOf('--state') + 1];
    if (args[0] === 'shot') {
      fs.writeFileSync(state, 'sample');
      if (!args.includes('--no-image')) fs.writeFileSync(args[1], 'jpeg');
      if (args.includes('Dense')) console.log('[1] UI label'.repeat(20) + '\\n' + '[2] More'.repeat(1200));
    }
    if (args[0] === 'click' && !fs.existsSync(state)) process.exit(1);
    const scope = args[args.indexOf('--scope') + 1];
    if (args[0] === 'open-url') fs.writeFileSync(scope, JSON.stringify({ wid: 42 }));
    if (plan?.app === 'Pinned') fs.writeFileSync(scope, JSON.stringify({ wid: 73 }));
    if (plan?.app === 'Invalid') fs.writeFileSync(scope, JSON.stringify({ wid: 4294967296 }));
    if (plan?.app === 'Failed') {
      fs.writeFileSync(scope, JSON.stringify({ wid: 99 }));
      console.error('Stopped after 1/2 steps wid=99');
      process.exit(1);
    }
    const reply = args[0] === 'sys' && args[1] === 'status'
      ? ${JSON.stringify(status)} ?? JSON.stringify({ permissions: { accessibility: true }, system: { memory_gb: 16 } })
      : args[0] === 'open-url' ? 'URL dispatched | Safari wid=42 display=1. Page load unverified.'
      : ['Pinned', 'Invalid', 'NoScope'].includes(plan?.app) ? 'Visible: wid=999' : 'OK';
    setTimeout(() => { event('end'); console.log(reply); }, plan?.app === 'Slow' ? 5000 : args[0] === 'shot' ? 140 : 10);
  `;
  for (const name of ['macos-nav', 'macos-nav-hud']) {
    await writeFile(path.join(dir, name), stub, { mode: 0o700 });
  }
  await writeFile(log, '');
  const events = async () => (await readFile(log, 'utf8')).split('\n').filter(Boolean).map(line => JSON.parse(line));
  return { dir, events, ...await connect(t, dir) };
}

test('a form uses one native process and stdin, with strict plan validation', async t => {
  const { client, call, events } = await fixture(t);
  const tools = await client.listTools();
  assert.ok(tools.tools.some(tool => tool.name === 'macos_run'));
  const args = { app: 'Test', window_id: 22, steps: [
    { action: 'fill', label: 'País', text: 'España' },
    { action: 'fill', label: 'Ciudad', text: 'Madrid' },
    { action: 'press', label: 'Next' },
    { action: 'wait_for', label: 'Done' },
  ] };
  assert.equal((await call('macos_run', args)).content[0].text, 'OK');
  assert.ok((await call('macos_run', { ...args, steps: [...args.steps, { action: 'press' }] })).isError);
  assert.ok((await call('macos_run', { ...args, steps: Array(13).fill(args.steps[0]) })).isError);
  const entries = await events();
  assert.deepEqual(entries.map(e => e.phase), ['start', 'end']);
  assert.deepEqual(entries[0].args.slice(0, 2), ['run', '--scope']);
  assert.equal(entries[0].args.length, 3);
  assert.deepEqual(entries[0].plan, args);
});

test('serialized calls, private shot files and invalidation after input', async t => {
  const { dir, call, events } = await fixture(t);
  const other = await connect(t, dir);
  const pending = call('macos_shot', { include_image: false, fast_ocr: true });
  await waitForStart(events);
  const [shot, click] = await Promise.all([pending, call('macos_click', { id: 1 })]);
  assert.equal(shot.content.length, 1);
  assert.equal(click.content[0].text, 'OK');
  assert.ok((await call('macos_click', { id: 1 })).isError);
  const image = await other.call('macos_shot', { include_image: true });
  assert.equal(image.content[1].data, Buffer.from('jpeg').toString('base64'));
  const entries = await events();
  assert.deepEqual(entries.slice(0, 4).map(e => e.phase), ['start', 'end', 'start', 'end']);
  assert.ok(entries[0].args.includes('--no-image'));
  assert.ok(entries[0].args.includes('--fast-ocr'));
  assert.equal(entries[0].args.at(-1), entries[2].args.at(-1));
  assert.notEqual(entries[0].args.at(-1), entries.at(-1).args.at(-1));
  await assert.rejects(readFile(entries.at(-1).args[1]), { code: 'ENOENT' });
});

async function waitForStart(events) {
  for (let i = 0; i < 100 && !(await events()).length; i++) {
    await new Promise(resolve => setTimeout(resolve, 15));
  }
  assert.equal((await events())[0].phase, 'start');
}

test('stop interrupts the active command and cancels queued actions', async t => {
  const { call, events, client } = await fixture(t);
  const pending = call('macos_run', { app: 'Slow', steps: [] });
  await waitForStart(events);
  const queued = call('macos_key', { combo: 'enter' });
  await client.ping();
  const stopped = await call('macos_hud_stop');
  assert.equal(stopped.content[0].text, 'OK');
  assert.ok((await pending).isError);
  assert.ok((await queued).isError);
  assert.deepEqual((await events()).map(e => e.args[0]), ['run', 'stop', 'stop']);
});

test('the real Swift binary rejects a bad final step before starting the HUD or sending input', async t => {
  const { call } = await connect(t, path.resolve('native/build'));
  const result = await call('macos_run', { app: 'Invalid test window', steps: [
    { action: 'key', combo: 'tab' }, { action: 'key', combo: 'typo+s' },
  ] });
  assert.ok(result.isError);
  assert.match(result.content[0].text, /Invalid workflow/);
});

test('the MCP exposes bounded reviews, paired coordinates and guidance for partial coverage', async t => {
  const { call, client, events } = await fixture(t);
  assert.match(client.getInstructions(), /Continue partial reads/);
  assert.equal(client.getServerVersion().version, JSON.parse(await readFile('package.json')).version);
  const args = { app: 'Test', window_id: 22, max_scrolls: 8, direction: 'up', x: -1200, y: 305 };
  assert.ok((await call('macos_review', { ...args, max_scrolls: 16 })).isError);
  assert.ok((await call('macos_review', { app: 'Test', x: 120 })).isError);
  assert.equal((await call('macos_review', args)).content[0].text, 'OK');
  const shot = await call('macos_shot', { app: 'Test', include_image: false });
  assert.match(shot.content[0].text, /one viewport only/);
  await call('macos_scroll', { dy: -360 });
  await call('macos_find', { query: 'Details', scroll: true, direction: 'up' });
  const calls = (await events()).filter(e => e.phase === 'start').map(e => e.args);
  assert.deepEqual(calls.map(a => a[0]), ['review', 'shot', 'scroll', 'find']);
  assert.deepEqual(calls[0].slice(1, -2), ['--app', 'Test', '--window-id', '22', '--direction', 'up', '--max-scrolls', '8', '--at', '-1200,305']);
  const scope = a => a[a.indexOf('--scope') + 1];
  assert.equal(scope(calls[0]), scope(calls[1]));
  assert.equal(scope(calls[1]), scope(calls[3]));
  assert.ok(calls[3].includes('up'));
});

test('URL navigation always uses the system default, even with stale client arguments', async t => {
  const { call, events, client } = await fixture(t);
  const { tools } = await client.listTools();
  const open = tools.find(tool => tool.name === 'macos_open');
  assert.equal(open.inputSchema.properties.app, undefined);
  assert.match(open.description, /macOS default browser/);
  assert.match(client.getInstructions(), /default_browser/);
  const url = 'https://example.org/page';
  assert.ok((await call('macos_open', { url: 'file:///tmp/foo' })).isError);
  assert.ok((await call('macos_type', { text: url })).isError);
  await call('macos_open', { url });
  await call('macos_open', { url, app: 'Safari', same_tab: true });
  await call('macos_type', { text: url, url_as_text: true });
  const calls = (await events()).filter(e => e.phase === 'start').map(e => e.args);
  assert.deepEqual(calls.map(a => a[0]), ['open-url', 'open-url', 'type']);
  assert.deepEqual(calls[0].slice(0, -2), ['open-url', url]);
  assert.deepEqual(calls[1].slice(0, -2), ['open-url', url, '--same-tab']);
});

test('an unlabeled form is delivered in one request without exposing values on argv', async t => {
  const { call, events } = await fixture(t);
  const steps = [{ action: 'fill_focused', text: 'Test field' }, { action: 'key', combo: 'tab' },
    { action: 'fill_focused', text: 'Test city' }];
  assert.equal((await call('macos_run', { app: 'Test', steps })).content[0].text, 'OK');
  const [entry] = await events();
  assert.deepEqual(entry.plan.steps, steps);
  assert.ok(!entry.args.includes('Test city'));
});

test('an older cached binary cannot satisfy a new MCP version', async t => {
  const tmp = await mkdtemp(path.join(os.tmpdir(), 'nav-install-'));
  t.after(() => rm(tmp, { recursive: true, force: true }));
  const { execFile } = await import('node:child_process');
  const { promisify } = await import('node:util');
  const run = promisify(execFile);
  const asset = 'macos-nav-darwin-arm64.tar.gz';
  await run('/usr/bin/tar', ['-czf', path.join(tmp, asset), '-C', 'native/build', 'macos-nav', 'macos-nav-hud']);
  const script = `
    import { ensureBinaries, version } from './src/binaries.js';
    import { createHash } from 'node:crypto';
    import { mkdir, readFile, writeFile } from 'node:fs/promises';
    import assert from 'node:assert/strict';
    const root = process.env.TMPDIR + '/macos-nav';
    const previous = root + '/v1.2.0';
    await mkdir(previous, {recursive:true});
    for (const name of ['macos-nav','macos-nav-hud']) await writeFile(previous + '/' + name, '', {mode:0o700});
    await writeFile(root + '/latest.json', JSON.stringify({tag:'v1.2.0',checkedAt:Date.now()}));
    const archive = await readFile(process.env.TMPDIR + '/${asset}');
    const hash = createHash('sha256').update(archive).digest('hex');
    let calls = 0;
    globalThis.fetch = async url => {
      calls++;
      assert.ok(url.includes('/releases/download/v' + version + '/'));
      return new Response(url.endsWith('checksums.txt') ? hash + '  ${asset}' : archive);
    };
    const pair = await ensureBinaries();
    assert.equal(pair.dir, root + '/v' + version);
    assert.equal((await ensureBinaries()).nav, pair.nav);
    assert.equal(calls, 2);
  `;
  await run(process.execPath, ['--input-type=module', '-e', script], {
    env: { ...process.env, TMPDIR: tmp, MACOS_NAV_BIN_DIR: '' },
  });
});

test('tools declare hints so clients can tell reads from input', async t => {
  const { client } = await fixture(t);
  const { tools } = await client.listTools();
  assert.equal(tools.length, 14);
  for (const tool of tools) assert.equal(typeof tool.annotations?.readOnlyHint, 'boolean', tool.name);
  const readOnly = tools.filter(tool => tool.annotations.readOnlyHint).map(tool => tool.name).sort();
  assert.deepEqual(readOnly, ['macos_sys_status']);
  const byName = Object.fromEntries(tools.map(tool => [tool.name, tool.annotations]));
  for (const name of ['macos_click', 'macos_type', 'macos_key', 'macos_run', 'macos_find', 'macos_sys_set']) {
    assert.equal(byName[name].destructiveHint, true, name);
  }
  assert.equal(byName.macos_shot.destructiveHint, false);
  assert.equal(byName.macos_open.destructiveHint, false);
  assert.equal(byName.macos_sys_status.openWorldHint, false);
  assert.equal(byName.macos_open.openWorldHint, true);
});

test('macos_sys_status returns structured content and the text it was parsed from', async t => {
  const { call, client } = await fixture(t);
  const { tools } = await client.listTools();
  assert.ok(tools.find(tool => tool.name === 'macos_sys_status').outputSchema);
  const result = await call('macos_sys_status');
  assert.deepEqual(result.structuredContent, { permissions: { accessibility: true }, system: { memory_gb: 16 } });
  assert.deepEqual(JSON.parse(result.content[0].text), result.structuredContent);
});

test('macos_open reports the window id and no longer advertises the dead direct flag', async t => {
  const { call, client } = await fixture(t);
  const { tools } = await client.listTools();
  const open = tools.find(tool => tool.name === 'macos_open');
  assert.equal(open.inputSchema.properties.direct, undefined);
  assert.ok(open.inputSchema.properties.same_tab);
  const url = 'https://example.org/';
  const result = await call('macos_open', { url, direct: true });
  assert.deepEqual(result.structuredContent, { window_id: 42 });
  assert.match(result.content[0].text, /wid=42/);
  assert.deepEqual((await call('macos_run', { app: 'Test', steps: [] })).structuredContent, {});
});

test('window IDs come only from a fresh native scope, including on finish', async t => {
  const { call } = await fixture(t);
  const run = (app, finish = false) => call('macos_run', { app, steps: [], finish });
  const first = await run('Pinned');
  assert.match(first.content[0].text, /wid=999/);
  assert.deepEqual(first.structuredContent, { window_id: 73 });
  assert.deepEqual((await run('NoScope')).structuredContent, {});
  assert.deepEqual((await run('Invalid')).structuredContent, {});
  const failed = await run('Failed');
  assert.equal(failed.isError, true);
  assert.equal(failed.structuredContent, undefined);
  const last = await run('Pinned', true);
  assert.deepEqual(last.structuredContent, { window_id: 73 });
  assert.match(last.content[0].text, /HUD closed/);
});

test('malformed or invalid native status does not leak partial data', async t => {
  for (const status of ['private data', '{"system":{},"permissions":{"accessibility":"private data"}}']) {
    const { call } = await fixture(t, { status });
    const result = await call('macos_sys_status');
    assert.equal(result.isError, true);
    assert.equal(result.structuredContent, undefined);
    assert.doesNotMatch(result.content[0].text, /private data/);
  }
});

test('web follow-ups can select the default browser without guessing a name', async t => {
  const { call, events } = await fixture(t);
  const app = 'default_browser';
  await call('macos_shot', { app, include_image: false });
  await call('macos_find', { app, query: 'Inbox' });
  await call('macos_review', { app, window_id: 73 });
  await call('macos_run', { app, window_id: 73, steps: [] });
  const calls = (await events()).filter(e => e.phase === 'start');
  assert.deepEqual(calls.map(e => e.args[0]), ['shot', 'find', 'review', 'run']);
  for (const {args} of calls.slice(0, 3)) assert.equal(args[args.indexOf('--app') + 1], app);
  assert.deepEqual(calls[3].plan, { app, window_id: 73, steps: [] });
});

test('incomplete or conflicting targets never dispatch a click', async t => {
  const { call, events } = await fixture(t);
  for (const args of [{}, { text: ' ' }, { x: 1 }, { y: 3 }, { id: 0 }, { id: 1, x: 1, y: 3 },
    { text: 'Save', x: 4 }, { id: 3, text: 'Delete' }]) {
    assert.ok((await call('macos_click', args)).isError);
  }
  assert.deepEqual(await events(), []);
});

test('shots default to bounded text, retain the coverage warning and allow explicit visual data', async t => {
  const { call, events } = await fixture(t);
  const shot = await call('macos_shot', { app: 'Dense', max_chars: 512 });
  assert.equal(shot.content.length, 1);
  assert.ok(shot.content[0].text.length <= 512);
  assert.match(shot.content[0].text, /UI label/);
  assert.match(shot.content[0].text, /Partial/);
  assert.ok((await events())[0].args.includes('--no-image'));
  const image = await call('macos_shot', { include_image: true, ocr: false });
  assert.equal(image.content[1].type, 'image');
  assert.ok((await call('macos_shot', { max_chars: 511 })).isError);
});

test('finish closes the HUD after success in the same call, outside the Swift plan', async t => {
  const { call, events } = await fixture(t);
  const plan = { app: 'App', steps: [{ action: 'press', label: 'Save' }] };
  const result = await call('macos_run', { ...plan, finish: true });
  assert.match(result.content[0].text, /HUD closed/);
  const entries = await events();
  assert.deepEqual(entries[0].plan, plan);
  assert.deepEqual(entries.map(e => e.args[0]), ['run', 'run', 'stop', 'stop']);
  assert.equal((await call('macos_run', { ...plan, finish: false })).content[0].text, 'OK');
  assert.equal((await events()).length, 6);
});
