const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');

const coreSource = name => fs.readFileSync(path.join(__dirname,
  '../../Sources/CodexDashboard/Resources/Dashboard/Core', name + '.js'), 'utf8');

function fixture({
  failPush = false, switchProject = false, leaveDuringBranchCheck = false, diffResponses = [],
  statusSummary = { type: 'success', stagedCount: 0, unstagedCount: 0, untrackedCount: 0 },
  aheadSummary = { commitsAhead: 0 },
} = {}) {
  const workerCalls = [];
  const rpcCalls = [];
  const notifications = new Set();
  let current = true;
  let diffRequestCount = 0;
  let branchRequestCount = 0;
  const source = ['git-worker', 'git-status', 'project-git-actions'].map(coreSource).join('\n');
  const { createGitWorker, createProjectGitActions } = vm.runInNewContext(
    source + '\n({ createGitWorker, createProjectGitActions })', {
    AbortController,
    setTimeout, clearTimeout, setInterval, clearInterval,
    domUtils: { delay: () => Promise.resolve() },
    window: {
      addEventListener(type, listener) { if (type === 'message') notifications.add(listener); },
      removeEventListener(type, listener) { if (type === 'message') notifications.delete(listener); },
      electronBridge: { connectGitWorker() {} },
    },
  });
  const gitWorker = createGitWorker(() => ({
    request({ method, params }) {
      workerCalls.push({ method, params });
      let value;
      switch (method) {
        case 'current-branch':
          branchRequestCount++;
          if (leaveDuringBranchCheck && branchRequestCount === 2) current = false;
          value = { branch: 'main', isDetached: false };
          break;
        case 'git-context': value = { remotes: [{ name: 'origin' }] }; break;
        case 'commit-message-diff':
          value = diffResponses[diffRequestCount++] ?? { type: 'success', unifiedDiff: '+Added a change' };
          break;
        case 'review-summary': value = { type: 'success', files: [{ path: 'app.js' }] }; break;
        case 'commit': value = { status: 'success', commitSha: 'abc' }; break;
        case 'upstream-branch': value = { branch: 'main', upstream: { branch: 'origin/main' } }; break;
        case 'push': value = failPush
          ? { status: 'error', execOutput: { output: 'Rejected by remote' } } : { status: 'success' }; break;
        case 'status-summary': value = statusSummary; break;
        case 'branch-ahead-count': value = aheadSummary; break;
        default: throw new Error('Unexpected worker method ' + method);
      }
      return Promise.resolve(value);
    },
  }));
  const actions = createProjectGitActions({
    gitWorker,
    async requestRPC({ method, params }) {
      rpcCalls.push({ method, params });
      let result;
      switch (method) {
        case 'thread/start': result = { thread: { id: 'temporary' } }; break;
        case 'turn/start':
          if (switchProject) current = false;
          else {
            // Results can arrive before the turn/start acknowledgement.
            for (const [method, details] of [
              ['turn/started', { turn: { id: 'turn' } }],
              ['item/completed', { turnId: 'turn', item: { type: 'agentMessage', text: '{"message":"Update application behavior"}' } }],
              ['turn/completed', { turn: { id: 'turn', status: 'completed' } }],
            ]) {
              for (const listener of notifications) listener({
                data: { type: 'mcp-notification', hostId: 'local', method,
                  params: { threadId: 'temporary', ...details } },
              });
            }
          }
          result = { turn: { id: 'turn' } }; break;
        case 'thread/unsubscribe':
        case 'turn/interrupt': result = {}; break;
        default: throw new Error('Unexpected RPC method ' + method);
      }
      return JSON.stringify({ result });
    },
  });
  function destroy() {
    actions.destroy();
    gitWorker.destroy();
  }
  return { actions, destroy, workerCalls, rpcCalls, notifications, options: { isCurrent: () => current, report() {} } };
}

test('Git worker shares client lookup and aborts only cancelled or timed out requests', async () => {
  const requests = [];
  let lookups = 0;
  const createGitWorker = vm.runInNewContext(coreSource('git-worker') + '\ncreateGitWorker', {
    AbortController, setTimeout, clearTimeout,
    window: { electronBridge: { connectGitWorker() {} } },
  });
  const worker = createGitWorker(() => {
    lookups++;
    return { request(input) {
      return new Promise(resolve => requests.push({ ...input, resolve }));
    } };
  });
  const options = { operationSource: 'test', timeout: 2000, timeoutMessage: 'Timed out' };
  const nextTask = () => new Promise(resolve => setImmediate(resolve));
  try {
    let receivedRemote = false;
    const cancelBeforeDispatch = worker.send('/project', 'git-context', {}, options, () => { receivedRemote = true; });
    cancelBeforeDispatch();
    const cancel = worker.send('/project', 'git-context', {}, options, () => { receivedRemote = true; });
    const statusPromise = worker.request('/project', 'status-summary', {}, options);
    await nextTask();
    assert.equal(lookups, 1);
    assert.equal(requests.length, 2);
    const [remote, status] = requests;
    cancel();
    assert.equal(remote.signal.aborted, true);
    assert.equal(status.signal.aborted, false);
    remote.resolve({});
    status.resolve('status');
    assert.equal(await statusPromise, 'status');
    assert.equal(receivedRemote, false);

    await assert.rejects(worker.request('/project', 'git-context', {}, { ...options, timeout: 10 }), /Timed out/);
    assert.equal(requests.at(-1).signal.aborted, true);
    const pending = worker.request('/project', 'git-context', {}, options);
    await nextTask();
    worker.destroy();
    await assert.rejects(pending, /Dashboard disconnected/);
    assert.equal(requests.at(-1).signal.aborted, true);
  } finally {
    worker.destroy();
  }
});

test('Git worker discovers the current Codex client and retries a lookup after modules load', async () => {
  const modules = {};
  const requests = [];
  const runtime = id => {
    assert.equal(id, 'test-hash');
    return { x(workerID) {
      assert.equal(workerID, 'git');
      return { async request(input) { requests.push(input); return 'main'; } };
    } };
  };
  runtime.m = modules;
  const createGitWorker = vm.runInNewContext(coreSource('git-worker') + '\ncreateGitWorker', {
    AbortController, setTimeout, clearTimeout, loadCodexRendererRuntime: async () => runtime,
    window: { electronBridge: { connectGitWorker() {} } },
  });
  const worker = createGitWorker();
  const options = { operationSource: 'test', timeout: 2000, timeoutMessage: 'Timed out' };
  try {
    await assert.rejects(worker.request('/project', 'current-branch', {}, options), /Git worker is unavailable/);
    modules['test-hash'] = function () { return ['codex_desktop:git-worker-port', 'worker-request-cancel']; };
    const branch = await worker.request('/project', 'current-branch', { root: '/project' }, options);
    assert.equal(branch, 'main');
    assert.equal(requests[0].params.cwd, '/project');
    assert.equal(requests[0].params.hostConfig.id, 'local');
    assert.equal(requests[0].params.operationSource, 'test');
  } finally {
    worker.destroy();
  }
});

test('Repository status requires a successful summary and valid counts', async () => {
  for (const [type, stagedCount, commitsAhead, expected] of [
    ['success', 0, 0, 'clean'],
    ['success', 1, 0, 'uncommittedChanges'],
    ['success', 0, 1, 'unpushedCommits'],
    ['success', 1, 1, 'uncommittedChangesAndUnpushedCommits'],
    ['unexpected', 0, 0, null],
    ['success', -1, 0, null],
    ['success', 0, undefined, null],
  ]) {
    const { actions, destroy } = fixture({
      statusSummary: { type, stagedCount, unstagedCount: 0, untrackedCount: 0 },
      aheadSummary: { commitsAhead },
    });
    try {
      if (expected) assert.equal(await actions.readStatus('/project'), expected);
      else await assert.rejects(actions.readStatus('/project'), /incomplete repository status/);
    } finally { destroy(); }
  }
});

test('Commit runs directly without any native chat controls and releases its temporary session', async () => {
  const { actions, destroy, workerCalls, rpcCalls, notifications, options } = fixture();
  try {
    await actions.run('/project', 'commit', options);
    const commit = workerCalls.find(call => call.method === 'commit');
    assert.equal(commit.params.message, 'Update application behavior');
    assert.equal(commit.params.includeUnstaged, true);
    assert.equal(workerCalls.some(call => call.method === 'push'), false);
    assert.equal(rpcCalls.find(call => call.method === 'thread/start').params.ephemeral, true);
    assert.equal(rpcCalls.at(-1).method, 'thread/unsubscribe');
    assert.equal(rpcCalls.some(call => ['thread/turns/list', 'thread/items/list'].includes(call.method)), false);
    assert.equal(notifications.size, 0);
  } finally { destroy(); }
});

test('Commit & push reports a retained local commit when the push fails, without retrying writes', async () => {
  const { actions, destroy, workerCalls, options } = fixture({ failPush: true });
  try {
    await assert.rejects(actions.run('/project', 'commit-and-push', options),
      /Committed locally\. Push did not complete\. Rejected by remote/);
    assert.equal(workerCalls.filter(call => call.method === 'commit').length, 1);
    assert.equal(workerCalls.filter(call => call.method === 'push').length, 1);
    assert.equal(workerCalls.find(call => call.method === 'push').params.force, false);
    assert.equal(actions.isRunning('/project'), false);
  } finally { destroy(); }
});

test('Leaving the project during message generation prevents Git writes and releases the session', async () => {
  const { actions, destroy, workerCalls, rpcCalls, options } = fixture({ switchProject: true });
  try {
    await assert.rejects(actions.run('/project', 'commit', options), /selected project changed/);
    assert.equal(workerCalls.some(call => ['commit', 'push'].includes(call.method)), false);
    assert.equal(rpcCalls.some(call => call.method === 'turn/interrupt'), true);
    assert.equal(rpcCalls.at(-1).method, 'thread/unsubscribe');
  } finally { destroy(); }
});

test('Leaving the project during the final branch check prevents Git writes', async () => {
  for (const action of ['commit', 'commit-and-push']) {
    const { actions, destroy, workerCalls, options } = fixture({ leaveDuringBranchCheck: true });
    try {
      await assert.rejects(actions.run('/project', action, options), /selected project changed/);
      assert.equal(workerCalls.filter(call => call.method === 'current-branch').length, 2);
      assert.equal(workerCalls.some(call => ['commit', 'push'].includes(call.method)), false);
    } finally { destroy(); }
  }
});

for (const action of ['commit', 'commit-and-push']) {
  for (const stage of ['initial', 'verification']) {
    test(`${action} stops when the ${stage} diff is too large to verify`, async () => {
      const tooLarge = { type: 'error', error: { type: 'diff-too-large' } };
      const diffResponses = stage === 'initial'
        ? [tooLarge, tooLarge]
        : [{ type: 'success', unifiedDiff: '+Added a change' }, tooLarge];
      const { actions, destroy, workerCalls, rpcCalls, notifications, options } = fixture({ diffResponses });
      try {
        await assert.rejects(actions.run('/project', action, options), /diff is too large to verify/i);
        assert.equal(workerCalls.some(call => ['commit', 'push'].includes(call.method)), false);
        assert.equal(actions.isRunning('/project'), false);
        assert.equal(notifications.size, 0);
        if (stage === 'initial') assert.equal(rpcCalls.length, 0);
        else assert.equal(rpcCalls.at(-1).method, 'thread/unsubscribe');
      } finally { destroy(); }
    });
  }
}

test('Commit rejects a successful response without diff content', async () => {
  const { actions, destroy, workerCalls, options } = fixture({ diffResponses: [{ type: 'success' }, { type: 'success' }] });
  try {
    await assert.rejects(actions.run('/project', 'commit', options), /did not provide a diff/i);
    assert.equal(workerCalls.some(call => call.method === 'commit'), false);
  } finally { destroy(); }
});
