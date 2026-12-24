const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');

const source = fs.readFileSync(path.join(__dirname,
  '../../Sources/CodexDashboard/Resources/Dashboard/Core/codex-ui-contracts.js'), 'utf8');

test('Scheduled combines the inbox and unread sidebar chats without reviving stale IDs', async () => {
  const run = threadId => ({ threadId, automationName: 'Review' });
  const data = {
    unreadRunCounts: { unreadRuns: [{ ...run('both'), automationId: 'a' }] },
    recentRuns: ['both', 'chat', 'read', 'hidden'].map(run),
  };
  const scope = {
    scope: { __scopeBrand: 'AppScope' },
    queryClient: { getQueryData: () => data },
    get: () => ({ allSidebarThreadKeys: ['local:both', 'local:chat', 'local:read'] }),
  };
  const sidebar = { __reactFiber$test: { updateQueue: { memoCache: { data: [[scope]] } } } };
  const reads = [];
  let requests = 0;
  const unread = new Set(['local:both', 'local:chat', 'local:hidden']);
  const client = {
    async readHistory({ threadId }) {
      requests++;
      if (threadId === 'chat') throw Error('Missing preview');
      return { items: [{ threadId, createdAt: 100, description: 'Ready' }] };
    },
    setInboxItemReadState: ({ threadId }, read) => reads.push([threadId, read]),
  };
  const factories = {
    history: () => ({
      key: ['vscode', 'inbox-items', 'sidebar'],
      items: options => client.readHistory(options),
      ids: () => client.readHistoryThreadIds(),
      runs: () => client.readSidebarRuns(),
    }),
    sidebar: () => ({ selector: { cache: 'cached' }, allSidebarThreadKeys: [], pinnedBeforeThreadId: null }),
    threads: () => ({
      startupUnread: false,
      isUnread: (_, key) => ({ byKey: unread }).byKey.has(key)?unread.has(key):false,
    }),
    actions: () => ({
      setRead: (_, ref, read) => client.setInboxItemReadState(ref, read),
    }),
  };
  const runtime = id => factories[id]();
  runtime.m = factories;
  const host = vm.runInNewContext(source + '\nloadCodexRendererRuntime = async () => runtime; codexUIContracts',
    { runtime, domUtils: {}, document: { querySelector: () => sidebar } });
  const rows = await host.scheduledNotifications(new Map());
  assert.deepEqual(Array.from(rows, row => [row.id, row.inbox, row.preview]),
    [['both', true, 'Ready'], ['chat', false, 'Unread chat']]);
  assert.equal(rows[0].unreadChat, true);
  const previous = new Map(rows.map(row => [row.id, row]));
  await host.scheduledNotifications(previous);
  assert.equal(requests, 2);
  assert.deepEqual(reads, []);
  host.markScheduledRead('both');
  assert.deepEqual(reads, [['both', true]]);
  data.unreadRunCounts.unreadRuns = [];
  unread.clear();
  assert.equal((await host.scheduledNotifications(previous)).length, 0);
});
