// Real Codex CLI with a synthetic localhost Responses model and disposable homes.
// Usage: node tests/fixtures/codex-managed-owner-live.mjs ABS_REPO ABS_CODEX [ABS_MX] [--source-upgrade]
import assert from 'node:assert/strict';
import { once } from 'node:events';
import fs from 'node:fs';
import http from 'node:http';
import crypto from 'node:crypto';
import readline from 'node:readline';
import { spawn, spawnSync } from 'node:child_process';

const args = process.argv.slice(2);
const sourceUpgrade = args.at(-1) === '--source-upgrade';
if (sourceUpgrade) args.pop();
const [source, codex, mx = source + '/target/release/mx'] = args;
assert(
  args.length <= 3 && [source, codex, mx].every((path) => path?.startsWith('/')),
  'Use absolute executable and repository paths.',
);
const lab = fs.realpathSync(fs.mkdtempSync('/tmp/mx-codex-owner-live.'));
console.log(lab);
const pkg = lab + '/runtime',
  home = lab + '/home',
  provider = lab + '/codex-home',
  cfg = lab + '/config',
  state = home + '/state';
const binary = pkg + '/target/release/mx',
  launcher = lab + '/bin/multplx';
for (const path of [
  pkg + '/target/release',
  home + '/data',
  home + '/config',
  home + '/projects',
  provider,
  state,
  cfg,
  lab + '/bin',
  lab + '/user',
])
  fs.mkdirSync(path, { recursive: true });
for (const name of ['bin', 'share'])
  fs.cpSync(source + '/' + name, pkg + '/' + name, { recursive: true });
const runtimeAssets = ['.agents', 'AGENTS.md'];
for (const name of runtimeAssets)
  fs.cpSync(source + '/cli/Runtime/' + name, pkg + '/' + name, { recursive: true });
if (sourceUpgrade) {
  fs.mkdirSync(pkg + '/.codex');
  for (const file of ['config.toml', 'hooks.json'])
    fs.copyFileSync(source + '/cli/Runtime/.codex/' + file, pkg + '/.codex/' + file);
  runtimeAssets.push('.codex');
}
for (const path of [binary, launcher]) fs.copyFileSync(mx, path);
for (const path of [pkg + '/.multplx-config', lab + '/bin/.multplx-config'])
  fs.writeFileSync(path, cfg + '\n');
if (!sourceUpgrade) fs.writeFileSync(pkg + '/.multplx-release', '0.1.0\n');
fs.writeFileSync(cfg + '/root', pkg + '\n');
fs.writeFileSync(cfg + '/home', home + '\n');
fs.writeFileSync(
  lab + '/bin/codex',
  `#!/usr/bin/env python3
import json, os, sys
args=sys.argv[1:]
if "app-server" in args and "--listen" in args:
    with open(${JSON.stringify(lab + '/flags.json')}, "w") as file:
        json.dump(args[:args.index("app-server")], file)
os.execv(${JSON.stringify(codex)}, [${JSON.stringify(codex)}, *args])
`,
  { mode: 0o755 },
);
const env = {
  PATH: lab + '/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin',
  HOME: lab + '/user',
  USER: process.env.USER,
  LANG: 'C',
  CODEX_HOME: provider,
  MX_HOME: home,
  MX_NUDGE: '0',
  MX_POLL: '0.15',
  MX_SIGNAL_GRACE: '0',
  MX_HEARTBEAT: '999999',
  MX_CHECK_INTERVAL: '999999',
};

let phase = 'startup',
  phaseCount = 0;
let continueHuman, finishHuman;
const requests = [],
  completions = [];
function stream(response, items) {
  response.writeHead(200, { 'Content-Type': 'text/event-stream' });
  response.end(
    [
      { type: 'response.created', response: { id: 'r' + requests.length } },
      ...items.map((item) => ({ type: 'response.output_item.done', item })),
      {
        type: 'response.completed',
        response: {
          id: 'r' + requests.length,
          usage: { input_tokens: 0, output_tokens: 0, total_tokens: 0 },
        },
      },
    ]
      .map((item) => 'data: ' + JSON.stringify(item) + '\n\n')
      .join(''),
  );
}
function tool(response, command, approval = false) {
  const args = approval
    ? {
        cmd: command,
        sandbox_permissions: 'require_escalated',
        justification: 'Run the isolated Multplx startup digest',
      }
    : { cmd: command };
  stream(response, [
    {
      type: 'custom_tool_call',
      name: 'exec',
      call_id: 'call-' + requests.length,
      input: 'text(await tools.exec_command(' + JSON.stringify(args) + '));',
    },
  ]);
}
let receivedRequests = 0;
const server = http.createServer((request, response) => {
  receivedRequests++;
  let data = '';
  request.on('data', (c) => (data += c));
  request.on('end', () => {
    const body = JSON.parse(data);
    const prompt =
      body.input
        ?.filter((item) => item.type === 'message' && item.role === 'user')
        .at(-1)
        ?.content?.map((item) => item.text)
        .join(' ') ?? '';
    if (prompt.includes('Durable wake for home') && phase !== 'wake') {
      phase = 'wake';
      phaseCount = 0;
    }
    requests.push({ phase, data: body });
    fs.writeFileSync(lab + '/requests.json', JSON.stringify(requests, null, 2));
    if (phaseCount++ === 0 && ['startup', 'embedded', 'adopt'].includes(phase))
      return tool(response, pkg + '/bin/mx-session-start.sh', phase === 'startup');
    if (phase === 'approval' && phaseCount === 1) {
      const args = {
        cmd: 'touch ' + lab + '/should-not-be-written',
        sandbox_permissions: 'require_escalated',
        justification: 'Isolated approval routing test',
      };
      return stream(response, [
        {
          type: 'custom_tool_call',
          name: 'exec',
          call_id: 'approval',
          input: 'text(await tools.exec_command(' + JSON.stringify(args) + '));',
        },
      ]);
    }
    const handle = binary + ' wake claim > /dev/null; ' + binary +
      ' wake list --unfinished > ' + lab + '/wake.claim; python3 ' +
      lab + '/handle.py ' + lab + '/wake.claim ' + binary;
    if (phase === 'human-drain' && phaseCount === 1) {
      continueHuman = () => tool(response, handle);
      return;
    }
    if (phase === 'human-drain' && phaseCount === 2) {
      finishHuman = () => stream(response, [{
        type: 'message',
        role: 'assistant',
        id: 'm' + requests.length,
        content: [{ type: 'output_text', text: 'Fixture human drain' }],
      }]);
      return;
    }
    if (phase === 'wake' && phaseCount === 1) return tool(response, handle);
    completions.push(phase);
    stream(response, [
      {
        type: 'message',
        role: 'assistant',
        id: 'm' + requests.length,
        content: [{ type: 'output_text', text: 'Fixture ' + phase }],
      },
    ]);
  });
});
await new Promise((r) => server.listen(0, '127.0.0.1', r));
fs.writeFileSync(
  provider + '/config.toml',
  `model="gpt-6.2-sol"
model_provider="fixture"
approval_policy="never"
sandbox_mode="danger-full-access"
[features]
daemon_auto_start=false
[model_providers.fixture]
name="Fixture"
base_url="http://127.0.0.1:${server.address().port}/v1"
wire_api="responses"
requires_openai_auth=false
[projects.'${pkg}']
trust_level="trusted"
`,
);
fs.writeFileSync(
  lab + '/handle.py',
  `import json, subprocess, sys
items=[json.loads(line) for line in open(sys.argv[1]) if line.strip()]
for row in items:
    event=row['event_id']
    subprocess.run([sys.argv[2],'wake','disposition',event,'handled','--detail','isolated synthetic model handled this wake'],check=True)
    subprocess.run([sys.argv[2],'wake','ack',event],check=True)
`,
);
const run = (executable, args, opts = {}) =>
  spawnSync(executable, args, { env, cwd: home, encoding: 'utf8', timeout: 20000, ...opts });
const main = (...args) => run(launcher, ['chat', 'codex', ...args]);
const log = fs.openSync(lab + '/process.log', 'a');
const children = new Set();
function start(executable, args, opts = {}) {
  const child = spawn(executable, args, { env, cwd: home, stdio: ['ignore', log, log], ...opts });
  children.add(child);
  child.on('exit', () => children.delete(child));
  return child;
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function wait(test, name) {
  for (let i = 0; i < 500; i++) {
    if (test()) return;
    await sleep(35);
  }
  throw Error('timed out: ' + name + ' ' + fs.readFileSync(lab + '/process.log', 'utf8'));
}
const ready = () => JSON.parse(fs.readFileSync(state + '/.codex-idle-hook-ready.json'));
const readMaybe = (path) => (fs.existsSync(path) ? fs.readFileSync(path, 'utf8') : '');

function rpcStdio(args) {
  const child = start(codex, args, { cwd: pkg, stdio: ['pipe', 'pipe', log] });
  const replies = new Map();
  let id = 0;
  readline.createInterface({ input: child.stdout }).on('line', (line) => {
    const item = JSON.parse(line);
    if (replies.has(item.id)) {
      const [resolve, reject] = replies.get(item.id);
      replies.delete(item.id);
      item.error ? reject(Error(JSON.stringify(item.error))) : resolve(item.result);
    }
  });
  function write(item) {
    child.stdin.write(JSON.stringify(item) + '\n');
  }
  return {
    child,
    notify: (method) => write({ method }),
    call: (method, params = {}) =>
      new Promise((resolve, reject) => {
        const request = ++id;
        replies.set(request, [resolve, reject]);
        write({ id: request, method, params });
        setTimeout(() => {
          if (replies.delete(request)) reject(Error(method + ' timeout'));
        }, 8000).unref();
      }),
  };
}
function rpcWire(route) {
  const child = start(launcher, ['chat', 'codex', '--mx-codex-proxy', route.thread, route.socket], {
    stdio: ['pipe', 'pipe', log],
  });
  let bytes = Buffer.alloc(0),
    id = 0,
    upgraded = false,
    handshake;
  const replies = new Map(),
    events = [];
  const connected = new Promise((r) => (handshake = r));
  child.stdout.on('data', (chunk) => {
    bytes = Buffer.concat([bytes, chunk]);
    if (!upgraded) {
      const end = bytes.indexOf('\r\n\r\n');
      if (end < 0) return;
      assert.match(bytes.subarray(0, end).toString(), /^HTTP\/1\.1 101/);
      bytes = bytes.subarray(end + 4);
      upgraded = true;
      handshake();
    }
    while (bytes.length >= 2) {
      let start = 2,
        n = bytes[1] & 127;
      if (n === 126) {
        if (bytes.length < 4) return;
        n = bytes.readUInt16BE(2);
        start = 4;
      }
      if (n === 127) {
        if (bytes.length < 10) return;
        n = Number(bytes.readBigUInt64BE(2));
        start = 10;
      }
      if (bytes.length < start + n) return;
      const [opcode, body] = [bytes[0] & 15, bytes.subarray(start, start + n)];
      bytes = bytes.subarray(start + n);
      if (opcode !== 1) continue;
      const value = JSON.parse(body.toString());
      if (replies.has(value.id)) {
        const p = replies.get(value.id);
        replies.delete(value.id);
        value.error ? p[1](Error(JSON.stringify(value.error))) : p[0](value.result);
      } else events.push(value);
    }
  });
  child.stdin.write(
    'GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: ' +
      crypto.randomBytes(16).toString('base64') +
      '\r\n\r\n',
  );
  function write(value) {
    const body = Buffer.from(JSON.stringify(value));
    const mask = crypto.randomBytes(4);
    const header =
      body.length < 126
        ? Buffer.from([129, 128 + body.length])
        : Buffer.from([129, 254, body.length >> 8, body.length & 255]);
    const masked = Buffer.from(body.map((value, index) => value ^ mask[index % 4]));
    child.stdin.write(Buffer.concat([header, mask, masked]));
  }
  return {
    child,
    events,
    connected,
    reply: (id, result) => write({ id, result }),
    notify: (method) => write({ method }),
    call: (method, params = {}) =>
      new Promise((resolve, reject) => {
        const request = ++id;
        replies.set(request, [resolve, reject]);
        write({ id: request, method, params });
        setTimeout(() => {
          if (replies.delete(request)) reject(Error(method + ' timeout'));
        }, 8000).unref();
      }),
  };
}
const init = {
  clientInfo: { name: 'isolated-multplx-test', version: '1' },
  capabilities: { experimentalApi: true, requiredHumanApproval: true },
};
const tmux = (...args) => run('tmux', ['-S', lab + '/tmux.sock', ...args]);
function terminate(route) {
  try {
    process.kill(route.owner.pid, 'SIGTERM');
  } catch {}
}

async function verifySourceUpgrade() {
  async function launch(name, cwd, thread) {
    phase = name;
    phaseCount = 0;
    const owner = start(launcher, ['chat', 'codex', '--mx-app-server', ...(thread ? [thread] : [])]);
    await wait(() => completions.includes(name) || !children.has(owner), name);
    assert(completions.includes(name), readMaybe(lab + '/process.log').slice(-500));
    const route = ready();
    assert.equal(route.cwd, cwd);
    if (thread) assert.equal(route.thread, thread);
    const input = JSON.stringify(requests.find((r) => r.phase === name).data.input);
    assert(input.includes('fixture-operating-contract'), 'missing runtime instructions');
    assert(!input.includes('fixture-contributor-guide'), 'inherited the developer AGENTS.md');
    // The HTTP response precedes the provider's turn-completed event.
    await wait(() => {
      const stop = main('--mx-codex-stop', route.thread, route.socket);
      if (stop.status === 3 && stop.stderr.includes('active turn')) return false;
      assert.equal(stop.status, 0, stop.stderr);
      return true;
    }, 'idle owner');
    await wait(() => !children.has(owner), 'owner exit');
    return route.thread;
  }

  fs.appendFileSync(pkg + '/AGENTS.md', '\nfixture-operating-contract\n');
  const thread = await launch('before-move', pkg);
  const runtime = pkg + '/cli/Runtime';
  fs.mkdirSync(runtime, { recursive: true });
  for (const name of runtimeAssets) fs.renameSync(pkg + '/' + name, runtime + '/' + name);
  for (const name of ['bin', 'share']) fs.symlinkSync('../../' + name, runtime + '/' + name);
  fs.writeFileSync(pkg + '/AGENTS.md', 'fixture-contributor-guide\n');
  await launch('after-move', runtime, thread);
  // Moving the same inputs keeps the previous approval. Updating even one
  // hook input must require native review before resuming that same thread.
  fs.appendFileSync(pkg + '/bin/mx-turnend-guard.sh', '\n# fixture upgrade\n');
  await reviewFixtureHooks(runtime, thread);
  await launch('changed-hooks', runtime, thread);
  await launch('new-source-thread', runtime);
  console.log('Verified thread continuity, native hook review and instruction isolation across a source upgrade.');
}

// Exercise native review only in this fixture's isolated CODEX_HOME. No model
// request may be sent while the changed hook bundle awaits approval.
async function reviewFixtureHooks(cwd, ...resume) {
  // Keep the local HTTP listener responsive while the launcher runs, including
  // requests whose bodies have not finished arriving when it exits.
  const before = receivedRequests;
  const rejected = start(launcher, ['chat', 'codex', '--mx-app-server', ...resume], {
    stdio: ['ignore', log, 'pipe'],
    timeout: 20000,
  });
  let stderr = '';
  rejected.stderr.setEncoding('utf8').on('data', (chunk) => (stderr += chunk));
  const [status] = await once(rejected, 'close');
  assert.equal(status, 2, stderr);
  assert.match(stderr, /need native review/);
  const flags = JSON.parse(fs.readFileSync(lab + '/flags.json'));
  const preflight = rpcStdio([...flags, 'app-server', '--listen', 'stdio://']);
  await preflight.call('initialize', init);
  preflight.notify('initialized');
  const hooks = (await preflight.call('hooks/list', { cwds: [cwd] })).data[0].hooks;
  const trusted = Object.fromEntries(
    hooks
      .filter((h) => h.source === 'sessionFlags')
      .map((h) => [h.key, { trusted_hash: h.currentHash }]),
  );
  assert(Object.keys(trusted).length >= 6);
  assert.equal(receivedRequests, before, 'request received before hook approval');
  assert.equal(requests.length, before, 'model input received before hook approval');
  await preflight.call('config/value/write', {
    keyPath: 'hooks.state',
    value: trusted,
    mergeStrategy: 'replace',
  });
  await preflight.call('config/value/write', {
    keyPath: 'approval_policy',
    value: 'on-request',
    mergeStrategy: 'replace',
  });
  await preflight.call('config/value/write', {
    keyPath: 'sandbox_mode',
    value: 'read-only',
    mergeStrategy: 'replace',
  });
  preflight.child.kill('SIGTERM');
  assert.equal(receivedRequests, before, 'request received during hook review');
  assert.equal(requests.length, before, 'model input received during hook review');
}

async function verifyOwner() {
  if (sourceUpgrade) assert.equal(run('git', ['init', '-q', pkg]).status, 0);
  await reviewFixtureHooks(pkg);
  assert.equal(requests.length, 0);
  if (sourceUpgrade) return verifySourceUpgrade();
  const first = start(launcher, ['chat', 'codex', '--mx-app-server']);
  await wait(() => fs.existsSync(state + '/.codex-idle-hook-ready.json'), 'managed readiness');
  const firstRoute = ready();
  assert.equal(firstRoute.cwd, pkg);
  assert.equal(firstRoute.codex_home, provider);
  assert.equal(firstRoute.owner.pid, Number(fs.readFileSync(state + '/.lock', 'utf8')));
  await wait(
    () => requests.some((request) => request.phase === 'startup'),
    'managed startup first request before UI attach',
  );
  await sleep(500);
  assert(
    !completions.includes('startup'),
    'the launcher kept the startup approval pending for a human',
  );
  assert.equal(main('--mx-app-server').status, 3, 'second writer must be refused');
  const wire = rpcWire(firstRoute);
  await Promise.race([
    wire.connected,
    sleep(8000).then(() => {
      throw Error('proxy handshake timed out');
    }),
  ]);
  assert.equal((await wire.call('initialize', init)).codexHome, provider);
  wire.notify('initialized');
  assert.equal(
    (await wire.call('thread/resume', { threadId: firstRoute.thread, excludeTurns: true })).thread
      .id,
    firstRoute.thread,
  );
  await wait(
    () => wire.events.some((event) => event.method === 'item/commandExecution/requestApproval'),
    'pending startup approval replay',
  );
  const startupApproval = wire.events.find(
    (event) => event.method === 'item/commandExecution/requestApproval',
  );
  assert.equal(startupApproval.params.threadId, firstRoute.thread);
  wire.reply(startupApproval.id, { decision: 'accept' });
  await wait(
    () => completions.includes('startup'),
    'managed startup completed after user approval',
  );
  assert.equal(requests.length, 2, 'only startup and its approved tool completion reached the model');
  assert(
    fs.existsSync(state + '/.pr-check-migration-v1'),
    'approved startup command ran the digest',
  );
  await wire.call('config/value/write', {
    keyPath: 'approval_policy',
    value: 'never',
    mergeStrategy: 'replace',
  });
  await wire.call('config/value/write', {
    keyPath: 'sandbox_mode',
    value: 'danger-full-access',
    mergeStrategy: 'replace',
  });
  const duplicate = main('--mx-codex-proxy', firstRoute.thread, firstRoute.socket);
  assert.equal(duplicate.status, 3, duplicate.stderr);
  assert.match(duplicate.stderr, /another Multplx Codex frontend owns approvals/);
  wire.child.kill();
  await wait(() => !children.has(wire.child), 'proxy exit');
  assert.equal(
    tmux(
      '-f',
      '/dev/null',
      'new-session',
      '-d',
      '-s',
      'connected',
      '-c',
      home,
      '-x',
      '105',
      '-y',
      '30',
      '--',
      launcher,
      'chat',
      'codex',
      '--mx-codex-console',
    ).status,
    0,
  );
  await wait(
    () => tmux('capture-pane', '-p', '-t', 'connected').stdout?.includes('Fixture startup'),
    'exact remote TUI',
  );
  tmux('send-keys', '-t', 'connected', 'C-d');
  await wait(() => tmux('has-session', '-t', 'connected').status !== 0, 'TUI exit');
  const reconnect = rpcWire(firstRoute);
  await reconnect.connected;
  await reconnect.call('initialize', init);
  reconnect.notify('initialized');
  const replay = await reconnect.call('thread/resume', {
    threadId: firstRoute.thread,
    excludeTurns: false,
  });
  assert.equal(replay.thread.id, firstRoute.thread);
  await reconnect.call('thread/settings/update', {
    threadId: firstRoute.thread,
    approvalPolicy: 'on-request',
    approvalsReviewer: 'user',
    permissions: ':read-only',
  });
  phase = 'approval';
  phaseCount = 0;
  await reconnect.call('turn/start', {
    threadId: firstRoute.thread,
    input: [{ type: 'text', text: 'Isolated rejected approval' }],
  });
  await wait(
    () =>
      reconnect.events.some((event) => event.method === 'item/commandExecution/requestApproval'),
    'approval routing to single frontend',
  );
  const approval = reconnect.events.find(
    (event) => event.method === 'item/commandExecution/requestApproval',
  );
  assert.equal(approval.params.threadId, firstRoute.thread);
  reconnect.reply(approval.id, { decision: 'decline' });
  await wait(() => completions.includes('approval'), 'declined approval completes');
  assert(!fs.existsSync(lab + '/should-not-be-written'), 'declined tool cannot write');
  reconnect.child.kill();
  terminate(firstRoute);
  await wait(() => !children.has(first), 'old provider exit');

  phase = 'foreign';
  phaseCount = 0;
  const alien = rpcStdio(['app-server', '--listen', 'stdio://']);
  await alien.call('initialize', init);
  alien.notify('initialized');
  const otherWorkspace = lab + '/not-the-runtime';
  fs.mkdirSync(otherWorkspace);
  const other = (await alien.call('thread/start', { cwd: otherWorkspace })).thread.id;
  await alien.call('turn/start', {
    threadId: other,
    input: [{ type: 'text', text: 'Save a mismatched workspace' }],
  });
  await wait(() => completions.includes('foreign'), 'cold foreign rollout');
  alien.child.kill();
  await wait(() => !children.has(alien.child), 'different workspace owner exit');
  const wrongWorkspace = main('--mx-app-server', other);
  assert.equal(wrongWorkspace.status, 2, wrongWorkspace.stderr);
  assert.match(wrongWorkspace.stderr, /thread ID or workspace differs/);

  phase = 'embedded';
  phaseCount = 0;
  assert.equal(
    tmux(
      '-f',
      '/dev/null',
      'new-session',
      '-d',
      '-s',
      'embedded',
      '-c',
      home,
      '-x',
      '105',
      '-y',
      '30',
      '--',
      launcher,
      'chat',
      'codex',
      '--no-daemon',
      'Bootstrap isolated embedded session',
    ).status,
    0,
  );
  await wait(() => completions.includes('embedded'), 'embedded startup');
  const original = ready();
  assert(!original.socket && original.thread !== firstRoute.thread);
  assert.equal(
    main('--mx-app-server', original.thread).status,
    3,
    'live embedded writer remains owner',
  );
  tmux('send-keys', '-t', 'embedded', 'C-d');
  await wait(() => tmux('has-session', '-t', 'embedded').status !== 0, 'embedded owner exit');
  const queued = run(
    'bash',
    [
      '-c',
      '. "$1"; mx_wake_append signal fixture-unique "Pending handoff test"',
      '_',
      pkg + '/bin/mx-wake-lib.sh',
    ],
    { env: { ...env, MX_ROOT_OVERRIDE: pkg, MX_STATE_OVERRIDE: state } },
  );
  assert.equal(queued.status, 0, queued.stderr);
  assert(fs.readFileSync(state + '/.wake-queue', 'utf8').includes('fixture-unique'));
  phase = 'adopt';
  phaseCount = 0;
  const adopted = start(launcher, ['chat', 'codex', '--mx-app-server', original.thread]);
  await wait(() => {
    try {
      return ready().thread === original.thread && !!ready().socket;
    } catch {
      return false;
    }
  }, 'same thread adopted');
  const adoptedRoute = ready();
  assert.equal(adoptedRoute.thread, original.thread);
  assert.notEqual(adoptedRoute.owner.pid, original.owner.pid);
  await wait(() => completions.includes('adopt'), 'adoption startup');
  await wait(() => completions.includes('wake'), 'pending wake delivered');
  const submission = state + '/.codex-idle-submission.json';
  const settled = () =>
    !fs.existsSync(state + '/.codex-idle-uncertain.json') &&
    !fs.existsSync(submission) &&
    !fs.existsSync(state + '/.codex-idle-failure');
  await wait(settled, 'settled native wake receipt');
  assert.equal(
    requests.filter((request) => request.phase === 'wake').length,
    2,
    'one wake turn plus tool completion',
  );
  const later = run(binary, ['wake', 'list', '--unfinished'], {
    env: { ...env, MX_ROOT_OVERRIDE: pkg, MX_STATE_OVERRIDE: state },
  });
  assert.equal(later.status, 0, later.stderr);
  assert.equal(later.stdout.trim(), '', 'wake fully acknowledged');
  const wakeRequests = requests.length;
  await sleep(1500);
  assert.equal(requests.length, wakeRequests, 'no duplicate model wake');
  const diagnosticEnv = { ...env, MX_ROOT_OVERRIDE: pkg, MX_STATE_OVERRIDE: state };
  const publish = (key) => {
    const result = run('bash', [
      '-c', '. "$1"; mx_wake_append signal "$2" "Independent fixture wake"',
      '_', pkg + '/bin/mx-wake-lib.sh', key,
    ], { env: diagnosticEnv });
    assert.equal(result.status, 0, result.stderr);
  };
  phase = 'second-managed-wake';
  phaseCount = 0;
  publish('fixture-independent-2');
  await wait(() => completions.filter((name) => name === 'wake').length === 2,
    'second independent managed wake');
  await wait(settled, 'second native receipt retired');

  const drain = rpcWire(adoptedRoute);
  await drain.connected;
  await drain.call('initialize', init);
  drain.notify('initialized');
  await drain.call('thread/resume', { threadId: adoptedRoute.thread, excludeTurns: true });
  phase = 'human-drain';
  phaseCount = 0;
  const params = { threadId: adoptedRoute.thread };
  const { turn } = await drain.call('turn/start', {
    ...params, input: [{ type: 'text', text: 'Human turn handles canonical wake' }],
  });
  await wait(() => !!continueHuman, 'human turn held open before claiming wakes');
  publish('fixture-handled-by-human');
  const stagedWake = readMaybe(state + '/.wake-queue')
    .split('\n')
    .map((line) => line.split('\t'))
    .find((row) => row[3] === 'fixture-handled-by-human');
  assert(stagedWake, 'canonical wake staged while the human turn is held');
  const expectedReceipt = adoptedRoute.thread + ':' + stagedWake[1] + ':0';
  const receipt = () => JSON.parse(readMaybe(submission) || 'null');
  await wait(() => receipt()?.wakes.includes(expectedReceipt),
    'exact native wake staged during human turn');
  const nativeId = receipt().submission_id;
  const unrelated = await drain.call('thread/queue/add', {
    ...params,
    clientUserMessageId: crypto.randomUUID(),
    input: [{ type: 'text', text: 'Unrelated queued human input', textElements: [] }],
  });
  const nativeQueue = async () =>
    (await drain.call('thread/queue/list', params)).data.map((entry) => entry.id);
  assert((await nativeQueue()).includes(nativeId));
  continueHuman();
  await wait(() => !!finishHuman, 'human turn acknowledged wake and remains active');
  await wait(settled, 'only exact staged wake retired');
  assert.deepEqual(await nativeQueue(), [unrelated.queuedSubmission.id]);
  assert(!drain.events.some(({method, params}) =>
    method === 'turn/completed' && params.turn.id === turn.id));
  assert.equal(completions.filter((name) => name === 'wake').length, 2);
  phase = 'unrelated-human';
  phaseCount = 0;
  const resumeIndex = drain.events.length;
  finishHuman();
  await wait(() => completions.includes('unrelated-human'), 'unrelated human input ran');
  // The mock response ends before Codex finishes its Stop hooks. Retain the
  // frontend until the queued turn itself succeeds and the queue is empty.
  await wait(() => drain.events.slice(resumeIndex).some(({ method, params }) =>
    method === 'turn/completed' && params.threadId === adoptedRoute.thread &&
    params.turn.id !== turn.id && params.turn.status === 'completed'),
    'queued human turn completed in Codex');
  assert.deepEqual(await nativeQueue(), []);
  drain.child.kill();
  await wait(() => !children.has(drain.child), 'staged receipt frontend exit');
  const wrongStop = main('--mx-codex-stop', adoptedRoute.thread, firstRoute.socket);
  assert.equal(wrongStop.status, 3, wrongStop.stderr);
  assert.match(wrongStop.stderr, /route was replaced/);
  const stopped = main('--mx-codex-stop', adoptedRoute.thread, adoptedRoute.socket);
  assert.equal(stopped.status, 0, stopped.stderr);
  await wait(() => !children.has(adopted), 'new provider exit');
  await sleep(300);
  assert(!fs.existsSync(state + '/.codex-managed.json'), 'stop retired the managed route');
  assert(
    !fs.existsSync(state + '/.codex-idle-failure'),
    'normal stop produced no spurious wake failure',
  );
  assert.equal(
    run(binary, ['wake', 'list', '--unfinished'], {
      env: { ...env, MX_ROOT_OVERRIDE: pkg, MX_STATE_OVERRIDE: state },
    }).stdout.trim(),
    '',
  );
  fs.writeFileSync(
    lab + '/success.json',
    JSON.stringify(
      { firstRoute, original, adoptedRoute, phases: completions, wakeRequests },
      null,
      2,
    ),
  );
  console.log('managed live evidence ' + lab + '/success.json');
}

try {
  await verifyOwner();
} catch (error) {
  console.error(error.stack);
  console.error(readMaybe(state + '/.codex-managed-start-error'));
  if (fs.existsSync(state + '/.codex-managed.json'))
    terminate(JSON.parse(readMaybe(state + '/.codex-managed.json')));
  process.exitCode = 1;
} finally {
  tmux('kill-server');
  for (const child of children) child.kill('SIGTERM');
  server.close();
  server.closeAllConnections();
}
