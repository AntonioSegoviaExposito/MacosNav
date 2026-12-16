import { createRequire } from 'node:module';
import { createHash } from 'node:crypto';
import { execFile } from 'node:child_process';
import { chmod, mkdir, mkdtemp, rename, rm, stat, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { promisify } from 'node:util';

const execFileAsync = promisify(execFile);

const REPO = process.env.MACOS_NAV_REPO || 'AntonioSegoviaExposito/MacosNav';
const CACHE_ROOT = path.join(os.tmpdir(), 'macos-nav');
export const version = createRequire(import.meta.url)('../package.json').version;
// The JS tool contract and Swift CLI ship together. A stale 'latest' cache can
// otherwise silently run commands with an older set of focus safeguards.
const TAG = `v${version}`;

let inflight = null;

async function isExecutable(p) {
  try {
    const s = await stat(p);
    return s.isFile() && (s.mode & 0o111) !== 0;
  } catch {
    return false;
  }
}

async function hasValidPair(dir) {
  const nav = path.join(dir, 'macos-nav');
  const hud = path.join(dir, 'macos-nav-hud');
  if ((await isExecutable(nav)) && (await isExecutable(hud))) {
    return { nav, hud, dir };
  }
  return null;
}

async function downloadAndVerify(tag) {
  const asset = 'macos-nav-darwin-arm64.tar.gz';
  const base = `https://github.com/${REPO}/releases/download/${encodeURIComponent(tag)}`;

  const [tarRes, sumRes] = await Promise.all([
    fetch(`${base}/${asset}`, { signal: AbortSignal.timeout(30_000) }),
    fetch(`${base}/checksums.txt`, { signal: AbortSignal.timeout(15_000) }),
  ]);

  if (!tarRes.ok) throw new Error(`Failed to download ${asset} (HTTP ${tarRes.status})`);
  if (!sumRes.ok) throw new Error(`Failed to download checksums.txt (HTTP ${sumRes.status})`);

  const tarBuf = Buffer.from(await tarRes.arrayBuffer());
  const sumText = await sumRes.text();

  const expectedLine = sumText
    .split(/\r?\n/)
    .map((l) => l.trim())
    .find((l) => l.endsWith(asset));
  if (!expectedLine) throw new Error(`checksums.txt missing entry for ${asset}`);
  const expectedHash = expectedLine.split(/\s+/)[0].toLowerCase();
  const actualHash = createHash('sha256').update(tarBuf).digest('hex').toLowerCase();

  if (actualHash !== expectedHash) {
    throw new Error(`SHA-256 mismatch for ${asset}: expected ${expectedHash}, got ${actualHash}`);
  }

  await mkdir(CACHE_ROOT, { recursive: true });
  const stageDir = await mkdtemp(path.join(CACHE_ROOT, 'stage-'));
  const tarPath = path.join(stageDir, asset);
  const targetDir = path.join(CACHE_ROOT, tag);

  try {
    await writeFile(tarPath, tarBuf);
    await execFileAsync('/usr/bin/tar', ['-xzf', tarPath, '-C', stageDir]);
    await rm(tarPath, { force: true });

    const navStage = path.join(stageDir, 'macos-nav');
    const hudStage = path.join(stageDir, 'macos-nav-hud');
    await chmod(navStage, 0o755);
    await chmod(hudStage, 0o755);

    try {
      await rename(stageDir, targetDir);
    } catch (err) {
      // Another MCP session may have finished installing this tag first.
      if (!(await hasValidPair(targetDir))) throw err;
      await rm(stageDir, { recursive: true, force: true });
    }
  } catch (err) {
    await rm(stageDir, { recursive: true, force: true });
    throw err;
  }

  const pair = await hasValidPair(targetDir);
  if (!pair) throw new Error(`Extracted release ${tag} is missing macos-nav or macos-nav-hud`);
  return pair;
}

async function resolveBinaries() {
  if (process.platform !== 'darwin') {
    throw new Error(`MacosNav only supports macOS (current platform: ${process.platform})`);
  }
  if (process.arch !== 'arm64') {
    throw new Error(`MacosNav releases currently target Apple Silicon (arm64); detected: ${process.arch}`);
  }

  // Local development override
  if (process.env.MACOS_NAV_BIN_DIR) {
    const local = await hasValidPair(process.env.MACOS_NAV_BIN_DIR);
    if (!local) {
      throw new Error(`MACOS_NAV_BIN_DIR (${process.env.MACOS_NAV_BIN_DIR}) missing executable macos-nav / macos-nav-hud`);
    }
    return local;
  }

  const existing = await hasValidPair(path.join(CACHE_ROOT, TAG));
  if (existing) return existing;
  try {
    return await downloadAndVerify(TAG);
  } catch (err) {
    throw new Error(`Could not obtain MacosNav ${TAG} from GitHub Releases (${REPO}): ${err.message}`);
  }
}

export function ensureBinaries() {
  if (!inflight) {
    inflight = resolveBinaries().finally(() => {
      inflight = null;
    });
  }
  return inflight;
}

export async function runBin(binPath, args = [], { timeoutMs = 45_000, input, signal } = {}) {
  try {
    const pending = execFileAsync(binPath, args, {
      signal,
      timeout: timeoutMs,
      maxBuffer: 10 * 1024 * 1024,
    });
    if (input !== undefined) {
      // execFile may close stdin early on cancellation or a native validation error.
      pending.child.stdin?.on('error', () => {}).end(input);
    }
    const { stdout, stderr } = await pending;
    const out = [stdout, stderr].filter(Boolean).join('\n').trim();
    return { ok: true, out };
  } catch (err) {
    // Node's default error includes argv (which can contain private text).
    const reason = err.killed || err.signal || err.name === 'AbortError'
      ? 'Interrupted. Inspect the UI before retrying.'
      : `Native command failed (${err.code ?? 'unknown'})`;
    const out = [err.stdout, err.stderr].filter(Boolean).join('\n').trim() || reason;
    return { ok: false, out };
  }
}
