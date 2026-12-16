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

async function fixture(t) {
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
    }
    if (args[0] === 'click' && !fs.existsSync(state)) process.exit(1);
    setTimeout(() => { event('end'); console.log('OK'); }, plan?.app === 'Slow' ? 5000 : args[0] === 'shot' ? 140 : 10);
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
  assert.deepEqual(entries[0].args, ['run']);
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
  const image = await other.call('macos_shot');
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
