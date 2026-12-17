const { execFile } = require('node:child_process');
const { constants } = require('node:fs');
const { access } = require('node:fs/promises');
const { homedir } = require('node:os');
const path = require('node:path');
const readline = require('node:readline');
const { promisify } = require('node:util');

const exec = promisify(execFile);
const appCLI = 'MinimalDisplay.app/Contents/MacOS/minimal-display';
const candidates = [
  path.join('/Applications', appCLI),
  path.join(homedir(), 'Applications', appCLI),
  path.join(homedir(), '.local/bin/minimal-display'),
  '/opt/homebrew/bin/minimal-display',
  '/usr/local/bin/minimal-display'
];
const profileId = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;
let changing = false;

function failure(code, detail) {
  return { ok: false, code, ...(detail ? { detail: detail.slice(0, 600) } : {}) };
}

async function findCLI() {
  if (process.platform !== 'darwin') return;
  for (const candidate of candidates) {
    try {
      await access(candidate, constants.X_OK);
      return candidate;
    } catch {
      // Try the next standard installation location.
    }
  }
}

async function runCLI(executable, args, timeout) {
  let stdout;
  let processError;
  try {
    ({ stdout } = await exec(executable, [...args, '--json'], {
      timeout,
      maxBuffer: 512 * 1024
    }));
  } catch (error) {
    stdout = error.stdout;
    processError = error;
  }

  try {
    const value = JSON.parse(stdout);
    if (value.ok === false) return failure('cli_error', value.error);
    if (value.ok === true && !processError) return value;
  } catch {
    // An interrupted process may leave an incomplete JSON document.
  }

  if (processError?.killed) return failure('timeout');
  return failure('invalid_response');
}

async function snapshot(executable) {
  const [current, saved] = await Promise.all([
    runCLI(executable, ['status'], 8_000),
    runCLI(executable, ['profiles', 'list'], 8_000)
  ]);
  if (!current.ok) return current;
  if (!saved.ok) return saved;
  if (!Array.isArray(current.status?.displays) || !Array.isArray(saved.profiles)) {
    return failure('invalid_response');
  }
  const { displays, ...status } = current.status;
  return {
    ok: true,
    status: {
      ...status,
      displays: displays.map(({ id, builtin, mode }) => ({ id, builtin, mode }))
    },
    profiles: saved.profiles.map(({ id, name, width, height, hiDPI, active, pendingApply }) => ({
      id, name, width, height, hiDPI, active, pendingApply
    }))
  };
}

async function handle(method, params) {
  if (method === 'switch' && !profileId.test(params?.profileId ?? '')) {
    return failure('invalid_profile');
  }
  const executable = await findCLI();
  if (!executable) return failure(process.platform === 'darwin' ? 'missing_cli' : 'unsupported_os');
  if (method === 'snapshot') return snapshot(executable);
  if (changing) return failure('busy');

  changing = true;
  try {
    const args = method === 'switch' ? ['switch', params.profileId, '--launch'] : ['restore'];
    const result = await runCLI(executable, args, 65_000);
    return result.ok ? { ok: true } : result;
  } finally {
    changing = false;
  }
}

function reply(id, body) {
  process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id, ...body }) + '\n');
}

readline.createInterface({ input: process.stdin }).on('line', async (line) => {
  let request;
  try {
    request = JSON.parse(line);
  } catch {
    reply(null, { error: { code: -32700, message: 'Parse error' } });
    return;
  }
  if (!['snapshot', 'switch', 'restore'].includes(request?.method)) {
    reply(request?.id ?? null, { error: { code: -32601, message: 'Method not found' } });
    return;
  }
  try {
    reply(request.id, { result: await handle(request.method, request.params) });
  } catch {
    reply(request.id, { result: failure('worker_error') });
  }
});
