import { spawn } from 'node:child_process';
import { existsSync, readFileSync, readdirSync, realpathSync } from 'node:fs';
import { request } from 'node:http';
import { basename, dirname, join } from 'node:path';
import { pathToFileURL } from 'node:url';

// Installed clients may write startup and authentication diagnostics to stdout even
// without a TTY. Keep this subprocess's stdout reserved for the normalized result.
const writeResult = process.stdout.write.bind(process.stdout);
process.stdout.write = process.stderr.write.bind(process.stderr);

const status = (status) => ({ status });
function available(windows, plan) {
  const usable = windows.filter((item) => item.id && item.label && (
    Number.isFinite(item.usedPercent) || item.unlimited === true || item.remainingCount !== undefined));
  for (const item of usable) {
    const reset = item.resetAt;
    item.resetAt = typeof reset === 'string' && Number.isFinite(Date.parse(reset))
      ? new Date(reset).toISOString() : undefined;
  }
  return usable.length ? { status: 'available', windows: usable, plan } : status('noQuota');
}
const percent = (id, label, usedPercent, resetAt, minutes) => ({
  id, label, usedPercent, resetAt, minutes,
});
const ratio = (value) => typeof value === 'number' && Number.isFinite(value) && value >= 0 && value <= 1;
const label = (value) => typeof value === 'string' && value.trim() ? value.trim().slice(0, 100) : undefined;
function remainingCount(value) {
  if (typeof value === 'number' && (!Number.isSafeInteger(value) || value < 0)) return undefined;
  if (typeof value !== 'number' && typeof value !== 'string') return undefined;
  const text = String(value);
  return /^\d{1,20}$/.test(text) && BigInt(text) <= 18446744073709551615n ? text : undefined;
}

function installedPackage(executable, name) {
  const bin = dirname(executable);
  const resolved = dirname(realpathSync(executable));
  const candidates = [
    resolved, dirname(resolved),
    join(bin, 'node_modules', name),
    join(bin, '../lib/node_modules', name),
  ];
  return candidates.find((path) => {
    try { return JSON.parse(readFileSync(join(path, 'package.json'), 'utf8')).name === name; }
    catch { return false; }
  });
}

async function gemini(executable) {
  const root = installedPackage(executable, '@google/gemini-cli');
  if (!root) return status('unsupportedVersion');
  const bundle = join(root, 'bundle');
  const modulePaths = existsSync(bundle)
    ? readdirSync(bundle).filter((name) => /^(?:core|dist)-[A-Z0-9]+\.js$/.test(name)).map((name) => join(bundle, name))
    : [];
  modulePaths.push(join(root, 'node_modules/@google/gemini-cli-core/dist/src/index.js'));
  let core;
  for (const path of modulePaths.filter(existsSync)) {
    try {
      const candidate = await import(pathToFileURL(path).href);
      if (candidate.AuthType?.LOGIN_WITH_GOOGLE && candidate.Storage?.getGlobalSettingsPath &&
          typeof candidate.getOauthClient === 'function' &&
          typeof candidate.CodeAssistServer?.prototype?.retrieveUserQuota === 'function') {
        core = candidate;
        break;
      }
    } catch { /* Try the next installed export layout. */ }
  }
  if (!core) return status('unsupportedVersion');

  const oauth = core.AuthType.LOGIN_WITH_GOOGLE;
  let selected;
  try {
    const settings = JSON.parse(readFileSync(core.Storage.getGlobalSettingsPath(), 'utf8'));
    selected = settings.security?.auth?.selectedType;
  } catch { /* The official auth client will report whether a login exists. */ }
  selected ??= core.getAuthTypeFromEnv?.();
  if (selected && selected !== oauth) return status('apiMode');

  const config = {
    getProxy: () => undefined,
    isBrowserLaunchSuppressed: () => true,
    isInteractive: () => false,
  };
  try {
    const client = await core.getOauthClient(oauth, config);
    const server = new core.CodeAssistServer(client);
    const configuredProject = process.env.GOOGLE_CLOUD_PROJECT || process.env.GOOGLE_CLOUD_PROJECT_ID;
    const account = await server.loadCodeAssist({
      cloudaicompanionProject: configuredProject,
      mode: 'HEALTH_CHECK',
      metadata: { ideType: 'IDE_UNSPECIFIED', platform: 'PLATFORM_UNSPECIFIED', pluginType: 'GEMINI', duetProject: configuredProject },
    });
    const project = account.cloudaicompanionProject || (account.currentTier && configuredProject);
    if (!project) return status('noQuota');
    const quota = await server.retrieveUserQuota({ project });
    const windows = [];
    for (const bucket of quota.buckets ?? []) {
      const model = label(bucket.modelId);
      if (!model) continue;
      const id = [model, bucket.tokenType].filter(Boolean).join(':');
      if (ratio(bucket.remainingFraction)) {
        windows.push(percent(id, model, 100 * (1 - bucket.remainingFraction), bucket.resetTime));
      } else windows.push({ id, label: model, remainingCount: remainingCount(bucket.remainingAmount), resetAt: bucket.resetTime });
    }
    return available(windows, label(account.paidTier?.name ?? account.currentTier?.name));
  } catch (error) {
    const code = error.response?.status;
    const authRequired = error.constructor?.name === 'FatalAuthenticationError' ||
      /Manual authorization is required/.test(error.message);
    return status(authRequired || code === 401 ? 'signInRequired' : 'unavailable');
  }
}

function startClient(executable, args, npmPackage, npmEntry, captureErrors = false) {
  // Windows npm shims require a shell. Resolve the known official entry directly.
  if (/\.(?:cmd|bat)$/i.test(executable)) {
    const root = npmPackage && installedPackage(executable, npmPackage);
    const entry = root && join(root, npmEntry);
    if (!entry || !existsSync(entry)) return undefined;
    args = [entry, ...args];
    executable = process.execPath;
  }
  return spawn(executable, args, { stdio: ['pipe', 'pipe', captureErrors ? 'pipe' : 'ignore'], windowsHide: true });
}

// A single reader keeps partial frames and respects the overall subprocess deadline.
function clientOutput(child, signal) {
  let buffer = Buffer.alloc(0);
  let ended = false;
  let wake;
  const notify = () => { wake?.(); wake = undefined; };
  const close = () => { ended = true; notify(); };
  child.stdout.on('data', (chunk) => {
    if (ended) return;
    buffer = Buffer.concat([buffer, chunk]);
    if (buffer.length > 1024 * 1024) close();
    notify();
  });
  child.stdout.on('end', close);
  child.on('error', close);
  child.stdin.on('error', close);
  signal.addEventListener('abort', close, { once: true });

  async function next(parse) {
    while (!signal.aborted && buffer.length <= 1024 * 1024) {
      const parsed = parse(buffer);
      if (parsed) {
        const [value, consumed] = parsed;
        buffer = buffer.subarray(consumed);
        return value;
      }
      if (ended) break;
      await new Promise((resolve) => { wake = resolve; });
    }
    throw Error('client closed');
  }

  return { next, close: () => {
    signal.removeEventListener('abort', close);
    child.stdin.destroy();
    child.stdout.destroy();
    child.kill();
  } };
}

async function kimi(executable, signal) {
  const child = startClient(executable, ['web', '--host', '127.0.0.1', '--port', '0', '--no-open', '--json'],
    '@moonshot-ai/kimi-code', 'dist/main.mjs');
  if (!child) return status('unsupportedVersion');
  const output = clientOutput(child, signal);
  try {
    const ready = await output.next((bytes) => {
      const end = bytes.indexOf('\n');
      return end < 0 ? undefined : [JSON.parse(bytes.subarray(0, end).toString()), end + 1];
    });
    // Kimi generates this IPC authorization for this process only. It is never
    // passed in an argument, returned to the app, or sent outside loopback.
    const origin = new URL(ready.origin);
    if (origin.protocol !== 'http:' || origin.hostname !== '127.0.0.1' || !origin.port ||
        origin.username || origin.password || !/^[\w-]{24,256}$/.test(ready.token)) return status('unavailable');
    const response = await new Promise((resolve, reject) => {
      request(new URL('/api/v1/oauth/usage', origin), {
        headers: { Authorization: 'Bearer ' + ready.token }, agent: false, signal,
      }, resolve).on('error', reject).end();
    });
    if (response.statusCode !== 200) {
      response.resume();
      return status(response.statusCode === 404 ? 'unsupportedVersion' : 'unavailable');
    }
    const body = await readOutput(response);
    const { data } = JSON.parse(body);
    if (data?.kind === 'error') {
      return status(data.status === 401 ? 'signInRequired' : 'unavailable');
    }
    if (data?.kind !== 'ok') return status('unsupportedVersion');
    const usages = data.quota?.usages ?? {};
    const definitions = [
      ['limit5h', '5 小时', 300], ['limit7d', '7 天', 10080],
      ['monthCode', '每月代码', 43200], ['monthTotal', '每月总量', 43200],
    ];
    return available(definitions.flatMap(([id, name, minutes]) => {
      const window = usages[id];
      // Kimi can report overage above 100%.
      if (!Number.isFinite(window?.usedRatio) || window.usedRatio < 0) return [];
      return [percent(id, name, Math.min(1, window.usedRatio) * 100, window.resetAt, minutes)];
    }));
  } finally { output.close(); }
}

async function copilot(executable, signal) {
  const root = installedPackage(executable, '@github/copilot');
  if (root) {
    const native = join(root, '..', `copilot-${process.platform}-${process.arch}`,
      process.platform === 'win32' ? 'copilot.exe' : 'copilot');
    if (existsSync(native)) executable = native;
  }
  const child = startClient(executable, ['--headless', '--stdio', '--no-auto-update'], '@github/copilot', 'npm-loader.js');
  if (!child) return status('unsupportedVersion');
  const output = clientOutput(child, signal);
  function parseFrame(bytes) {
    const end = bytes.indexOf('\r\n\r\n');
    if (end < 0) return;
    const length = Number(bytes.subarray(0, end).toString().match(/^content-length:\s*(\d+)\s*$/mi)?.[1]);
    if (!Number.isSafeInteger(length) || length <= 0 || length > 1024 * 1024) throw Error('invalid RPC frame');
    if (bytes.length >= end + 4 + length) {
      return [JSON.parse(bytes.subarray(end + 4, end + 4 + length).toString()), end + 4 + length];
    }
  }
  let id = 0;
  async function rpc(method) {
    const request = JSON.stringify({ jsonrpc: '2.0', id: ++id, method, params: {} });
    child.stdin.write(`Content-Length: ${Buffer.byteLength(request)}\r\n\r\n${request}`);
    while (true) {
      const frame = await output.next(parseFrame);
      if (frame?.id === id) return frame;
    }
  }
  try {
    const handshake = await rpc('connect');
    if (handshake.error?.code === -32601 || handshake.error?.message === 'Unhandled method connect') {
      if (!(await rpc('ping')).result) return status('unsupportedVersion');
    } else if (!handshake.result) return status('unsupportedVersion');

    const auth = await rpc('auth.getStatus');
    if (auth.result?.isAuthenticated === false) return status('signInRequired');
    if (auth.result?.isAuthenticated !== true) return status('unsupportedVersion');
    const quota = await rpc('account.getQuota');
    if (quota.error) return status(quota.error.code === -32601 ? 'unsupportedVersion' : 'unavailable');
    const names = { premium_interactions: '高级请求', chat: '聊天', completions: '补全', ai_credits: 'AI 点数' };
    const windows = [];
    for (const [id, window] of Object.entries(quota.result?.quotaSnapshots ?? {})) {
      const name = Object.hasOwn(names, id) ? names[id] : label(id);
      if (window?.entitlementRequests === -1) {
        windows.push({ id, label: name, unlimited: true, resetAt: window.resetDate });
      } else if (typeof window?.remainingPercentage === 'number' && window.remainingPercentage >= 0 && window.remainingPercentage <= 100) {
        windows.push(percent(id, name, 100 - window.remainingPercentage, window.resetDate, 43200));
      }
    }
    return available(windows);
  } finally { output.close(); }
}

async function readOutput(stream) {
  const chunks = [];
  let size = 0;
  for await (const chunk of stream) {
    size += chunk.length;
    if (size > 1024 * 1024) throw Error('oversized response');
    chunks.push(chunk);
  }
  return Buffer.concat(chunks).toString().trim();
}

async function antigravity(executable, signal) {
  const child = startClient(executable, ['usage', '--json'], undefined, undefined, true);
  if (!child) return status('unsupportedVersion');
  const abort = () => child.kill();
  signal.addEventListener('abort', abort, { once: true });
  try {
    const closed = new Promise((resolve, reject) => {
      child.on('error', reject);
      child.on('close', resolve);
    });
    child.stdin.end();
    const [exitCode, raw, error] = await Promise.all([closed, readOutput(child.stdout), readOutput(child.stderr)]);
    let payload;
    try { payload = JSON.parse(raw); } catch { /* Older clients don't support the usage command. */ }
    if (!payload || exitCode !== 0) {
      const message = [payload?.response ?? payload?.message ?? raw, error].join('\n');
      if (/api[ _-]?key|AI Studio/i.test(message)) return status('apiMode');
      if (/not (?:logged|signed|authenticated)|(?:sign|log) in|auth(?:entication)? required/i.test(message)) return status('signInRequired');
      if (/no quota summary is available/i.test(message)) return status('noQuota');
      return status(/unknown command/i.test(message) ? 'unsupportedVersion' : 'unavailable');
    }
    const groups = payload.data?.groups ?? payload.structured_output?.groups ?? payload.groups;
    if (!Array.isArray(groups)) return status('unsupportedVersion');
    const windows = [];
    for (const group of groups) {
      if (!Array.isArray(group?.buckets)) continue;
      for (const bucket of group.buckets) {
        if (!bucket || bucket.disabled) continue;
        const parts = [label(group.name), label(bucket.name || bucket.window)].filter(Boolean);
        const name = [...new Set(parts)].join(' · ');
        if (!name) continue;
        const id = [group.name, bucket.id || bucket.name || bucket.window].filter(Boolean).join(':');
        if (ratio(bucket.remaining_fraction)) {
          windows.push(percent(id, name, 100 * (1 - bucket.remaining_fraction), bucket.reset_time));
        } else windows.push({ id, label: name, remainingCount: remainingCount(bucket.remaining_amount), resetAt: bucket.reset_time });
      }
    }
    return available(windows);
  } finally {
    signal.removeEventListener('abort', abort);
    child.kill();
  }
}

const [family, executable] = process.argv.slice(1).filter((arg, i) => !(i === 0 && basename(arg) === 'client-quota.mjs'));
const readers = { gemini, kimi, copilot, antigravity };
// Don't let local environment overrides redirect a Google login to a different service.
delete process.env.CODE_ASSIST_ENDPOINT;
delete process.env.CODE_ASSIST_API_VERSION;
delete process.env.GOOGLE_CLOUD_ACCESS_TOKEN;
delete process.env.GOOGLE_APPLICATION_CREDENTIALS;
const signal = AbortSignal.timeout(11_000);
const deadline = setTimeout(() => finish(status('unavailable')), 12_000);
function finish(value) {
  clearTimeout(deadline);
  writeResult(JSON.stringify(value) + '\n', () => process.exit(0));
}
try { finish(await readers[family](executable, signal)); }
catch { finish(status('unavailable')); }
