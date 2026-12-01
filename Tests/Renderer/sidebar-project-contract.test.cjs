const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');

const source = fs.readFileSync(path.join(__dirname,
  '../../Sources/CodexDashboard/Resources/Dashboard/Core/codex-ui-contracts.js'), 'utf8');

// Minimal nodes exercise contract data and mutation records without a browser.
class ProjectNode {
  constructor(attributes = {}, children = []) {
    this.attributes = attributes;
    this.children = children;
  }
  getAttribute(name) { return this.attributes[name] ?? null; }
  matches(selector) {
    return [...selector.matchAll(/\[([^\]]+)\]/g)]
      .every(([, attribute]) => Object.hasOwn(this.attributes, attribute));
  }
  querySelector(selector) {
    return this.children.find(child => child.matches(selector) || child.querySelector(selector)) || null;
  }
}
const contract = vm.runInNewContext(`${source}\ncodexUIContracts.sidebarProjects`, {
  domUtils: {}, Element: ProjectNode,
});

const projectRow = () => new ProjectNode({
  'data-app-action-sidebar-project-row': '',
  'data-app-action-sidebar-project-id': 'project-1',
  'data-app-action-sidebar-project-label': 'Example',
});

test('sidebar project metadata and observed attributes share the host contract', () => {
  const row = projectRow();
  assert.equal(row.matches(contract.selector), true);
  assert.deepEqual({ ...contract.metadata(null) }, { id: '', name: '' });
  assert.deepEqual({ ...contract.metadata(row) }, { id: 'project-1', name: 'Example' });
  for (const attribute of Object.keys(row.attributes)) {
    assert.equal(contract.observedAttributes.includes(attribute), true);
    assert.equal(contract.changedIn([{ type: 'attributes', target: row, attributeName: attribute }]), true);
  }
});

test('project changes recognise nested insertions, removals, and new row markers', () => {
  const wrapper = new ProjectNode({}, [projectRow()]);
  for (const [addedNodes, removedNodes] of [[[wrapper], []], [[], [wrapper]]]) {
    assert.equal(contract.changedIn([{ type: 'childList', addedNodes, removedNodes }]), true);
  }
  assert.equal(contract.changedIn([{
    type: 'attributes', target: new ProjectNode(), attributeName: 'data-app-action-sidebar-project-row',
  }]), true);
  assert.equal(contract.changedIn([{
    type: 'childList', addedNodes: [new ProjectNode()], removedNodes: [],
  }]), false);
  assert.equal(contract.changedIn([{
    type: 'attributes', target: new ProjectNode(), attributeName: 'class',
  }]), false);
});

test('dashboard lifecycle observes project and thread changes on one sidebar and rebinds it', () => {
  const lifecycleSource = fs.readFileSync(path.join(__dirname,
    '../../Sources/CodexDashboard/Resources/Dashboard/Core/dashboard-lifecycle.js'), 'utf8');
  const node = () => ({ isConnected: true, getBoundingClientRect: () => ({ left: 0, right: 0 }) });
  const firstSidebar = node();
  let sidebar = firstSidebar;
  const pageHost = node();
  const observers = [];
  const deliveries = [];
  const syncs = [];
  const events = { addEventListener() {}, removeEventListener() {} };
  const lifecycle = vm.runInNewContext(
    `${source}\n${lifecycleSource}\ncreateDashboardLifecycle(hooks)`, {
      domUtils: {},
      codexHost: { sidebar: () => sidebar, pageHost: () => pageHost },
      dashboardElements: { elementIDs: { style: 'dashboard-style' } },
      document: {
        ...events,
        body: {},
        querySelectorAll: () => [],
        getElementById: () => ({ remove() {} }),
        documentElement: { style: { setProperty() {}, removeProperty() {} }, classList: { remove() {} } },
      },
      window: events,
      MutationObserver: class {
        constructor(callback) { this.callback = callback; observers.push(this); }
        observe(target, options) { this.target = target; this.options = options; }
        disconnect() { this.target = undefined; }
      },
      requestAnimationFrame: () => 1,
      cancelAnimationFrame() {},
      hooks: {
        pages: [], mountPages() {}, mountFeatures() {}, destroyFeatures() {},
        syncUsageLimitSidebarMarkers() {},
        syncSidebarProjects: (root, changed) => syncs.push([root, changed]),
        sidebarProjectsChanged: (records, threadsChanged) => deliveries.push([records, threadsChanged]),
      },
    });
  assert.equal(lifecycle.ensureMounted(), true);
  const [observer] = observers.filter(item => item.target === firstSidebar);
  assert.equal(observers.filter(item => item.target === firstSidebar).length, 1);
  const projectAttribute = 'data-app-action-sidebar-project-id';
  const threadAttribute = 'data-app-action-sidebar-thread-id';
  assert.ok(observer.options.attributeFilter.includes(projectAttribute));
  assert.ok(observer.options.attributeFilter.includes(threadAttribute));
  for (const [attributeName, threadsChanged] of [[projectAttribute, false], [threadAttribute, true]]) {
    const records = [{ type: 'attributes', attributeName }];
    observer.callback(records);
    assert.deepEqual(deliveries.at(-1), [records, threadsChanged]);
  }
  lifecycle.ensureMounted();
  sidebar = node();
  lifecycle.ensureMounted();
  assert.deepEqual(syncs, [[firstSidebar, true], [firstSidebar, false], [sidebar, true]]);
  assert.equal(observer.target, sidebar);
  assert.equal(observers.filter(item => item.target === firstSidebar).length, 0);
  lifecycle.destroy();
  assert.equal(observer.target, undefined);
});

test('navigation mounts beside the global New chat button even when a project button comes first', () => {
  const hostSource = fs.readFileSync(path.join(__dirname,
    '../../Sources/CodexDashboard/Resources/Dashboard/Core/codex-host.js'), 'utf8');
  const projectButton = { textContent: 'New chat' };
  const navigation = { querySelectorAll: () => [projectButton, globalButton] };
  const globalButton = {
    textContent: 'New chat',
    parentElement: navigation,
    closest: selector => selector === '.sidebar-item' ? globalButton : null,
  };
  navigation.closest = () => null;
  navigation.matches = () => false;
  const host = vm.runInNewContext(`${hostSource}\ncodexHost`, {
    codexUIContracts: {
      navigation: () => navigation,
      sidebarProjects: { containingRow: button => button === projectButton },
      sidebarThreads: { selector: '[data-app-action-sidebar-thread-id]' },
    },
  });
  assert.equal(host.navigationInsertionPoint().element, globalButton);
  assert.equal(host.navigationInsertionPoint().insertAfter, true);
});

test('recency ordering uses the full Projects list and falls back to snapshots when the host lookup is unavailable', async () => {
  const recencySource = fs.readFileSync(path.join(__dirname,
    '../../Sources/CodexDashboard/Resources/Dashboard/Sidebar/project-recency.js'), 'utf8');
  const pinnedRow = projectRow();
  pinnedRow.__reactFiber$test = { memoizedProps: {
    threadContainerId: 'pinned', mode: 'project', keys: ['codex:project:pinned'],
    onOrderChange: () => assert.fail('Pinned projects are ordered separately'),
  } };
  const projectsRow = projectRow();
  const keys = ['codex:project:first', 'chatgpt:project:remote', 'codex:project:hidden'];
  const orders = [];
  projectsRow.__reactFiber$test = {
    memoizedProps: {
      threadContainerId: 'projects', mode: 'project', keys,
      projectByKey: new Map([
        ['codex:project:hidden', { group: { threadKeys: ['local:hidden-chat'] } }],
      ]),
      onOrderChange: order => orders.push([...order]),
    },
    memoizedState: { memoizedState: { current: { scope: { __scopeBrand: 'AppScope' }, get() {} } } },
  };
  const sidebar = { querySelectorAll: () => [pinnedRow, projectsRow] };
  const recency = vm.runInNewContext(`${source}\n${recencySource}\nsidebarProjectRecency`, {
    domUtils: {}, document: { scripts: [] },
    SORT_SIDEBAR_PROJECTS_BY_RECENCY: true,
  });
  recency.syncSidebar(sidebar);
  recency.applyThreads([
    { id: 'first-chat', projectID: 'first', recencyEpochMillis: 10 },
    { id: 'hidden-chat', projectID: 'app-server-alias', recencyEpochMillis: 20 },
  ]);
  assert.deepEqual(orders, []);
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(orders, [['codex:project:hidden', 'chatgpt:project:remote', 'codex:project:first']]);
  recency.destroy();
});
