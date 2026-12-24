const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');

const resource = name => fs.readFileSync(path.join(__dirname,
  '../../Sources/CodexDashboard/Resources/Dashboard/Threads', name), 'utf8');
const query = vm.runInNewContext(`${resource('chat-overview-query.js')}\nchatOverviewQuery`);
const view = vm.runInNewContext(`${resource('chat-overview-list-view.js')}\nchatOverviewListView`, {
  chatOverviewQuery: query,
  domUtils: { escapeHTML: String },
  dashboardIcons: { render: () => '' },
});

test('Overview includes running chats before paged recent history without duplicates', () => {
  const threads = [
    { id: 'newer-idle', runState: 'idle' },
    { id: 'older-idle', runState: 'idle' },
    { id: 'oldest-running', runState: 'running' },
  ];
  const selection = query.selectThreads({ threads, filterMode: 'overview', visibleItemLimit: 1 });
  assert.deepEqual(Array.from(selection.sections.running, thread => thread.id), ['oldest-running']);
  assert.deepEqual(Array.from(selection.sections.recent, thread => thread.id), ['newer-idle']);
  const markup = view.renderOverviewSections(selection.sections, { isUnread: () => false });
  assert.match(markup, /data-dashboard-section="active"[\s\S]*oldest-running[\s\S]*data-dashboard-section="recent"[\s\S]*newer-idle/);
  assert.doesNotMatch(markup, /older-idle/);
  assert.equal(selection.hasMore, true);
  assert.equal(selection.hasMatches, true);
});

test('Overview is the default and retains other saved preferences from the former filter', () => {
  for (const filterMode of [undefined, 'active', 'unknown', 'overview', 'unread', 'changedProjects']) {
    const stored = { filterMode, collapsedProjectPaths: ['/project'], hiddenChangeIndicatorPaths: ['/hidden'] };
    const preferences = vm.runInNewContext(`${resource('chat-overview-preferences.js')}\nchatOverviewPreferences`, {
      localStorage: { getItem: () => JSON.stringify(stored) },
    });
    const loaded = preferences.loadPreferences();
    assert.equal(loaded.filterMode, ['unread', 'changedProjects'].includes(filterMode) ? filterMode : 'overview');
    assert.deepEqual(Array.from(loaded.collapsedProjectPaths), ['/project']);
    assert.deepEqual(Array.from(loaded.hiddenChangeIndicatorPaths), ['/hidden']);
  }
});

test('Local changes counts, filtering, and labels agree for every Git status', () => {
  for (const [projectGitStatus, expectedLabel] of [
    ['notRepository', null],
    ['unavailable', null],
    ['clean', null],
    ['uncommittedChanges', 'Uncommitted'],
    ['unpushedCommits', 'Unpushed'],
    ['uncommittedChangesAndUnpushedCommits', 'Uncommitted · Unpushed'],
  ]) {
    const thread = { id: 'chat', projectName: 'Project', projectGroupPath: '/project', projectGitStatus, runState: 'idle', sharesGroupRepository: true };
    const state = query.summarizeActivity([thread], () => false, new Set());
    const selection = query.selectThreads({ threads: [thread], ...state,
      filterMode: 'changedProjects', visibleItemLimit: 10 });
    assert.equal(state.changedProjects.size, expectedLabel ? 1 : 0, projectGitStatus);
    assert.equal(state.indicatedChangedProjectPaths.size, expectedLabel ? 1 : 0, projectGitStatus);
    assert.equal(selection.displayedThreads.length, expectedLabel ? 1 : 0, projectGitStatus);
    const markup = view.renderThreadList(selection.displayedThreads, {
      changedProjects: state.changedProjects, displayedProjects: selection.displayedProjects, filterMode: 'changedProjects', hiddenChangeIndicatorPaths: new Set(),
    });
    assert.equal(markup.includes('class="dashboard-git-changes"'), expectedLabel !== null, projectGitStatus);
    if (expectedLabel) {
      assert.ok(markup.includes(`<span>${expectedLabel}</span>`), projectGitStatus);
      const action = projectGitStatus === 'unpushedCommits' ? 'Push' : 'Commit';
      assert.equal(state.changedProjects.get('/project').actionID, action.toLowerCase());
      assert.match(markup, new RegExp(`title="${action} in this project’s repository"><span>${action}</span>`));
    }
    assert.equal(query.summarizeActivity([{ ...thread, projectGroupPath: null }], () => false, new Set()).changedProjects.size, 0, projectGitStatus);
  }
});

test('Unread project actions use the repository without selecting a chat', () => {
  const project = { projectName: 'Project', projectGroupPath: '/project',
    projectGitStatus: 'unpushedCommits', sharesGroupRepository: true };
  const unread = { ...project, id: 'unread', runState: 'running' };
  const idle = { ...project, id: 'read', runState: 'idle' };
  const threads = [unread, idle];
  const state = query.summarizeActivity(threads, thread => thread === unread, new Set());
  const selection = query.selectThreads({
    threads, filterMode: 'unread', isThreadUnread: thread => thread === unread, visibleItemLimit: 10,
  });
  const markup = view.renderThreadList(selection.displayedThreads, {
    changedProjects: state.changedProjects, filterMode: 'unread', collapsedProjectPaths: new Set(),
    hiddenChangeIndicatorPaths: new Set(), isUnread: thread => thread === unread,
  });
  assert.match(markup, /title="Push in this project’s repository"><span>Push<\/span>/);
});

test('Git status is resolved once per project independently of chat activity', () => {
  let statusReads = 0;
  const projectGroupPath = '/project';
  const threads = ['running', 'idle', 'idle'].map((runState, index) => ({
    id: String(index), projectGroupPath, projectName: 'Project', runState,
    projectID: 'project', sharesGroupRepository: true,
    get projectGitStatus() {
      statusReads++;
      return 'unpushedCommits';
    },
  }));
  const state = query.summarizeActivity(threads, () => false, new Set());
  const markup = view.renderThreadList([threads[0]], {
    changedProjects: state.changedProjects, filterMode: 'unread',
    collapsedProjectPaths: new Set(), hiddenChangeIndicatorPaths: new Set(),
    isUnread: () => true,
  });
  assert.equal(statusReads, 1);
  assert.match(markup, /<span>Unpushed<\/span>/);
  assert.match(markup, /title="Push in this project’s repository"/);
});

test('Project paths retain trailing spaces for counts, paging, grouping, actions, and preferences', () => {
  const threads = ['/project', '/project '].map((projectGroupPath, index) => ({
    id: String(index), projectGroupPath, projectName: 'Project', runState: 'idle',
    projectID: String(index), sharesGroupRepository: true, projectGitStatus: 'uncommittedChanges',
  }));
  const hidden = new Set(['/project ']);
  const state = query.summarizeActivity(threads, () => true, hidden);
  assert.deepEqual(Array.from(state.changedProjects.keys()), ['/project', '/project ']);
  assert.deepEqual(Array.from(state.indicatedChangedProjectPaths), ['/project']);
  const firstPage = query.selectThreads({
    threads, ...state, filterMode: 'changedProjects', visibleItemLimit: 1,
  });
  assert.deepEqual(Array.from(firstPage.displayedThreads, thread => thread.id), ['0']);
  assert.equal(firstPage.hasMore, true);
  const selection = query.selectThreads({
    threads, ...state, filterMode: 'changedProjects', visibleItemLimit: 2,
  });
  assert.equal(selection.hasMore, false);
  const markup = view.renderThreadList(selection.displayedThreads, {
    changedProjects: state.changedProjects, displayedProjects: selection.displayedProjects, filterMode: 'changedProjects',
    hiddenChangeIndicatorPaths: hidden,
  });
  assert.equal((markup.match(/data-dashboard-git-project=/g) || []).length, 2);
  assert.match(markup, /data-project-indicators="\/project "/);
  assert.match(markup, /data-project-git-action="\/project "/);
  const unreadMarkup = view.renderThreadList(threads, {
    changedProjects: state.changedProjects, filterMode: 'unread',
    collapsedProjectPaths: new Set(['/project ']), hiddenChangeIndicatorPaths: hidden,
    isUnread: () => true,
  });
  assert.match(unreadMarkup, /class="dashboard-project-group is-collapsed" data-dashboard-project-group="\/project "/);
  assert.equal((unreadMarkup.match(/class="dashboard-project-group/g) || []).length, 2);

  let saved;
  const preferences = vm.runInNewContext(`${resource('chat-overview-preferences.js')}\nchatOverviewPreferences`, {
    localStorage: { getItem: () => saved, setItem: (_, value) => { saved = value; } },
  });
  preferences.savePreferences({
    filterMode: 'unread', collapsedProjectPaths: new Set(['/project ']), hiddenChangeIndicatorPaths: hidden,
  });
  const loaded = preferences.loadPreferences();
  assert.deepEqual(Array.from(loaded.collapsedProjectPaths), ['/project ']);
  assert.deepEqual(Array.from(loaded.hiddenChangeIndicatorPaths), ['/project ']);
});


test('Git actions use the repository independently of idle chat availability', () => {
  for (const [runState, sharesGroupRepository] of [['running', true], ['idle', false]]) {
    const thread = { id: 'chat', projectName: 'Project', projectGroupPath: '/project',
      projectGitStatus: 'unpushedCommits', runState, sharesGroupRepository };
    const state = query.summarizeActivity([thread], () => false, new Set());
    const { displayedProjects } = query.selectThreads({ threads: [thread], ...state, filterMode: 'changedProjects', visibleItemLimit: 10 });
    const markup = view.renderThreadList([thread], {
      changedProjects: state.changedProjects, displayedProjects, filterMode: 'changedProjects',
      hiddenChangeIndicatorPaths: new Set(),
    });
    assert.match(markup, /title="Push in this project’s repository">/);
    assert.ok(markup.includes('<span>Push</span>'));
    const pending = view.renderThreadList([thread], {
      changedProjects: state.changedProjects, displayedProjects, filterMode: 'changedProjects',
      hiddenChangeIndicatorPaths: new Set(), projectGitActionPending: true,
    });
    assert.match(pending, /title="Wait for the current Git operation to finish" disabled/);
  }
});

test('Local changes renders a saved project without any chats', () => {
  const projects = [{ path: '/MacSorter', name: 'MacSorter', gitStatus: 'uncommittedChanges' }];
  const hiddenChangeIndicatorPaths = new Set();
  const state = query.summarizeActivity([], () => false, hiddenChangeIndicatorPaths, projects);
  const selection = query.selectThreads({
    threads: [], ...state, filterMode: 'changedProjects', visibleItemLimit: 10,
  });
  assert.equal(selection.hasMatches, true);
  assert.deepEqual(Array.from(state.indicatedChangedProjectPaths), ['/MacSorter']);
  const markup = view.renderThreadList([], {
    changedProjects: state.changedProjects, displayedProjects: selection.displayedProjects,
    filterMode: 'changedProjects', hiddenChangeIndicatorPaths,
  });
  assert.match(markup, /data-dashboard-git-project="\/MacSorter"/);
  assert.match(markup, /<span>Uncommitted<\/span>/);
});

test('Unread shows a scheduled result once even with a matching local chat', () => {
  const threads = [{ id: 'run', preview: '' }, { id: 'chat', recencyEpochMillis: 20 }];
  const scheduled = new Map([
    ['run', { id: 'run', title: 'Morning review', recencyEpochMillis: 30 }],
    ['older', { id: 'older', recencyEpochMillis: 10 }],
  ]);
  const merged = query.mergeScheduled(threads, scheduled);
  const state = query.summarizeActivity(merged, () => true, new Set());
  const page = query.selectThreads({ threads: merged, isThreadUnread: () => true,
    filterMode: 'unread', visibleItemLimit: 2 });
  assert.equal(state.unreadCount, 3);
  assert.deepEqual(Array.from(page.displayedThreads, row => row.id), ['run', 'chat']);
  assert.equal(page.displayedThreads[0].title, 'Morning review');
  assert.equal(page.hasMore, true);
  assert.equal(threads.length, 2);
});
